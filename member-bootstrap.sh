#!/usr/bin/env bash
#
# One command that joins this cluster to a KubeCube pivot.
#
# The console prints this, with the token and the addresses filled in:
#
#   curl -fsSL 'https://<pivot>:30444/api/v1/cube/install/bootstrap/member-bootstrap.sh?token=<once>&cluster=<name>' \
#     | bash -s -- --pivot <pivot>:30443 --cluster <name> --token <once>
#
# What it does, in order, and why each step is here rather than in the operator's
# head:
#
#   1. fetches the manifests and the chart from the pivot that is asking for this
#      cluster, not from a shared download host — an enterprise install has no
#      route to that host, and a busy pivot serving its own files is one fewer
#      thing to keep reachable;
#   2. fetches the registration credential — a ServiceAccount token on the pivot,
#      bound to the warden's rule set, not an administrator kubeconfig;
#   3. checks the three things that fail *after* a cluster is half-built and look
#      like a broken member afterwards: a loopback API server address, a
#      single-node cluster that keeps its control-plane taint, and a firewall
#      that refuses the pivot;
#   4. hands off to the installer's own install_member.sh, which is the path that
#      has been the supported one all along.
#
# Steps 3 and 4 are the installer's existing logic, invoked rather than
# reimplemented: this script's job is to get an operator from one command to the
# point where that installer runs, and to fail early and clearly when it cannot.

set -euo pipefail

# --------------------------------------------------------------- parameters
PIVOT=""
# The pivot's Kubernetes API server. Registration is the warden creating a Cluster
# object there, so the credential this command downloads is a Kubernetes
# credential and has to be presented to the API server. --pivot is cube's own
# HTTPS port, which the warden's heartbeats go to; the two are different servers
# and a command that names only one of them registers and never reports, or
# reports and never registers.
API_SERVER=""
CLUSTER_NAME=""
TOKEN=""
# Where the pivot serves the downloads. It is derived from --pivot when it is not
# given: the console's own address is the one the operator proved reachable, and
# its API is the pivot's NodePort on the same host.
CONSOLE_ORIGIN=""
MANIFEST_BASE="/etc/kubecube"
WORK_DIR="/tmp/kubecube-bootstrap"

usage() {
  cat <<'USAGE'
member-bootstrap.sh -- join this cluster to a KubeCube pivot in one command

  --pivot <host:30443>    where the member's warden REPORTS: cube's HTTPS NodePort
                          (required)
  --api-server <host:6443>
                          where the member REGISTERS: the pivot's Kubernetes API
                          server (required; the console fills it in)
  --cluster <name>        the name this cluster registers under (required)
  --token <token>         the one-time token the console issued (required)
  --console <url>         the console address downloads come from; default: the
                          pivot's host on the console's HTTPS NodePort, or the
                          value in the command's own URL when piped
  -h, --help              this text

Exit codes: 0 the member side is installed, 1 a check failed, 2 bad arguments.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --pivot) PIVOT="${2:-}"; shift 2 ;;
    --api-server) API_SERVER="${2:-}"; shift 2 ;;
    --cluster) CLUSTER_NAME="${2:-}"; shift 2 ;;
    --token) TOKEN="${2:-}"; shift 2 ;;
    --console) CONSOLE_ORIGIN="${2:-}"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *)
      echo "member-bootstrap: unknown argument '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

for pair in "pivot:${PIVOT}" "api-server:${API_SERVER}" "cluster:${CLUSTER_NAME}" "token:${TOKEN}"; do
  key="${pair%%:*}"
  value="${pair#*:}"
  if [ -z "${value}" ]; then
    echo "member-bootstrap: --${key} is required" >&2
    exit 2
  fi
done

if [ "$(id -u)" -ne 0 ]; then
  echo "member-bootstrap: run this as root (it installs into ${MANIFEST_BASE})" >&2
  exit 2
fi

# ------------------------------------------------------------- small helpers
info() { echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[32mINFO\033[0m $*"; }
warn() { echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[33mWARN\033[0m $*"; }
fail() {
  echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[31mERROR\033[0m $*" >&2
  exit 1
}

# TLS_VERIFY is what curl does about the pivot's certificate.
#
# A pivot serves the console over the certificate in `cube-tls-secret`, and the
# chart's "auto" mode makes that a SELF-SIGNED one it generates itself. A member's
# curl has no reason to trust it and no CA file to check it against, so the
# command as printed failed on the first download with
# "SSL certificate problem: self-signed certificate" — a failure that reads as a
# broken download rather than as the certificate the platform actually serves.
#
# The choice is made here, once, and it is deliberately NOT `-k` everywhere:
#   * when the operator's own CA bundle can verify the pivot, curl verifies it, so
#     a pivot with a proper certificate gets the protection it paid for;
#   * only when it cannot, and only for the pivot's own artefacts, is verification
#     dropped — and the reason is printed, because a silent downgrade is how a
#     MITM becomes invisible.
#
# The credential this command downloads is a one-use ServiceAccount token bounded
# to one cluster name, which is what keeps that downgrade from being a blank cheque.
CURL_TLS_ARGS=()
select_curl_tls() {
  local probe="${CONSOLE_ORIGIN}/api/v1/cube/install/bootstrap/member-bootstrap.sh?token=${TOKEN}&cluster=${CLUSTER_NAME}"
  if curl -fsSL --max-time 20 -o /dev/null "${probe}" 2> /dev/null; then
    info "the pivot's certificate verifies against this host's CA bundle"
    CURL_TLS_ARGS=()
    return 0
  fi
  warn "the pivot's certificate does not verify against this host's CA bundle (a self-signed install does this); continuing without verification for the pivot's own downloads only"
  warn "if this pivot is not the one you expect, stop now and ask for a command with a trusted certificate"
  CURL_TLS_ARGS=(--insecure)
  return 0
}

# fetch downloads one artifact from the pivot and checks it arrived whole.
#
# --fail is what turns an expired token into a clear refusal rather than an HTML
# error page saved under a .tar.gz name, which is the failure mode that makes a
# bootstrap look like a corrupt download.
fetch() {
  local name=$1 dest=$2
  local url="${CONSOLE_ORIGIN}/api/v1/cube/install/bootstrap/${name}?token=${TOKEN}&cluster=${CLUSTER_NAME}"

  info "fetching ${name} from ${CONSOLE_ORIGIN}"
  if ! curl -fsSL "${CURL_TLS_ARGS[@]}" --max-time 120 --retry 2 --retry-delay 2 -o "${dest}" "${url}"; then
    fail "cannot fetch ${name} from ${url}
       The token may have expired or been used already; ask the console for a new command."
  fi

  if [ ! -s "${dest}" ]; then
    fail "${name} arrived empty"
  fi
}

# pivot_host strips the port from --pivot, for the firewall check.
pivot_host() { printf '%s' "${PIVOT%%:*}"; }

# ------------------------------------------------------------ console origin
#
# The command's own URL is the best statement of what this host can reach: it is
# the address the fetch itself is about to use. When the script is piped, the URL
# is in BASH_EXECUTION_STRING; when it is saved and run, it is not, and the
# derived value is used instead.
if [ -z "${CONSOLE_ORIGIN}" ]; then
  if printf '%s' "${BASH_EXECUTION_STRING:-}" | grep -qE 'https?://'; then
    CONSOLE_ORIGIN=$(printf '%s' "${BASH_EXECUTION_STRING}" | grep -oE 'https?://[^/]*' | head -1)
  else
    # The console publishes on 30444 and the API on 30443. Taking the pivot host
    # and rewriting the port is right when both are NodePorts on the same node,
    # which is what the chart installs.
    CONSOLE_ORIGIN="https://$(pivot_host):30444"
    warn "--console was not given and the command's URL is not available; assuming ${CONSOLE_ORIGIN}"
  fi
fi

select_curl_tls

info "joining ${CLUSTER_NAME} to the pivot at ${PIVOT}, registering against ${API_SERVER}"

# ------------------------------------------------------------------- precheck
#
# Every check below guards a failure that happens *after* the installer has
# started, so the operator sees a half-built member and no reason. They are cheap
# and they are the difference between a command that works and one that needs a
# second visit.

# 1. The cluster this runs in has to be reachable by the pivot, and a loopback
#    address in its kubeconfig registers successfully and then breaks every call
#    the pivot makes to it.
if command -v kubectl > /dev/null 2>&1; then
  local_ep=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2> /dev/null || true)
  case "${local_ep}" in
    "" ) warn "cannot read this cluster's API server address; skipping the loopback check" ;;
    *127.0.0.1* | *localhost*)
      fail "this cluster's API server is ${local_ep}, which the pivot cannot reach.
       Point MEMBER_KUBECONFIG at a kubeconfig whose server is this cluster's routable address."
      ;;
    *) info "this cluster's API server is ${local_ep}" ;;
  esac
else
  warn "kubectl is not installed; the member side needs it and the installer will fetch one"
fi

# 2. A single-node cluster keeps its control-plane taint, so the member's own
#    warden never schedules and the install waits out its timeout.
if command -v kubectl > /dev/null 2>&1; then
  nodes=$(kubectl get nodes --no-headers 2> /dev/null | wc -l || echo 0)
  if [ "${nodes}" -eq 1 ]; then
    for taint in node-role.kubernetes.io/master node-role.kubernetes.io/control-plane; do
      node=$(kubectl get nodes --no-headers | awk 'NR==1{print $1}')
      if kubectl get node "${node}" -o go-template='{{range .spec.taints}}{{.key}}{{"\n"}}{{end}}' 2> /dev/null | grep -qx "${taint}"; then
        info "removing the ${taint} taint from the only node, or its warden cannot schedule"
        kubectl taint node "${node}" "${taint}-" > /dev/null 2>&1 || warn "could not remove the ${taint} taint"
      fi
    done
  fi
fi

# 3. The pivot has to be able to dial this cluster's API server. This host's own
#    firewall is what refuses it, and the pivot's address is the only information
#    an install has at this point.
if command -v ufw > /dev/null 2>&1 && ufw status 2> /dev/null | grep -q "^Status: active"; then
  port=${APISERVER_PORT:-6443}
  if ufw allow from "$(pivot_host)" to any port "${port}" proto tcp > /dev/null 2>&1; then
    info "allowed $(pivot_host) to reach this cluster's API server on ${port}"
    warn "that rule was added just now and does not survive a reboot; make it permanent"
  else
    warn "could not add the ufw rule for $(pivot_host) to reach ${port}"
  fi
fi

# ------------------------------------------------------------------- download
mkdir -p "${WORK_DIR}" "${MANIFEST_BASE}/manifests"
cd "${WORK_DIR}"

fetch manifests.tar.gz "${WORK_DIR}/manifests.tar.gz"
fetch kubecube-chart.tar.gz "${WORK_DIR}/kubecube-chart.tar.gz"

info "staging the manifests"
rm -rf "${MANIFEST_BASE}/manifests"
mkdir -p "${MANIFEST_BASE}/manifests"
tar -xzf "${WORK_DIR}/manifests.tar.gz" -C "${MANIFEST_BASE}/manifests" > /dev/null

if [ ! -f "${MANIFEST_BASE}/manifests/install_member.sh" ]; then
  fail "the manifests carry no install_member.sh; this pivot's bundle is incomplete"
fi

info "staging the chart"
rm -rf "${MANIFEST_BASE}/kubecube-chart"
mkdir -p "${MANIFEST_BASE}/kubecube-chart"
tar -xzf "${WORK_DIR}/kubecube-chart.tar.gz" -C "${MANIFEST_BASE}" > /dev/null
# The archive is named after the directory it contains, which is kubecube-chart;
# that is the layout install_member.sh's values renderer expects.
if [ ! -d "${MANIFEST_BASE}/kubecube-chart" ]; then
  fail "the chart archive did not unpack into ${MANIFEST_BASE}/kubecube-chart"
fi

# ---------------------------------------------------------------- credentials
#
# The pivot credential is fetched once and written where install_member.sh reads
# it. It is a ServiceAccount token on the pivot, minted for this request, not an
# administrator kubeconfig: the installer replaces it again with an in-cluster
# ServiceAccount token before it finishes.
PIVOT_KUBECONFIG="${WORK_DIR}/pivot-kubeconfig"
if [ -z "${MEMBER_KUBECONFIG:-}" ]; then
  MEMBER_KUBECONFIG="/etc/kubernetes/admin.conf"
fi
info "fetching the registration credential"
if ! curl -fsSL "${CURL_TLS_ARGS[@]}" --max-time 60 --retry 2 --retry-delay 2 \
  -o "${PIVOT_KUBECONFIG}" \
  "${CONSOLE_ORIGIN}/api/v1/cube/install/pivot-kubeconfig?token=${TOKEN}&cluster=${CLUSTER_NAME}"; then
  fail "cannot fetch the registration credential from ${CONSOLE_ORIGIN}
       The token is spent only when this succeeds; ask the console for a new command."
fi
chmod 0600 "${PIVOT_KUBECONFIG}"

# The credential has to actually work before the install starts, or the member is
# built and then fails to register, which is the state that needs a second visit.
#
# What "works" means here is exactly the one thing this credential exists to do:
# create a Cluster object on the pivot. It is deliberately NOT the old check —
# `get deploy kubecube` — because the account holds only `create clusters` plus
# discovery, by design. Reading the pivot's Deployment is FORBIDDEN for it, so that
# check reported "the credential cannot reach the pivot" on a credential that was
# working perfectly, and sent the operator looking at the network instead of at
# nothing at all. A check has to ask about the permission the credential has.
#
# `/version` is the reachability probe (discovery is granted, so this separates
# "cannot reach or cannot verify TLS" from "reached but not allowed"), and
# `create clusters --dry-run=server` is the permission probe: the API server
# answers whether this identity may register a cluster, without creating one.
if command -v kubectl > /dev/null 2>&1; then
  info "checking the pivot answers at ${API_SERVER}"
  if ! KUBECONFIG="${PIVOT_KUBECONFIG}" kubectl get --request-timeout=15s --raw /version > /dev/null 2>&1; then
    fail "the minted credential cannot reach the pivot's API server at ${API_SERVER}.
       The credential is a ServiceAccount token, so it only works against the
       Kubernetes API server — not against cube's console port.
       Check that ${API_SERVER} is reachable from this cluster and that its
       certificate is the one this credential carries."
  fi

  info "checking the credential may register a cluster"
  if ! KUBECONFIG="${PIVOT_KUBECONFIG}" kubectl create --request-timeout=15s --dry-run=server -o name \
    -f - > /dev/null 2>&1 << MANIFEST
apiVersion: cluster.kubecube.io/v1
kind: Cluster
metadata:
  name: ${CLUSTER_NAME}
MANIFEST
  then
    fail "the pivot accepted the credential but refused to let it create the Cluster object.
       The account is granted exactly one write, \`create clusters\`, so this means the
       pivot's chart is older than this binary or its role was edited.
       Run \`kubectl auth can-i create clusters.cluster.kubecube.io\` with this credential to confirm."
  fi
fi

# ------------------------------------------------------------------- install
#
# install_member.sh sources install.conf, and install.conf contains plain
# assignments — `INSTALL_KUBECUBE_MEMBER="false"`, `PIVOT_CUBE_HOST=""` — so an
# exported variable is overwritten the moment the file is read. Verified, not
# assumed: exporting PIVOT_CUBE_HOST and then sourcing the file leaves it empty.
#
# What does work is appending to the file, because bash lets the last assignment
# win. It is also what entry.sh and build-offline-bundle.sh already do, so this
# is the installer's own idiom rather than a new one.
#
# The file is the manifest copy this script just unpacked, not a shared one, so
# the overrides cannot leak into another install.
info "writing the member settings into install.conf"
cat >> "${MANIFEST_BASE}/manifests/install.conf" << CONF

#######################################################################
# written by member-bootstrap.sh -- these win over the values above
#######################################################################
INSTALL_KUBECUBE_PIVOT="false"
INSTALL_KUBECUBE_MEMBER="true"
PIVOT_CUBE_HOST="${PIVOT}"
PIVOT_API_SERVER="${API_SERVER}"
MEMBER_CLUSTER_NAME="${CLUSTER_NAME}"
PIVOT_KUBECONFIG="${PIVOT_KUBECONFIG}"
MEMBER_KUBECONFIG="${MEMBER_KUBECONFIG}"
CONF

info "running the installer"
/bin/bash "${MANIFEST_BASE}/manifests/install_member.sh"
status=$?
if [ "${status}" -ne 0 ]; then
  fail "the member installer exited ${status}"
fi

# --------------------------------------------------------------- confirmation
#
# A successful install and a registered member are two different facts: the
# deployment can be Running before the pivot has heard from it. Saying so here is
# cheaper than letting the operator discover it in the cluster list.
rm -rf "${WORK_DIR}"

cat <<EOF

==============================================================
 ${CLUSTER_NAME} is installed as a member of ${PIVOT}.
==============================================================

 The pivot lists it as "接入中" until its warden reports in, which
 usually takes under a minute. Refresh the cluster list to confirm.

 If it stays "接入中":
   - check that the pivot can reach this cluster's API server;
   - check that this cluster's 6443 is open to the pivot;
   - ask the console to show the cluster's status reason.

EOF
