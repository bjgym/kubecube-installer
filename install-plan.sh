#!/usr/bin/env bash
# Shared by the entry preflight and the staged installer.
# Only stage_release creates this marker. Presence of a YAML file on its own
# must not change archive installs or the image tags selected by bundle.env.
workspace_release_values() {
  local root=$1
  release_values=()
  if [[ ${OFFLINE:-false} == true || ! -f $root/manifests/.workspace-release ]]; then
    return 0
  fi
  if [[ $(<"$root/manifests/.workspace-release") != 1.1.42 ]]; then
    echo 'Unknown workspace release. Run bash entry.sh --check-release and restage the matching checkout.' >&2
    return 2
  fi
  source "$root/manifests/release.sh" || return 2
  check_release "$root/kubecube-chart" "$root/manifests/release-1.1.42.yaml" || return 2
  check_kubeadm_inventory "$root/manifests" || return 2
  release_values=(-f "$root/manifests/release-1.1.42.yaml")
}

install_plan() {
  local role=cluster source=explicit address_source=KUBERNETES_BIND_ADDRESS
  local endpoint=existing-kubeconfig bind=${KUBERNETES_BIND_ADDRESS:-}
  case "${INSTALL_KUBECUBE_PIVOT:-false}:${INSTALL_KUBECUBE_MEMBER:-false}" in
    true:false) role=pivot ;;
    false:true) role=member ;;
    false:false) ;;
    *) echo 'Select one role. Set INSTALL_KUBECUBE_PIVOT=false for a member.' >&2; return 2 ;;
  esac
  if [[ ${PRE_DOWNLOAD:-false} == true && ( ${INSTALL_KUBERNETES:-false} != true || ${KUBERNETES_DISTRO:-kubeadm} != kubeadm ) ]]; then
    echo 'PRE_DOWNLOAD=true requires INSTALL_KUBERNETES=true and KUBERNETES_DISTRO=kubeadm. To preview without installing, run bash entry.sh --check.' >&2
    return 2
  fi
  if [[ $role != cluster && ! ${KUBECUBE_IMAGE_TAG:-} =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ && ${CUSTOMIZE:-false} != true ]]; then
    echo 'Missing or invalid KUBECUBE_IMAGE_TAG. Set KUBECUBE_IMAGE_TAG="<published image tag>" for this chart revision in install.conf.' >&2
    return 2
  fi
  if [[ $role == member && ! ${PIVOT_CUBE_HOST:-} =~ ^[^/@?#[:space:]]+:[0-9]+$ && ${CUSTOMIZE:-false} != true ]]; then
    echo 'Set PIVOT_CUBE_HOST to the management API host:port.' >&2
    return 2
  fi
  if [[ -z $bind ]]; then
    bind=$(hostname -I 2>/dev/null | awk '{print $1}')
    address_source='first host address'
  fi
  if [[ ${INSTALL_KUBERNETES:-false} == true ]]; then
    case "${KUBERNETES_DISTRO:-kubeadm}:${NODE_MODE:-}" in
      kubeadm:node-join-*) endpoint="${MASTER_IP:-unresolved}:6443" ;;
      kubeadm:*)
        endpoint=${CONTROL_PLANE_ENDPOINT:-${bind:-unresolved}}
        if [[ $endpoint != *:* ]]; then endpoint+=:6443; fi ;;
      k0s:*) endpoint="${bind:-unresolved}:6443" ;;
    esac
  fi
  echo "Role=$role namespace=${INSTALL_NAMESPACE:-kubecube-system} image=${KUBECUBE_IMAGE_TAG:-unset} chart=${KUBECUBE_VERSION:-bundled}"
  echo "Bind=${bind:-unresolved} ($address_source) API=$endpoint member-callback=${PIVOT_CUBE_HOST:-none}"
  [[ ${INSTALL_KUBERNETES:-false} == true ]] || return 0
  [[ -n ${KUBERNETES_DISTRO:-} ]] || source='legacy fallback'
  local distro=${KUBERNETES_DISTRO:-kubeadm}
  echo "Distribution=$distro ($source) mode=${NODE_MODE:-unset} CNI=${CNI:-unset} Pod=${POD_CIDR:-10.244.0.0/16} Service=${SERVICE_CIDR:-10.96.0.0/12}"
  case "$distro:${CNI:-}" in
    k0s:cilium|k0s:calico|k0s:kuberouter)
      echo "k0s=${K0S_VERSION:-unset} Cilium=${CILIUM_VERSION:-unset} supported NODE_MODE=master"
      [[ ${NODE_MODE:-} == master ]] || return 2 ;;
    kubeadm:calico)
      echo "Kubernetes=${KUBERNETES_VERSION:-unset} runtime=${CONTAINER_RUNTIME:-unset} supported modes: master, control-plane-master, node-join-master, node-join-control-plane"
      case "${CONTAINER_RUNTIME:-}" in docker|containerd) ;; *) echo 'Set CONTAINER_RUNTIME to docker or containerd' >&2; return 2 ;; esac
      case "${NODE_MODE:-}" in
        master) ;;
        control-plane-master) [[ -n ${CONTROL_PLANE_ENDPOINT:-} && -n ${MASTER_IP:-} ]] || { echo 'Set CONTROL_PLANE_ENDPOINT and MASTER_IP' >&2; return 2; } ;;
        node-join-master|node-join-control-plane)
          if [[ -z ${MASTER_IP:-} || -z ${SSH_USER:-} || -z ${SSH_PORT:-} ]]; then
            echo 'Joining requires MASTER_IP, SSH_USER and SSH_PORT.' >&2; return 2
          fi
          if [[ -z ${ACCESS_PASSWORD:-} && ! -r ${ACCESS_PRIVATE_KEY_PATH:-} ]]; then
            echo 'Provide ACCESS_PASSWORD or a readable ACCESS_PRIVATE_KEY_PATH.' >&2; return 2
          fi
          echo "Join through MASTER_IP on SSH_PORT=$SSH_PORT" ;;
        *) echo 'Unsupported NODE_MODE' >&2; return 2 ;;
      esac ;;
    *) echo 'Unsupported distribution/network pair. Use k0s with cilium, calico or kuberouter, or kubeadm with calico.' >&2; return 2 ;;
  esac
  if [[ ${PRE_DOWNLOAD:-false} == true ]]; then
    echo 'Pre-download installs the container runtime and stages Kubernetes binaries and images. No cluster initialization, join or platform deployment.'
  fi
  check_cluster_cidrs
}

bundle_plan() {
  local root=$1 file
  for file in manifests/install.sh manifests/utils.sh bin/helm; do
    [[ -s $root/$file ]] || { echo "Bundle missing $file. Rebuild before staging." >&2; return 2; }
  done
  if [[ ${INSTALL_KUBECUBE_PIVOT:-false} == true || ${INSTALL_KUBECUBE_MEMBER:-false} == true ]]; then
    [[ -s $root/charts/kubecube-chart/Chart.yaml ]] || { echo 'Missing charts/kubecube-chart/Chart.yaml. Use the full bundle.' >&2; return 2; }
    if [[ -s $root/bundle.images ]]; then
      local component flag
      local required=(warden warden-init cfssl bitnami-kubectl)
      if [[ ${INSTALL_KUBECUBE_MEMBER:-false} == true ]]; then
        required+=(cloudshell)
      else
        required+=(kubecube audit webconsole)
      fi
      for component in "${required[@]}"; do
        if ! grep -Eq "^included .*/$component:" "$root/bundle.images"; then
          echo "Missing required $component image. Rebuild the full bundle for this role." >&2
          return 2
        fi
      done
      if [[ ${INSTALL_KUBECUBE_MEMBER:-false} == true ]]; then return 0; fi
      if [[ ${AGENTENV_ENABLE:-false} == true && ${AGENTENV_CLOUD_IDE_ENABLE:-true} == true ]]; then
        if ! grep -Eq "^included .*/agentenv-ide-vscode:" "$root/bundle.images"; then
          echo "Missing agentenv-ide-vscode image. Rebuild the bundle with it or set AGENTENV_CLOUD_IDE_ENABLE=false." >&2
          return 2
        fi
        if [[ ${OFFLINE:-false} == true && ${AGENTENV_TOOL_SOURCE_MODE:-offline} == offline ]]; then
          check_agentenv_cloud_ide_presets "$root" || return 2
        fi
      fi
      for component in ingress-nginx-controller ingress-nginx-kube-webhook-certgen frontend cloudshell agentenv agentenv-envd agentenv-browser agentenv-runtime-ubuntu netmgmt rancher-local-path-provisioner busybox metrics-server; do
        case "$component" in
          ingress*) flag=INGRESS_CONTROLLER_ENABLE ;;
          frontend) flag=FRONTEND_ENABLE ;;
          agentenv*) flag=AGENTENV_ENABLE ;;
          netmgmt) flag=NETMGMT_ENABLE ;;
          cloudshell) flag=CLOUDSHELL_ENABLE ;;
          rancher-local-path-provisioner|busybox) flag=LOCAL_PATH_STORAGE_ENABLE ;;
          metrics-server)
            if [[ ${KUBERNETES_DISTRO:-} == k0s ]]; then continue; fi
            flag=METRIC_SERVER_ENABLE ;;
        esac
        if [[ ${!flag:-false} == true ]] && ! grep -Eq "^included .*/$component:" "$root/bundle.images"; then
          echo "Missing $component image. Rebuild the bundle with it or set $flag=false." >&2; return 2
        fi
      done
    else
      echo 'Legacy bundle without bundle.images. Verify enabled images before installation.' >&2
    fi
  fi
}

# _ide_presets_json_languages prints the preset languages named by a JSON
# manifest. Mode "generic" scans the whole document; mode "manifest" restricts
# the search to entries that name ide-presets. Returns 1 when the file is empty
# or not valid JSON.
_ide_presets_json_languages() {
  local file=$1 mode=$2 compact first last
  [[ -s $file ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$file" "$mode" <<'PY'
import json
import re
import sys

path, mode = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
except Exception:
    raise SystemExit(1)

languages = {"go", "java", "python", "node"}
found = set()


def add_tokens(text):
    for token in re.split(r"[^A-Za-z0-9_-]+", text):
        token = token.lower()
        if token in languages:
            found.add(token)


def walk_all(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if isinstance(key, str):
                add_tokens(key)
            walk_all(item)
    elif isinstance(value, list):
        for item in value:
            walk_all(item)
    elif isinstance(value, str):
        add_tokens(value)


def names_ide_presets(text):
    lowered = text.lower().replace("-", "").replace("_", "")
    return "idepreset" in lowered


def walk_ide(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if isinstance(key, str) and names_ide_presets(key):
                add_tokens(key)
                walk_all(item)
            else:
                walk_ide(item)
    elif isinstance(value, list):
        for item in value:
            if isinstance(item, str) and names_ide_presets(item):
                add_tokens(item)
            else:
                walk_ide(item)
    elif isinstance(value, str) and names_ide_presets(value):
        add_tokens(value)


if mode == "generic":
    walk_all(data)
else:
    walk_ide(data)

for language in sorted(found):
    print(language)
PY
    return $?
  fi
  compact=$(tr -d '[:space:]' < "$file") || return 1
  [[ -n $compact ]] || return 1
  first=${compact:0:1}
  last=${compact: -1}
  case "$first:$last" in
    '{:}'|'[':']') ;;
    *) return 1 ;;
  esac
  if [[ $mode == manifest ]] && ! grep -Eqi 'ide[-_]?presets?' "$file"; then
    return 0
  fi
  awk '
    BEGIN {
      count = split("go java python node", languages, " ")
      for (i = 1; i <= count; i++) wanted[languages[i]] = 1
    }
    {
      lowered = tolower($0)
      gsub(/[^a-z0-9]+/, " ", lowered)
      tokens = split(lowered, words, " ")
      for (i = 1; i <= tokens; i++) {
        if (words[i] in wanted) found[words[i]] = 1
      }
    }
    END { for (language in found) print language }
  ' "$file"
}

# _ide_presets_dir_has_language reports whether a preset directory carries a
# non-empty payload for the given language, either <lang>/<arch>.tar.gz or a
# language-named archive/file.
_ide_presets_dir_has_language() {
  local dir=$1 language=$2 candidate
  if [[ -d $dir/$language ]] && [[ -n $(find "$dir/$language" -type f -size +0c -print -quit 2>/dev/null) ]]; then
    return 0
  fi
  [[ -f $dir/$language && -s $dir/$language ]] && return 0
  for candidate in "$dir/$language".* "$dir/$language"-* "$dir/$language"_*; do
    [[ -f $candidate && -s $candidate ]] && return 0
  done
  for candidate in "$dir/$language.tar.gz" "$dir/$language.tgz" "$dir/$language.zip" "$dir/$language.json"; do
    [[ -s $candidate ]] && return 0
  done
  return 1
}

# _ide_presets_text_languages extracts preset languages from lines naming
# ide-presets in a plain-text manifest such as bundle.tools.
_ide_presets_text_languages() {
  local file=$1
  [[ -s $file ]] || return 1
  awk '
    BEGIN {
      count = split("go java python node", languages, " ")
      for (i = 1; i <= count; i++) wanted[languages[i]] = 1
    }
    {
      lowered = tolower($0)
      if (index(lowered, "ide-preset") == 0 && index(lowered, "idepreset") == 0 && index(lowered, "ide_preset") == 0) next
      gsub(/[^a-z0-9]+/, " ", lowered)
      tokens = split(lowered, words, " ")
      for (i = 1; i <= tokens; i++) {
        if (words[i] in wanted) found[words[i]] = 1
      }
    }
    END { for (language in found) print language }
  ' "$file"
}

# check_agentenv_cloud_ide_presets validates the bundle's offline ide-presets
# payload. A required payload must exist and name all four languages; an
# optional payload that is present is still validated and must not be corrupt.
check_agentenv_cloud_ide_presets() {
  local root=$1 tools="$root/tools" require=${AGENTENV_CLOUD_IDE_REQUIRE_PRESETS:-false}
  local found=0 languages="" output="" language missing="" first
  if [[ -f $tools/ide-presets.json ]]; then
    found=1
    if ! output=$(_ide_presets_json_languages "$tools/ide-presets.json" generic); then
      echo 'Invalid offline ide-presets manifest tools/ide-presets.json: empty or not valid JSON.' >&2
      return 2
    fi
    languages="${languages}${output}"$'\n'
  fi
  if [[ -d $tools/ide-presets ]]; then
    found=1
    for language in go java python node; do
      if _ide_presets_dir_has_language "$tools/ide-presets" "$language"; then
        languages="${languages}${language}"$'\n'
      fi
    done
  elif [[ -f $tools/ide-presets ]]; then
    found=1
    if [[ ! -s $tools/ide-presets ]]; then
      echo 'Invalid offline ide-presets payload tools/ide-presets: empty file.' >&2
      return 2
    fi
    first=$(tr -d '[:space:]' < "$tools/ide-presets" | cut -c1)
    if [[ $first == '{' || $first == '[' ]]; then
      if ! output=$(_ide_presets_json_languages "$tools/ide-presets" generic); then
        echo 'Invalid offline ide-presets manifest tools/ide-presets: empty or not valid JSON.' >&2
        return 2
      fi
    elif ! output=$(_ide_presets_text_languages "$tools/ide-presets"); then
      echo 'Invalid offline ide-presets payload tools/ide-presets: empty or unreadable.' >&2
      return 2
    fi
    languages="${languages}${output}"$'\n'
  fi
  if [[ -f $tools/manifest.json ]] && grep -Eqi 'ide[-_]?presets?' "$tools/manifest.json"; then
    found=1
    if ! output=$(_ide_presets_json_languages "$tools/manifest.json" manifest); then
      echo 'Invalid offline ide-presets entry in tools/manifest.json: empty or not valid JSON.' >&2
      return 2
    fi
    languages="${languages}${output}"$'\n'
  fi
  if [[ -f $root/bundle.tools ]] && grep -Eqi 'ide[-_]?presets?' "$root/bundle.tools"; then
    found=1
    if ! output=$(_ide_presets_text_languages "$root/bundle.tools"); then
      echo 'Invalid offline ide-presets entry in bundle.tools: empty or unreadable.' >&2
      return 2
    fi
    languages="${languages}${output}"$'\n'
  fi
  if [[ $found == 0 ]]; then
    if [[ $require == true ]]; then
      echo 'Missing offline ide-presets payload in the bundle with all four languages (go, java, python, node). Rebuild the bundle with ide-presets or set AGENTENV_CLOUD_IDE_REQUIRE_PRESETS=false.' >&2
      return 2
    fi
    return 0
  fi
  for language in go java python node; do
    if ! printf '%s\n' "$languages" | grep -qx "$language"; then
      missing="${missing:+$missing, }$language"
    fi
  done
  if [[ -n $missing ]]; then
    if [[ $require == true ]]; then
      echo "Incomplete offline ide-presets payload: missing preset language(s): ${missing}. Rebuild the bundle with go, java, python and node presets or set AGENTENV_CLOUD_IDE_REQUIRE_PRESETS=false." >&2
    else
      echo "Invalid offline ide-presets payload: missing preset language(s): ${missing}. Rebuild the bundle or remove the incomplete ide-presets payload." >&2
    fi
    return 2
  fi
  return 0
}
