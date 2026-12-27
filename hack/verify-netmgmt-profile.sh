#!/usr/bin/env bash
# Copyright 2021 KubeCube Authors
# SPDX-License-Identifier: LicenseRef-MITC

# Exercise the pivot values renderer and the local chart without a cluster.
# Usage: [INSTALLER=...] [CHART=...] bash hack/verify-netmgmt-profile.sh
set -eo pipefail

INSTALLER="${INSTALLER:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CHART="$(cd "${CHART:-$INSTALLER/../kubecube-chart}" && pwd)"
[[ -f $INSTALLER/install_kubecube.sh && -f $CHART/Chart.yaml ]] || {
  echo 'Set INSTALLER and CHART to the installer and chart checkouts.' >&2
  exit 2
}
command -v helm >/dev/null || { echo 'helm is required' >&2; exit 2; }

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
export KUBECONFIG=/dev/null

# Never source install.conf or run the installer body. The renderer embeds
# the pivot kubeconfig in the values, even when using mocks.
sed -n -e '/^function netmgmt_policy_profile()/,/^}/p' \
       -e '/^function render_values()/,/^}/p' "$INSTALLER/install_kubecube.sh" |
  sed -e 's:/root/.kube/config:/dev/null:g' -e 's/\r$//' > "$workdir/functions.sh"
# shellcheck source=/dev/null
source "$workdir/functions.sh"
# shellcheck source=/dev/null
source <(sed -n '/^function params_process()/,/^}/p' "$INSTALLER/install.sh" | sed 's/\r$//')
clog() { :; }
k0s_helm_metrics_enabled() { return 1; }
detect_control_plane_cidrs() { :; }
render_proxy_source_cidrs() { :; }
render_namespace_pool() { :; }

# The installer calls kubectl in a command substitution. Leave markers so a
# malformed request cannot pass a readonly case by looking like an API error.
kubectl() {
  local args=" $* "
  touch probed
  if [[ ! $args =~ [[:space:]]get[[:space:]](ds|daemonsets?(\.apps)?)[[:space:]] ||
        ! $args =~ [[:space:]](-n|--namespace)(=|[[:space:]])kube-system[[:space:]] ||
        $args != *jsonpath=*'.metadata.name'* ]]; then
    touch unexpected-request
    return 1
  fi
  if [[ -n $mock_names ]]; then printf '%s\n' "$mock_names"; fi
  return "$mock_status"
}

fail() { printf 'FAIL (%s): %s\n' "$case_name" "$1" >&2; exit 1; }

# Variables consumed by the sourced renderer.
# shellcheck disable=SC2034
check() (
  local case_name=$1 expected=$2 mock_names=$3 mock_status=${4:-0}
  mkdir "$workdir/$case_name"
  cd "$workdir/$case_name"
  ARCH=amd64 IPADDR=192.0.2.1 ZONE=cn OFFLINE=false
  KUBECUBE_IMAGE_TAG=v-test KUBECUBE_IMAGE_REGISTRY=registry.example KUBECUBE_IMAGE_PROJECT=test
  AGENTENV_ENABLE=false AGENTENV_LOCAL_TOOL_IMPORT=false CLOUDSHELL_ENABLE=false FRONTEND_ENABLE=true
  INGRESS_CONTROLLER_ENABLE=false LOCAL_PATH_STORAGE_ENABLE=false METRIC_SERVER_ENABLE=false

  if [[ $expected == invalid ]]; then
    if render_values; then fail 'accepted an invalid profile'; fi
    [[ ! -e render-values.yaml ]] || fail 'wrote values despite an invalid profile'
    return
  fi
  render_values || fail 'could not render values'
  [[ ! -e unexpected-request ]] || fail 'expected a kube-system DaemonSet name query'
  helm template kubecube "$CHART" -n kubecube-system -f render-values.yaml > manifests.yaml
  if [[ $expected == disabled ]]; then
    [[ ! -e probed ]] || fail 'probed a disabled component'
    if grep -q '^  name: netmgmt$' manifests.yaml; then fail 'rendered a disabled component'; fi
    return
  fi
  if [[ ${NETMGMT_POLICY_PROFILE:-auto} == auto && ! -e probed ]]; then
    fail 'skipped CNI detection'
  fi
  if [[ ${NETMGMT_POLICY_PROFILE:-auto} != auto && -e probed ]]; then
    fail 'explicit profile should bypass detection'
  fi
  local actual
  actual=$(awk '$1 == "-" && $2 == "name:" && $3 == "NETMGMT_POLICY_PROFILE" {
    getline; if ($1 == "value:") { gsub(/"/, "", $2); print $2 }
  }' manifests.yaml)
  [[ $actual == "$expected" ]] || fail "expected $expected in the Deployment, got ${actual:-nothing}"
)

unset NETMGMT_POLICY_PROFILE
NETMGMT_ENABLE=true INSTALL_KUBERNETES=true KUBERNETES_DISTRO=k0s CNI=cilium
check k0s-cilium cilium $'kube-proxy\ncilium'
CNI=calico check k0s-calico calico calico-node
CNI=kuberouter check k0s-router readonly kube-router
KUBERNETES_DISTRO=kubeadm CNI=calico check kubeadm-calico calico calico-node

# A bundle's default can disagree with an existing cluster on a rerun.
INSTALL_KUBERNETES=false
NETMGMT_POLICY_PROFILE=auto check stale-default calico $'calico-node\nkube-proxy'
unset CNI
NODE_MODE=master MASTER_IP=192.0.2.1 ZONE=cn
(params_process) || { echo 'An existing cluster should not require a CNI setting' >&2; exit 1; }
if (INSTALL_KUBERNETES=true params_process); then
  echo 'A new cluster must still require a CNI setting' >&2
  exit 1
fi
check existing-cilium cilium cilium
check mixed readonly $'calico-node\ncilium'
check mixed-router readonly $'kube-router\ncalico-node'
check unrelated readonly $'cilium-operator\ncalico-node-extra'
check empty readonly ''
check partial-error readonly calico-node 1
NETMGMT_ENABLE=false check disabled disabled cilium
NETMGMT_POLICY_PROFILE=readonly check locked readonly cilium
NETMGMT_POLICY_PROFILE=calico check explicit-calico calico cilium
NETMGMT_POLICY_PROFILE=cilium check explicit-cilium cilium calico-node
NETMGMT_POLICY_PROFILE=cilium-1.16-standard check legacy cilium-1.16-standard calico-node
NETMGMT_POLICY_PROFILE=bogus check invalid invalid cilium
echo 'netmgmt policy profile checks passed'
