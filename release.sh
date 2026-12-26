#!/usr/bin/env bash
# The tracked Chart and its pre-pull inventory describe a component set.
# appVersion and the offline builder's source label are not image tags.

check_release() {
  local chart=$1 lock=$2 part
  for part in Chart.yaml values.yaml images.list templates charts crds; do
    [[ -e $chart/$part ]] || { echo "Release missing $chart/$part" >&2; return 2; }
  done
  [[ -s $lock ]] || { echo "Missing image mapping $lock" >&2; return 2; }
  if [[ ${KUBECUBE_VERSION:-1.1.42} != 1.1.42 || ${KUBECUBE_IMAGE_TAG:-v1.8.3} != v1.8.3 ]]; then
    echo 'This checkout needs KUBECUBE_VERSION=1.1.42 KUBECUBE_IMAGE_TAG=v1.8.3. Use the matching release mapping for other charts.' >&2
    return 2
  fi
  if ! awk '
    { sub(/\r$/, "") }
    FILENAME==ARGV[1] {
      if (/^name:/) name=$2
      if (/^version:/) chart=$2
      if (/^appVersion:/) app=$2
      next
    }
    FILENAME==ARGV[2] { listed[$1]=1; next }
    /^[^ #]/ { global=($1=="global:"); images=0 }
    global && /^  [^ #]/ { images=($1=="images:"); hub=($1=="hub:"); next }
    global && hub && $1=="registry:" { registry=$2 }
    global && hub && $1=="project:" { project=$2 }
    global && images && /^    [a-zA-Z]/ {
      key=$1; sub(/:$/, "", key)
      if (FILENAME==ARGV[3]) { actual[key]=$2; seen[key]++ }
      else { pinned[key]=$2; count++ }
    }
    END {
      if (name!="kubecube" || chart!="1.1.42" || app!="1.8.2") {
        print "Expected kubecube chart 1.1.42 with appVersion 1.8.2. Check Chart.yaml."; bad=1
      }
      if (count!=28 || pinned["kubecube"]!="cube:v1.8.3" || length(pinned)!=28) {
        print "Expected a complete release-1.1.42.yaml with all 28 image keys."; bad=1
      }
      for (key in actual) if (!(key in pinned)) { print "Unmapped global.images." key; bad=1 }
      for (key in pinned) {
        if (seen[key]!=1 || actual[key]!=pinned[key]) {
          print "Check global.images." key " in values.yaml. Expected " pinned[key]; bad=1
        }
        if (!((registry "/" project "/" pinned[key]) in listed)) {
          print "Missing " pinned[key] " in images.list"; bad=1
        }
      }
      if (bad) exit 2
    }' "$chart/Chart.yaml" "$chart/images.list" "$chart/values.yaml" "$lock" >&2; then
    return 2
  fi
  echo 'Verified local chart 1.1.42 (appVersion 1.8.2), cube:v1.8.3, warden:v1.8.2 and 28 image mappings. No registry checks were made.'
}

check_kubeadm_inventory() {
  [[ ${INSTALL_KUBERNETES:-false} == true && ${KUBERNETES_DISTRO:-kubeadm} == kubeadm ]] || return 0
  local inventory="$1/images/k8s/v${KUBERNETES_VERSION:-}/images.list"
  if [[ ! -s $inventory ]]; then
    echo "Missing kubeadm pre-pull inventory $inventory. Choose a KUBERNETES_VERSION listed under images/k8s." >&2
    return 2
  fi
}

stage_release() {
  local chart=$1 installer=$2 config=$3 root=$4 temp part
  mkdir -p "$root/down" "$root/bin" || return 1
  temp=$(mktemp -d "$root/.release.XXXXXX") || return 1
  mkdir "$temp/manifests" "$temp/kubecube-chart" || return 1
  cp -a "$chart"/{Chart.yaml,values.yaml,images.list,charts,templates,crds} "$temp/kubecube-chart/" || return 1
  cp -a "$installer"/{install*.sh,utils.sh,release.sh,release-1.1.42.yaml,cni,kubeadm,images} "$temp/manifests/" || return 1
  cp -p "$config" "$temp/manifests/install.conf" || return 1
  check_release "$temp/kubecube-chart" "$temp/manifests/release-1.1.42.yaml" || return 2
  printf '%s\n' 1.1.42 > "$temp/manifests/.workspace-release" || return 1
  # Record the validated version for CUSTOMIZE and subsequent staged runs.
  if ! grep -Fxq '# Workspace release 1.1.42' "$temp/manifests/install.conf"; then
    printf '\n# Workspace release 1.1.42\nKUBECUBE_VERSION="1.1.42"\nKUBECUBE_IMAGE_TAG="v1.8.3"\n' >> "$temp/manifests/install.conf" || return 1
  fi
  for part in manifests kubecube-chart; do
    if [[ -e $root/$part ]]; then
      mv "$root/$part" "$temp/previous-$part" || return 1
      echo "Previous $part retained at $temp/previous-$part"
    fi
    if ! mv "$temp/$part" "$root/$part"; then
      [[ ! -e $temp/previous-$part ]] || mv "$temp/previous-$part" "$root/$part"
      return 1
    fi
  done
}
