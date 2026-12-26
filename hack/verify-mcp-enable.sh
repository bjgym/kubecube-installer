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

# Verify the installer's explicit MCP_ENABLE switch without a cluster.
#
# The switch is only real if install.conf defaults it off, the installer renders
# it as global.componentsEnable.mcp, the offline bundle carries it through its
# build/repack path, and enabling it reaches the chart with the existing image
# name and authentication wiring. No cluster, no helm release and no images are
# required; helm and the chart next to the installer are.
#
# Usage: hack/verify-mcp-enable.sh

set -eo pipefail

INSTALLER="${INSTALLER:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CHART="${CHART:-$(cd "${INSTALLER}/../kubecube-chart" 2>/dev/null && pwd || true)}"

if [ -z "${CHART}" ] || [ ! -f "${CHART}/Chart.yaml" ]; then
  printf 'FAILED: no chart at %s; set CHART to the kubecube-chart checkout\n' "${CHART:-<unset>}" >&2
  exit 2
fi
if ! command -v helm > /dev/null 2>&1; then
  printf 'FAILED: helm is not on PATH\n' >&2
  exit 2
fi
if [ ! -f "${INSTALLER}/install_kubecube.sh" ] || [ ! -f "${INSTALLER}/install.conf" ]; then
  printf 'FAILED: %s does not look like the installer checkout\n' "${INSTALLER}" >&2
  exit 2
fi

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

source "${INSTALLER}/install.conf"

# Keep only the functions that render the values; the rest of the installer
# needs a cluster, /etc/kubecube and rollback state.
{
  sed -n '/^function k0s_helm_metrics_enabled()/,/^}/p' "${INSTALLER}/utils.sh"
  sed -n '/^function detect_control_plane_cidrs()/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^function render_proxy_source_cidrs()/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^function render_namespace_pool()/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^function render_values()/,/^}/p' "${INSTALLER}/install_kubecube.sh"
} | sed 's:/root/.kube/config:/dev/null:g' > "${workdir}/functions.sh"
source "${workdir}/functions.sh"

cd "${workdir}"
clog() { :; }
detect_control_plane_cidrs() { :; }
render_proxy_source_cidrs() { :; }
render_namespace_pool() { :; }

ZONE=""
KUBERNETES_DISTRO="k0s"
ARCH="amd64"
KUBECUBE_IMAGE_TAG="v-test"
KUBECUBE_IMAGE_REGISTRY="registry.example"
KUBECUBE_IMAGE_PROJECT="project"

check_installer_switch() {
  if ! grep -q '^MCP_ENABLE="false"$' "${INSTALLER}/install.conf"; then
    printf 'FAIL: install.conf must default MCP_ENABLE to false\n' >&2
    exit 1
  fi
  if ! grep -Fq 'mcp: "${MCP_ENABLE:-false}"' "${INSTALLER}/install_kubecube.sh"; then
    printf 'FAIL: install_kubecube.sh must render componentsEnable.mcp from MCP_ENABLE\n' >&2
    exit 1
  fi
  if grep -Eq '^[[:space:]]*mcp: "false"$' "${INSTALLER}/install_kubecube.sh"; then
    printf 'FAIL: install_kubecube.sh still hardcodes componentsEnable.mcp=false\n' >&2
    exit 1
  fi
  if ! grep -Fq -- '--wait' "${INSTALLER}/install_kubecube.sh"; then
    printf 'FAIL: the Helm install must keep --wait\n' >&2
    exit 1
  fi
}

check_bundle_switch() {
  local f="${INSTALLER}/build-offline-bundle.sh"
  for needle in 'BUNDLE_MCP_ENABLE=' 'MCP_ENABLE=${BUNDLE_MCP_ENABLE:-${MCP_ENABLE:-false}}' 'MCP_ENABLE="${MCP_ENABLE}"'; do
    if ! grep -Fq "${needle}" "${f}"; then
      printf 'FAIL: build-offline-bundle.sh is missing %s\n' "${needle}" >&2
      exit 1
    fi
  done
  if ! grep -Fq 'MCP_ENABLE is' "${f}"; then
    printf 'FAIL: repack must compare MCP_ENABLE\n' >&2
    exit 1
  fi
}

expect_mcp_absent() {
  if grep -q '^  name: kubecube-mcp$' "$1"; then
    printf 'FAIL: kubecube-mcp rendered while MCP_ENABLE=false\n' >&2
    exit 1
  fi
}

expect_mcp_present() {
  local out=$1
  grep -q '^  name: kubecube-mcp$' "${out}" || { printf 'FAIL: kubecube-mcp Deployment missing\n' >&2; exit 1; }
  grep -q '^          image: "registry.example/project/mcp:v-test"$' "${out}" || { printf 'FAIL: mcp image name/tag does not follow the bundle hub and tag\n' >&2; exit 1; }
  grep -q '^            location = /mcp {' "${out}" || { printf 'FAIL: the console /mcp route is missing\n' >&2; exit 1; }
  grep -q '^            location = /mcp/platform {' "${out}" || { printf 'FAIL: the platform /mcp/platform route is missing\n' >&2; exit 1; }
  grep -q '^            - name: MCP_TOKEN_SECRET$' "${out}" || { printf 'FAIL: the session-token auth wiring is missing\n' >&2; exit 1; }
}

check_installer_switch
check_bundle_switch

MCP_ENABLE=false
render_values
grep -q '^    mcp: "false"$' render-values.yaml || { printf 'FAIL: MCP_ENABLE=false did not render mcp false\n' >&2; exit 1; }
helm template kubecube "${CHART}" -n kubecube-system -f render-values.yaml > "${workdir}/off.yaml"
expect_mcp_absent "${workdir}/off.yaml"

MCP_ENABLE=true
render_values
grep -q '^    mcp: "true"$' render-values.yaml || { printf 'FAIL: MCP_ENABLE=true did not render mcp true\n' >&2; exit 1; }
helm template kubecube "${CHART}" -n kubecube-system -f render-values.yaml > "${workdir}/on.yaml"
expect_mcp_present "${workdir}/on.yaml"

printf 'MCP_ENABLE checks passed\n'
