#!/usr/bin/env bash

set -o nounset
set -o pipefail
shopt -u nocasematch

function usage() {
  printf '%s\n' 'Usage: bash cleanup.sh <kubecube|k8s|docker|containerd|all>
       bash cleanup.sh -h | --help

Choose exactly one target. Runtime and k8s targets start immediately.
For kubecube/all preview, leave CONFIRM_CLUSTER_CLEANUP unset. Review the
current context and set CONFIRM_CLUSTER_CLEANUP to that exact name to proceed.
INSTALL_NAMESPACE and RELEASE_NAME override kubecube-system and kubecube.
  kubecube    Remove the platform, Cluster objects and platform CRDs.
  k8s         Reset kubeadm and remove Kubernetes data, networking and tools.
  docker      Remove Docker, its data and cri-dockerd.
  containerd  Remove containerd, its tools and CNI files.
  all         Run all four uninstallers and remove /etc/kubecube last.

Individual targets keep /etc/kubecube. Help makes no changes.'
}

function kubecube_uninstall() {
  local ctx crds clusters item
  local namespace=${INSTALL_NAMESPACE:-kubecube-system} release=${RELEASE_NAME:-kubecube}
  local -a types=() objects=()
  [[ $namespace =~ ^[a-z0-9][a-z0-9-]*$ && $release =~ ^[a-z0-9][a-z0-9.-]*$ ]] || {
    clog error 'Check INSTALL_NAMESPACE and RELEASE_NAME'
    return 2
  }
  ctx=$(kubectl config current-context) && [[ -n $ctx ]] || return 1
  clog info "Context=$ctx release=$release namespace=$namespace"
  local -a k=(kubectl --context "$ctx")
  crds=$("${k[@]}" get crd -o name) || { clog error 'Unable to inventory CRDs. Check context and permissions.'; return 1; }
  while IFS= read -r item; do
    [[ $item != *.kubecube.io ]] || types+=("$item")
    if [[ $item == */clusters.cluster.kubecube.io ]]; then
      clusters=$("${k[@]}" get clusters.cluster.kubecube.io -o name) || return 1
      while IFS= read -r name; do [[ -z $name ]] || objects+=("$name"); done <<< "$clusters"
    fi
  done <<< "$crds"
  clog warn "Cluster-wide deletion: ${#objects[@]} Cluster objects, ${#types[@]} CRDs including all instances, and platform admission webhooks"
  clog warn "Namespaces: $namespace kubecube-monitoring hnc-system kubecube"
  if [[ ${CONFIRM_CLUSTER_CLEANUP:-} != "$ctx" ]]; then
    clog warn "Preview only. Review the impact and set CONFIRM_CLUSTER_CLEANUP to the exact context above."
    return 2
  fi
  "${k[@]}" delete validatingwebhookconfigurations kubecube-validating-webhook-configuration warden-validating-webhook-configuration kubecube-monitoring-admission --ignore-not-found || {
    clog error 'Webhooks may remain. Inspect kubectl get validatingwebhookconfigurations'; return 1; }
  if (( ${#objects[@]} )); then
    "${k[@]}" delete "${objects[@]}" --ignore-not-found --timeout=300s || {
      clog error 'Cluster objects remain. Inspect kubectl get clusters.cluster.kubecube.io'; return 1; }
  fi
  helm uninstall "$release" -n "$namespace" --kube-context "$ctx" --ignore-not-found || {
    clog error "Release removal failed. Inspect helm status $release -n $namespace"; return 1; }
  "${k[@]}" delete ns "$namespace" kubecube-monitoring hnc-system kubecube --ignore-not-found --wait=true --timeout=300s || {
    clog error 'Namespaces may remain. Inspect kubectl get ns'; return 1; }
  if (( ${#types[@]} )); then
    "${k[@]}" delete "${types[@]}" --ignore-not-found --wait=true --timeout=300s || {
      clog error "CRDs may remain: ${types[*]}"; return 1; }
  fi
  clog info "kubecube uninstall success"
}

function require_kubeadm() {
  if command -v k0s >/dev/null || [[ -d /var/lib/k0s || -f /etc/k0s/k0s.yaml ]]; then
    clog error 'Detected k0s. Use the k0s stop and reset workflow on each node after backing up data. cleanup.sh k8s supports kubeadm only.'
    return 2
  fi
  command -v kubeadm >/dev/null || { clog error 'Cannot identify a kubeadm cluster. Verify the distribution and restore kubeadm before resetting.'; return 2; }
}

function kubernetes_uninstall() {
  read_cluster_networks
  clog info "uninstalling kubernetes"

  if ! kubeadm reset -f; then
    clog error "kubeadm reset failed. Stopping before removing files."
    return 1
  fi

  # The kubelet outlives the reset: it stays enabled and keeps restarting against a
  # control plane that is gone.
  clog debug "stop and disable the kubelet"
  systemctl disable --now kubelet > /dev/null 2>&1 || true
  rm -f /etc/systemd/system/kubelet.service.d/forward.conf
  systemctl daemon-reload

  # The CNI leaves interfaces, routes and the firewall rules the installer added.
  #
  # The interfaces print as "cali1234@if3": the peer suffix is not part of the name,
  # and passing it to `ip link delete` fails, which is why thirteen of them survived
  # the first version of this. Both networks are cleared because the installer allows
  # the pod CIDR on INPUT and FORWARD and the service CIDR on FORWARD.
  clog debug "remove cni leftovers"
  local dev
  ip link show 2>/dev/null | awk -F': ' '/cali|cilium|tunl0|cni0|lxc/ {print $2}' | while read -r dev; do
    dev=${dev%%@*}
    ip link set "${dev}" down > /dev/null 2>&1 || true
    ip link delete "${dev}" > /dev/null 2>&1 || true
  done

  # tunl0 is the ipip module's default device: `ip link delete tunl0` returns 0 and
  # it is back the moment anything loads the module again, so the module goes.
  modprobe -r ipip > /dev/null 2>&1 || true
  # Both the networks this cluster was configured with and the distribution defaults:
  # a cluster that was installed with a custom pod network and then had its config
  # replaced still has rules for the old one, and a leftover rule is exactly what
  # this cleanup exists to remove.
  #
  # The snapshot is taken first, then deleted line by line. Piping `iptables -S` into
  # `grep -q` looked fine and never worked: grep exits on the first match, iptables
  # dies of SIGPIPE, and with `set -o pipefail` the pipeline reports 141 — so the
  # condition was false for a rule that was plainly there.
  local cidr rules rule
  for cidr in "${NET_POD_CIDR}" "${NET_SERVICE_CIDR}" 10.244.0.0/16 10.96.0.0/12; do
    [ -n "${cidr}" ] || continue
    rules=$(iptables -S 2> /dev/null | grep -- "-s ${cidr} " || true)
    [ -n "${rules}" ] || continue
    while IFS= read -r rule; do
      # -A INPUT ... -> -D INPUT ... (replace the prefix, do not just strip it)
      iptables ${rule/#-A /-D } > /dev/null 2>&1 || true
    done <<< "${rules}"
    ip route del "${cidr}" > /dev/null 2>&1 || true
  done

  clog debug "delete residual files of kubernetes"
  rm -rf /etc/kubernetes/
  rm -rf /var/lib/etcd
  rm -rf /var/lib/cni/
  rm -rf /var/lib/kubelet

  clog debug "delete binaries of kubernetes"
  rm -f /usr/local/bin/crictl /usr/local/bin/kubeadm /usr/local/bin/kubectl /usr/local/bin/kubelet /usr/local/bin/helm

  clog info "kubernetes uninstall success"
}

function docker_uninstall() {
  clog info "uninstalling docker"

  clog debug "stop docker"
  systemctl stop docker

  clog debug "delete residual files of docker"
  rm -rf /var/lib/docker
  rm /etc/systemd/system/docker.service
  rm /etc/docker/daemon.json
  rm /usr/bin/docker
  rm /usr/bin/dockerd
  umount /var/run/docker/netns/default
  rm -rf /var/run/docker

  clog info "docker uninstall success"
}

function containerd_uninstall() {
    clog info "uninstalling containerd"
    systemctl disable containerd --now
    rm -f /etc/crictl.yaml
    rm -rf /etc/cni
    rm -f /etc/systemd/system/containerd.service
    rm -f /usr/local/sbin/runc
    rm -f /usr/local/bin/containerd-shim-runc-v1
    rm -f /usr/local/bin/critest
    rm -f /usr/local/bin/ctr
    rm -f /usr/local/bin/containerd-shim
    rm -f /usr/local/bin/crictl
    rm -f /usr/local/bin/containerd
    rm -f /usr/local/bin/ctd-decoder
    rm -f /usr/local/bin/containerd-stress
    rm -f /usr/local/bin/containerd-shim-runc-v2
    rm -rf /opt/cni
    rm -rf /opt/containerd
    rm -rf /etc/containerd
    clog info "containerd uninstall success"
}

function cri_dockerd_uninstall() {
      clog info "uninstalling cri_dockerd"

      clog debug "stop cri_dockerd"
      systemctl stop cri-docker.service
      systemctl stop cri-docker.socket

      clog debug "delete residual files of cri_dockerd"
      rm -f /etc/systemd/system/cri-docker.socket
      rm -f /etc/systemd/system/cri-docker.service
      rm -f /usr/local/bin/cri-dockerd
      clog info "cri_dockerd uninstall success"
}

function clog() {
  TIMESTAMP=$(date +'%Y-%m-%d %H:%M:%S')
  case "$1" in
    debug)
      echo -e "$TIMESTAMP \033[36mDEBUG\033[0m $2"
      ;;
    info)
      echo -e "$TIMESTAMP \033[32mINFO\033[0m $2"
      ;;
    warn)
      echo -e "$TIMESTAMP \033[33mWARN\033[0m $2"
      ;;
    error)
      echo -e "$TIMESTAMP \033[31mERROR\033[0m $2"
      ;;
    *)
      ;;
  esac
}

function read_cluster_networks() {
  # The CNI cleanup needs the networks configured at installation time.
  NET_POD_CIDR=""
  NET_SERVICE_CIDR=""
  if [ -f /etc/kubecube/manifests/install.conf ]; then
    # tr -d '\r': the conf has been CRLF on every build made from a Windows
    # checkout, and a CIDR read with a trailing carriage return matches no rule at
    # all — the sweep ran, found nothing, and left twelve rules behind.
    NET_POD_CIDR=$(grep -E '^POD_CIDR=' /etc/kubecube/manifests/install.conf | tail -1 | cut -d'"' -f2 | tr -d '\r')
    NET_SERVICE_CIDR=$(grep -E '^SERVICE_CIDR=' /etc/kubecube/manifests/install.conf | tail -1 | cut -d'"' -f2 | tr -d '\r')
  fi
  NET_POD_CIDR=${NET_POD_CIDR:-10.244.0.0/16}
  NET_SERVICE_CIDR=${NET_SERVICE_CIDR:-10.96.0.0/12}
}

function main() {
  if [[ $# -ne 1 ]]; then
    echo "Expected exactly one uninstall target." >&2
    usage >&2
    return 2
  fi

  case "$1" in
    -h|--help) usage ;;
    kubecube) kubecube_uninstall ;;
    k8s) require_kubeadm && kubernetes_uninstall ;;
    docker)
      docker_uninstall
      cri_dockerd_uninstall
      ;;
    containerd) containerd_uninstall ;;
    all)
      require_kubeadm || return $?
      kubecube_uninstall || return $?
      kubernetes_uninstall || return $?
      docker_uninstall
      containerd_uninstall
      cri_dockerd_uninstall
      # Keep the network settings available until cluster cleanup has finished.
      rm -rf /etc/kubecube
      ;;
    *)
      printf 'Unknown uninstall target: %s\n' "$1" >&2
      usage >&2
      return 2
      ;;
  esac
}

main "$@"
