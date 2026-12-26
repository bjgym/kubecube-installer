#!/usr/bin/env bash
# Read-only health check for an existing installation.
set -euo pipefail
[[ $# == 0 ]] || { echo 'Usage: INSTALL_NAMESPACE=kubecube-system bash hack/check-installed.sh' >&2; exit 2; }
command -v kubectl >/dev/null || { echo 'Provide kubectl and an authorized kubeconfig.' >&2; exit 2; }
ns=${INSTALL_NAMESPACE:-kubecube-system}
ctx=$(kubectl config current-context) || exit 2
echo "Check only. Context=$ctx namespace=$ns"
k=(kubectl --context "$ctx" --request-timeout=20s)
"${k[@]}" get --raw /readyz
echo
"${k[@]}" get nodes
"${k[@]}" wait --for=condition=Ready nodes --all --timeout=10s
"${k[@]}" -n "$ns" get deployments
"${k[@]}" -n "$ns" wait --for=condition=Available deployments --all --timeout=10s
echo 'API ready, nodes Ready and deployments Available.'
