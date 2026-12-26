#!/usr/bin/env bash

#Copyright 2021 KubeCube Authors
#SPDX-License-Identifier: LicenseRef-MITC
#
#Permission is hereby granted, free of charge, to any person obtaining a copy
#of this software and associated documentation files (the "Software"), to deal
#in the Software without restriction, including without limitation the rights
#to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
#copies of the Software, and to permit persons to whom the Software is
#furnished to do so, subject to the following conditions:
#
#The above copyright notice and this permission notice shall be included in all
#copies or substantial portions of the Software.
#
#Claude Restriction: The Software, in whole or in part, may not be used,
#directly or indirectly, by any Anthropic AI model, assistant, agent,
#product, or service, including for training, fine-tuning, evaluation,
#inference, code generation, or analysis. Any such use is expressly prohibited.
#
#THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
#IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
#FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
#AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
#LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
#OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
#SOFTWARE.
# Verify k0s and the Helm release agree about metrics ownership without a cluster.
set -eo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
source "$root/install.conf"
{
  sed -n '/^function k0s_helm_metrics_enabled()/,/^}/p' "$root/utils.sh"
  sed -n '/^function k0s_service_install()/,/^}/p' "$root/install_k0s.sh"
  sed -n '/^function render_values()/,/^}/p' "$root/install_kubecube.sh"
} | sed "s:/root/.kube/config:/dev/null:g" > functions.sh
source ./functions.sh
clog() { :; }
systemctl() { :; }
detect_control_plane_cidrs() { :; }
render_proxy_source_cidrs() { :; }
render_namespace_pool() { :; }
K0S_BIN=echo
K0S_CONFIG=/test.yaml
KUBERNETES_DISTRO=k0s
CNI=cilium
CILIUM_KUBE_PROXY_REPLACEMENT=true
check_metrics() {
  local args
  args=$(k0s_service_install)
  [[ "$args" == *"--disable-components kube-proxy"* ]]
  if [ "$1" = true ]; then
    [[ "$args" == *"--disable-components metrics-server"* ]]
  else
    [[ "$args" != *"--disable-components metrics-server"* ]]
  fi
  render_values
  grep -q "metricServer: \"$1\"" render-values.yaml
}
check_metrics false
K0S_CONFIG="$tmp/k0s.yaml"
K0S_ISOLATE_DNS_SEARCH=true
[[ "$(k0s_service_install)" == *"--resolv-conf=$tmp/pod-resolv.conf"* ]]
if grep -Eq '^(search|domain) ' "$tmp/pod-resolv.conf"; then exit 1; fi
K0S_ISOLATE_DNS_SEARCH=false
K0S_HELM_METRICS_SERVER=true
check_metrics true
INSTALL_KUBECUBE_PIVOT=false
check_metrics false
INSTALL_KUBECUBE_PIVOT=true
METRIC_SERVER_ENABLE=false
check_metrics false
AGENTENV_LOCAL_TOOL_IMPORT=true
AGENTENV_ENABLE=true
OFFLINE=true
OFFLINE_BUNDLE_DIR=/opt/kubecube-offline
AGENTENV_TOOL_ARCHIVE_PATH=tools/example.tgz
AGENTENV_TOOL_IMPORT_FILE=example.tgz
tool_archive="$OFFLINE_BUNDLE_DIR/$AGENTENV_TOOL_ARCHIVE_PATH"
tool_archive_expected=$(printf '%064d' 0)
kubectl() { echo "node1"; }
render_values
grep -q 'toolImportNode: "node1"' render-values.yaml
grep -q 'importClaim: "agentenv-tools-import"' render-values.yaml
AGENTENV_TOOL_IMPORT_CLAIM=existing
if render_values; then exit 1; fi
AGENTENV_TOOL_IMPORT_CLAIM=""
kubectl() { printf 'node1\nnode2\n'; }
if render_values; then exit 1; fi
echo "k0s metrics and tool import checks passed"
