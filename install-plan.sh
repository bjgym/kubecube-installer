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
