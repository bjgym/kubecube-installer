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

# AgentEnv namespace pool: the installer's half of the one-click contract.
#
# The chart owns the pool's shape — hack/verify-agentenv-local.sh renders it and
# asserts the Role, quota, limit range, isolation policy and labels. What only the
# installer can prove is the path between install.conf and that chart: that
# AGENTENV_LOCAL_NAMESPACE_POOL survives the translation into
# agentenv.local.namespacePool, that a malformed pool is refused before an
# install starts rather than after it, and that the rendered output really carries
# the namespaces the backend is then told to place environments in.
#
# It runs entirely offline: no cluster, no helm release, no images. It needs the
# chart next to the installer (../kubecube-chart by default) and helm on PATH.
#
# Usage: hack/verify-agentenv-pool.sh
#        CHART=../some-chart hack/verify-agentenv-pool.sh
#
# Exit codes follow the other scripts here: 0 passed, 1 failed, 2 a prerequisite
# was missing so nothing was verified.

set -uo pipefail

INSTALLER="${INSTALLER:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CHART="${CHART:-$(cd "${INSTALLER}/../kubecube-chart" 2>/dev/null && pwd || true)}"
RELEASE="${RELEASE:-kubecube}"
INSTALL_NS="${INSTALL_NS:-kubecube-system}"

failures=0

fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf '  ok: %s\n' "$*"; }

if [ -z "${CHART}" ] || [ ! -f "${CHART}/Chart.yaml" ]; then
  printf 'FAILED: no chart at %s; set CHART to the kubecube-chart checkout\n' "${CHART:-<unset>}" >&2
  exit 2
fi
if ! command -v helm > /dev/null 2>&1; then
  printf 'FAILED: helm is not on PATH\n' >&2
  exit 2
fi
if [ ! -f "${INSTALLER}/install_kubecube.sh" ] || [ ! -f "${INSTALLER}/utils.sh" ]; then
  printf 'FAILED: %s does not look like the installer checkout\n' "${INSTALLER}" >&2
  exit 2
fi

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
render_idx=0
absent_idx=0

# Only the functions under test are lifted out of their files, verbatim. Sourcing
# the whole scripts would run the installer, which needs a cluster and an
# /etc/kubecube/manifests tree.
{
  printf '%s\n' 'clog() { printf "[%s] %s\\n" "$1" "$2"; }'
  sed -n '/^# validate_namespace_pool refuses/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^function render_namespace_pool/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^function detect_control_plane_cidrs/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^function render_proxy_source_cidrs/,/^}/p' "${INSTALLER}/install_kubecube.sh"
  sed -n '/^# check_chart_provisions_agentenv_pool/,/^}/p' "${INSTALLER}/utils.sh"
} > "${workdir}/fns.sh"

if ! bash -n "${workdir}/fns.sh"; then
  printf 'FAILED: the pool functions do not source cleanly\n' >&2
  exit 1
fi

printf 'AgentEnv namespace pool (installer side)\n'

# 1. Format translation: the comma-separated value becomes a YAML sequence, order
#    preserved, whitespace tolerated because install.conf is hand-edited.
render_case() { # csv
  ( source "${workdir}/fns.sh"; AGENTENV_LOCAL_NAMESPACE_POOL="$1" render_namespace_pool )
}
expect_render() { # label csv expected
  local label=$1 csv=$2 expected=$3 got
  got="$(render_case "${csv}")"
  if [ "${got}" != "${expected}" ]; then
    fail "${label}: rendered '${got}', want '${expected}'"
  else
    pass "${label}"
  fi
}
expect_render 'the default pool is a two-entry sequence' 'agentenv-isolated-0,agentenv-isolated-1' \
'      - "agentenv-isolated-0"
      - "agentenv-isolated-1"'
expect_render 'a custom pool keeps its configured order' ' b , a ' \
'      - "b"
      - "a"'
expect_render 'an unset pool falls back to the default instead of rendering nothing' '' \
'      - "agentenv-isolated-0"
      - "agentenv-isolated-1"'

# 2. Validation: a pool namespace is exclusive to one environment, so these are
#    refused before an install starts. The message is checked because "helm
#    failed" is not a diagnosis an operator can act on.
refuse_case() { # label csv
  local label=$1 csv=$2 out
  if out="$( ( source "${workdir}/fns.sh"; validate_namespace_pool "${csv}" agentenv-workloads ) 2>&1 )"; then
    fail "${label}: accepted instead of refused"
  elif ! printf '%s' "${out}" | grep -q 'AGENTENV_LOCAL_NAMESPACE_POOL'; then
    fail "${label}: refused without naming AGENTENV_LOCAL_NAMESPACE_POOL: ${out}"
  else
    pass "${label}: refused"
  fi
}
accept_case() { # label csv
  local label=$1 csv=$2
  if ( source "${workdir}/fns.sh"; validate_namespace_pool "${csv}" agentenv-workloads ) > /dev/null 2>&1; then
    pass "${label}: accepted"
  else
    fail "${label}: refused but is legal"
  fi
}
accept_case 'the default pool' 'agentenv-isolated-0,agentenv-isolated-1'
accept_case 'a single-name pool' 'pool-only'
accept_case 'hyphenated and digit-suffixed names' 'env-7,pool-2b'
refuse_case 'a duplicate name would share one namespace' 'pool-a,pool-a'
refuse_case 'the shared workspace is not part of the pool' 'agentenv-workloads,pool-b'
refuse_case 'an empty entry' 'pool-a,,pool-b'
refuse_case 'a name the API server would reject' 'Pool-A'
refuse_case 'a name longer than a namespace allows' "$(printf 'a%.0s' $(seq 1 64))"

# 3. The rendered output must carry the names the backend is told to use, each
#    with its own binding, quota and limit range.
check_render() { # label csv
  local label=$1 csv=$2 out out_msg
  render_idx=$((render_idx + 1))
  out="${workdir}/render-pool-${render_idx}.yaml"
  # A comma inside --set-string separates keys, so the list goes in braces. That
  # is also how an operator writes a custom pool on the command line.
  if ! helm template "${RELEASE}" "${CHART}" -n "${INSTALL_NS}" \
    --set-string global.componentsEnable.agentenv=true \
    --set agentenv.cubeServiceAccount.create=false \
    --set-string "agentenv.local.namespacePool={${csv}}" > "${out}" 2> "${out}.err"; then
    fail "${label}: the chart does not render it"
    sed -e 's/^/       /' "${out}.err" >&2
    return
  fi
  if out_msg="$( ( source "${workdir}/fns.sh"; check_chart_provisions_agentenv_pool "${out}" "${csv}" ) 2>&1 )"; then
    pass "${label}: every namespace rendered with its binding and guardrails"
  else
    fail "${label}: incomplete render: ${out_msg}"
  fi
}
check_render 'the default pool' 'agentenv-isolated-0,agentenv-isolated-1'
check_render 'a custom pool' 'pool-a,pool-b'
check_render 'a single-name pool' 'pool-only'

# The control-plane Pod Proxy source. A pooled environment's envd is reachable
# through the apiserver only from these addresses, so the installer must resolve
# them from the cluster or take the operator's list, and must never invent one.
detect_case() { # label expected_csv [env override]
  local label=$1 expected=$2 override=${3-}
  local got
  got="$( ( source "${workdir}/fns.sh"; AGENTENV_POOL_PROXY_SOURCE_CIDRS="${override}" detect_control_plane_cidrs ) )"
  if [ "${got}" != "${expected}" ]; then
    fail "${label}: detected '${got}', want '${expected}'"
  else
    pass "${label}"
  fi
}
# kubectl and ssh are stubbed. The measured Calico IPIP case is the one that matters:
# the apiserver is hostNetwork on the master's node IP, yet crosses tunl0 to reach a
# Pod on another node with the tunnel's own source. A detection that returned the
# node IP would block the Pod Proxy entirely, so these cases assert the tunnel
# address wins, the worker's address never appears, and an explicit value overrides.
mkdir -p "${workdir}/stub"
cat > "${workdir}/stub/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *jsonpath*nodeName*) printf 'worker-1 10.9.9.50\n' ;;
  *jsonpath*podIP*)    printf '10.9.9.50\n' ;;
  *control-plane*)     printf 'true master-1\n<none> worker-1\n' ;;
  *InternalIP*)        printf 'master-1 10.9.9.9\n' ;;
  *)                   printf 'true master-1\n<none> worker-1\n' ;;
esac
STUB
chmod +x "${workdir}/stub/kubectl"
cat > "${workdir}/stub/ssh" <<'STUB'
#!/usr/bin/env bash
printf '10.244.47.0\n'
STUB
chmod +x "${workdir}/stub/ssh"
PATH="${workdir}/stub:${PATH}" detect_case \
  'the tunnel source wins over the node IP (Calico IPIP)' '10.244.47.0/32'
PATH="${workdir}/stub:${PATH}" detect_case \
  'an explicit list overrides detection' '10.1.1.1/32,10.1.1.2/32' '10.1.1.1/32,10.1.1.2/32'

render_cidrs() { # csv
  ( source "${workdir}/fns.sh"; render_proxy_source_cidrs "$1" )
}
got="$(render_cidrs '10.9.9.9/32,10.9.9.10/32')"
want='        - "10.9.9.9/32"
        - "10.9.9.10/32"'
if [ "${got}" != "${want}" ]; then
  fail "the control-plane list rendered as '${got}', want a two-entry YAML sequence"
else
  pass "the control-plane list renders as a YAML sequence"
fi
# An unresolved list must render no entry, so the chart keeps the port closed.
if [ -n "$(render_cidrs '')" ]; then
  fail 'an empty control-plane list rendered entries; the chart must keep envd closed'
else
  pass 'an empty control-plane list renders nothing, keeping envd closed'
fi

# 4. Outside local mode no pool is provisioned, and the check must report that
#    instead of passing vacuously on a release that has no namespaces to inspect.
check_absent() { # label helm args...
  local label=$1 out
  absent_idx=$((absent_idx + 1))
  out="${workdir}/absent-${absent_idx}.yaml"
  shift
  helm template "${RELEASE}" "${CHART}" -n "${INSTALL_NS}" "$@" > "${out}" 2>&1
  if ( source "${workdir}/fns.sh"; check_chart_provisions_agentenv_pool "${out}" 'agentenv-isolated-0' ) > /dev/null 2>&1; then
    fail "${label}: the pool check passed on a render that provisions no pool"
  else
    pass "${label}: no pool, and the check says so"
  fi
}
check_absent 'explicit AK/SK' \
  --set-string global.componentsEnable.agentenv=true \
  --set-string agentenv.cubeServiceAccount.accessKey=ak-test \
  --set-string agentenv.cubeServiceAccount.secretKey=sk-test
check_absent 'agentenv.local.enabled=false' \
  --set-string global.componentsEnable.agentenv=true \
  --set agentenv.cubeServiceAccount.create=false \
  --set-string agentenv.local.enabled=false
check_absent 'the component switched off' \
  --set-string global.componentsEnable.agentenv=false

if [ "${failures}" -ne 0 ]; then
  printf 'FAILED: %d agentenv pool check(s) failed\n' "${failures}" >&2
  exit 1
fi
printf 'PASSED: pool format, validation, rendering and the non-local modes\n'
