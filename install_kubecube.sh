#!/usr/bin/env bash
#
# Installs the platform chart on the pivot cluster.
#
# The values written here are the difference between "the chart's defaults" and
# "a cluster this installer just built". The chart's defaults assume a full
# upstream cluster and an online registry: they enable the monitoring and thanos
# hotplugs, they enable the console and the cloud shell, and they point at
# upstream image tags. None of that survives an offline arm64 install, so every
# one of those is written out explicitly below.

umask 077
source /etc/kubecube/manifests/utils.sh
source /etc/kubecube/manifests/install.conf
source /etc/kubecube/manifests/install-plan.sh || exit 2
workspace_release_values /etc/kubecube || exit 2

# The bundle records the image tag it was built with, so the values here and the
# images imported into the cluster come from one place. Guessing the tag would
# produce a release that never pulls.
if [ "${OFFLINE}" = "true" ]; then
  if [ ! -f "${OFFLINE_BUNDLE_DIR}/bundle.env" ]; then
    clog error "${OFFLINE_BUNDLE_DIR}/bundle.env is missing"
    exit 1
  fi
  # shellcheck source=/dev/null
  source "${OFFLINE_BUNDLE_DIR}/bundle.env"
fi

if [ -z "${KUBECUBE_IMAGE_TAG}" ]; then
  clog error "KUBECUBE_IMAGE_TAG is empty: offline installs take it from bundle.env, online installs have to set it in install.conf"
  exit 1
fi

# Verify the optional offline tool archive carried by the bundle when one was
# staged. The archive travels to a pre-mounted PVC (/import on the ToolSource
# Pod), so its checksum is recorded independently from the bundle manifest.
if [ "${OFFLINE}" = "true" ] && [ -n "${AGENTENV_TOOL_ARCHIVE_PATH:-}" ]; then
  tool_archive="${OFFLINE_BUNDLE_DIR}/${AGENTENV_TOOL_ARCHIVE_PATH#/}"
  if [ ! -f "${tool_archive}" ]; then
    clog error "the bundle tool archive is missing: ${tool_archive}"
    exit 1
  fi
  tool_archive_expected="${AGENTENV_TOOL_ARCHIVE_SHA256:-${KUBECUBE_AGENTENV_TOOL_ARCHIVE_SHA256:-}}"
  if [ -n "${tool_archive_expected}" ]; then
    tool_archive_actual=$(sha256sum "${tool_archive}" | awk '{print $1}')
    if [ "${tool_archive_actual}" != "${tool_archive_expected}" ]; then
      clog error "tool archive checksum mismatch: want ${tool_archive_expected}, got ${tool_archive_actual}"
      exit 1
    fi
  fi
  clog info "tool archive verified: ${AGENTENV_TOOL_ARCHIVE_PATH}"
fi

if [ -z "${KUBECUBE_IMAGE_REGISTRY}" ]; then
  KUBECUBE_IMAGE_REGISTRY="docker-hub.gitee.work"
fi
if [ -z "${KUBECUBE_IMAGE_PROJECT}" ]; then
  KUBECUBE_IMAGE_PROJECT="gitee-test"
fi

if [ "$(kubectl get nodes | wc -l)" -eq 2 ]
then
  # A one-node cluster has to run the platform's pods itself. k0s --single
  # already leaves the node untainted, so this only bites the kubeadm path; the
  # removal is harmless when there is no taint to remove.
  #
  # The removal itself lives in utils.sh because the member installer needs the
  # same thing for the same reason, on a cluster whose kubeconfig is not the one
  # KUBECONFIG points at.
  echo "[WARN]delete taint of master node while only one node found"
  untaint_single_node
fi

if [ ! -z ${KUBERNETES_BIND_ADDRESS} ]; then
  IPADDR=${KUBERNETES_BIND_ADDRESS}
fi

# validate_namespace_pool refuses a pool that would install something the operator
# did not mean. The chart refuses these too, but it refuses them after an
# `helm upgrade --install` has already pulled images and waited; a typo in
# install.conf should stop the install in the first second, and the message should
# say which value is wrong.
#
# The pool namespaces are exclusive: two environments in one namespace is exactly
# what the pool exists to prevent, so a duplicate is an error rather than a
# de-duplicated list. The source workspace is not part of the pool either — shared
# and exclusive environments have different lifecycles — and a name that is not a
# legal DNS subdomain would be rejected by the API server halfway through a create.
function validate_namespace_pool() {
  local raw=$1
  local source=${2:-agentenv-workloads}
  local seen=" " item
  local IFS=','
  for item in ${raw}; do
    item="$(printf '%s' "${item}" | tr -d '[:space:]')"
    if [ -z "${item}" ]; then
      clog error "AGENTENV_LOCAL_NAMESPACE_POOL has an empty entry: '${raw}'"
      return 1
    fi
    if ! printf '%s' "${item}" | grep -Eq '^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$'; then
      clog error "AGENTENV_LOCAL_NAMESPACE_POOL entry '${item}' is not a legal namespace name"
      return 1
    fi
    if [ "${item}" = "${source}" ]; then
      clog error "AGENTENV_LOCAL_NAMESPACE_POOL must not include the shared workspace '${source}'"
      return 1
    fi
    case "${seen}" in
      *" ${item} "*)
        clog error "AGENTENV_LOCAL_NAMESPACE_POOL lists '${item}' more than once: a pool namespace is exclusive to one environment"
        return 1
        ;;
    esac
    seen="${seen}${item} "
  done
  return 0
}

# detect_control_plane_cidrs resolves the addresses the kube-apiserver's Pod Proxy
# connects from, as the /32 list the chart passes to
# AGENTENV_POOL_PROXY_SOURCE_CIDRS.
#
# It matters because that address range is the only thing that admits a pooled
# environment's envd (18080) and noVNC (6080): the apiserver runs with hostNetwork,
# so it cannot be named by a namespaceSelector or a podSelector. Without it the chart
# leaves those ports closed, which is safe but means seed fails, so the one-click
# install resolves it from the cluster it just built instead of asking an operator to
# copy node IPs into a config file.
#
# The value is never hardcoded: it is read from the control-plane nodes of this
# cluster. AGENTENV_POOL_PROXY_SOURCE_CIDRS in install.conf overrides it for an
# apiserver reached through another address.
function detect_control_plane_cidrs() {
  local configured="${AGENTENV_POOL_PROXY_SOURCE_CIDRS:-}"
  if [ -n "${configured}" ]; then
    printf '%s' "${configured}"
    return 0
  fi

  # The address that matters is the one the apiserver's Pod Proxy actually leaves
  # from, and on a Calico IPIP pivot that is NOT the node's InternalIP. Measured on
  # this cluster: the apiserver is hostNetwork on the master's 172.20.0.37, but a
  # request to a Pod on another node is routed through tunl0 with source
  # 10.244.47.0/32, so a policy naming 172.20.0.37/32 blocks the proxy entirely and
  # the environment's seed never runs. Ask the kernel which source it would pick,
  # and only fall back to the node IP when no tunnel is in play.
  local cp_node cp_ip
  cp_node=$(kubectl get nodes --no-headers \
    -o custom-columns='ROLE:.metadata.labels.node-role\.kubernetes\.io/control-plane,NAME:.metadata.name' \
    2>/dev/null | awk '$1 != "<none>" {print $2; exit}')
  if [ -z "${cp_node}" ]; then
    cp_node=$(kubectl get nodes --no-headers \
      -o custom-columns='ROLE:.metadata.labels.node-role\.kubernetes\.io/master,NAME:.metadata.name' \
      2>/dev/null | awk '$1 != "<none>" {print $2; exit}')
  fi
  if [ -z "${cp_node}" ]; then
    return 0
  fi

  # A sample Pod IP from another node is what the proxy crosses the tunnel to reach.
  local sample
  sample=$(kubectl get pods -A -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.podIP}{"\n"}{end}' \
    2>/dev/null | awk -v n="${cp_node}" '$1 != n && $2 != "" {print $2; exit}')
  if [ -z "${sample}" ]; then
    sample=$(kubectl get pods -A -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' \
      2>/dev/null | awk '$1 != "" {print $1; exit}')
  fi

  local src=""
  if [ -n "${sample}" ]; then
    # `ip route get` on the control-plane node reports the source the kernel picks.
    src=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "${cp_node}" \
      "ip route get ${sample} 2>/dev/null | sed -n 's/.* src \\([0-9.]*\\).*/\\1/p'" 2>/dev/null | head -1)
  fi
  if [ -z "${src}" ]; then
    # No tunnel: the node's own address is the source.
    src=$(kubectl get nodes --no-headers \
      -o custom-columns='NAME:.metadata.name,IP:.status.addresses[?(@.type=="InternalIP")].address' \
      2>/dev/null | awk -v n="${cp_node}" '$1 == n {print $2; exit}')
  fi
  [ -n "${src}" ] || return 0
  printf '%s/32' "${src}"
}

# render_proxy_source_cidrs turns that CSV into the YAML sequence read by
# agentenv.local.pool.proxySourceCIDRs. An empty value renders an empty list, which
# the chart treats as "keep the pooled envd port closed".
function render_proxy_source_cidrs() {
  local raw=$1
  local item
  local IFS=','
  for item in ${raw}; do
    item="$(printf '%s' "${item}" | tr -d '[:space:]')"
    [ -n "${item}" ] || continue
    printf '        - "%s"\n' "${item}"
  done
}

# render_namespace_pool turns the comma-separated AGENTENV_LOCAL_NAMESPACE_POOL
# into the YAML sequence read by agentenv.local.namespacePool. It keeps the
# configured order; validation happened in validate_namespace_pool.
function render_namespace_pool() {
  local raw="${AGENTENV_LOCAL_NAMESPACE_POOL:-agentenv-isolated-0,agentenv-isolated-1}"
  local item
  local IFS=','
  for item in ${raw}; do
    item="$(printf '%s' "${item}" | tr -d '[:space:]')"
    [ -n "${item}" ] || continue
    printf '      - "%s"\n' "${item}"
  done
}

# Use the same kube-system DaemonSets as netmgmt's runtime verification.
# CNI is a bundle/install preference and can be stale on an existing cluster.
function netmgmt_policy_profile() {
  local requested="${NETMGMT_POLICY_PROFILE:-auto}" names name
  local calico=false cilium=false router=false
  case "$requested" in
    auto) ;;
    calico|cilium|cilium-1.16-standard|readonly)
      printf '%s\n' "$requested"
      return 0 ;;
    *)
      clog error "Invalid NETMGMT_POLICY_PROFILE. Use auto, calico, cilium, cilium-1.16-standard or readonly." >&2
      return 1 ;;
  esac

  if names=$(kubectl -n kube-system get daemonsets --request-timeout=10s \
      -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}'); then
    while IFS= read -r name; do
      case "$name" in
        calico-node) calico=true ;;
        cilium) cilium=true ;;
        kube-router|kuberouter) router=true ;;
      esac
    done <<< "$names"
    case "$calico:$cilium:$router" in
      true:false:false) echo calico; return 0 ;;
      false:true:false) echo cilium; return 0 ;;
    esac
  fi
  clog warn "Cannot identify a single supported CNI in kube-system. Using the readonly netmgmt profile." >&2
  echo readonly
}

function render_values() {
  local profile netmgmt_values=""
  if [[ ${NETMGMT_ENABLE:-false} == true ]]; then
    profile=$(netmgmt_policy_profile) || return 1
    clog info "netmgmt policy profile: $profile"
    netmgmt_values="netmgmt:
  policyProfile: \"$profile\""
  fi

  # k0s ships its own metrics-server, and the chart's subchart collides with it:
  # helm refuses to adopt the ServiceAccount k0s already created, and the whole
  # release fails with "exists and cannot be imported into the current release".
  # The cluster has metrics either way; this only decides who provides them.
  local metric_server="${METRIC_SERVER_ENABLE}"
  local namespace_pool proxy_cidrs proxy_list
  namespace_pool="$(render_namespace_pool)"
  proxy_cidrs="$(detect_control_plane_cidrs)"
  proxy_list="$(render_proxy_source_cidrs "${proxy_cidrs}")"
  if [ "${KUBERNETES_DISTRO}" = "k0s" ] && ! k0s_helm_metrics_enabled; then
    metric_server="false"
  fi

  # The metrics-server reference, chosen the way the bundle chose it: the public
  # mirror on a cn build, the project's own name elsewhere. A value that names a
  # registry is used as written by the sub chart, so the release pulls exactly what
  # the bundle carries.
  local metrics_server_image
  if [ "${ZONE}" = "cn" ]; then
    metrics_server_image="registry.cn-hangzhou.aliyuncs.com/google_containers/metrics-server:v0.7.2"
  else
    metrics_server_image="metrics-server:${KUBECUBE_IMAGE_TAG}"
  fi

  local agentenv_tool_source_mode="${AGENTENV_TOOL_SOURCE_MODE:-}"
  if [ -z "${agentenv_tool_source_mode}" ]; then
    if [ "${OFFLINE}" = "true" ]; then
      agentenv_tool_source_mode="offline"
    else
      agentenv_tool_source_mode="online"
    fi
  fi
  local agentenv_tool_import_claim="${AGENTENV_TOOL_IMPORT_CLAIM:-${KUBECUBE_AGENTENV_TOOL_IMPORT_CLAIM:-}}"
  local agentenv_tool_import_file="${AGENTENV_TOOL_IMPORT_FILE:-${KUBECUBE_AGENTENV_TOOL_IMPORT_FILE:-}}"

  if [[ $OFFLINE == true && $INGRESS_CONTROLLER_ENABLE == true && ! -s ${OFFLINE_BUNDLE_DIR:-}/bundle.images ]]; then
    clog warn "Verify both ingress controller and certgen in the offline image inventory before proceeding."
  fi

  local tool_import_node=""
  if [ "${AGENTENV_LOCAL_TOOL_IMPORT:-false}" = true ]; then
    if [[ "${OFFLINE}" != true || "${AGENTENV_ENABLE}" != true || "${agentenv_tool_source_mode}" != offline ||
          -n "${agentenv_tool_import_claim}" || "${OFFLINE_BUNDLE_DIR}" != /opt/kubecube-offline ||
          ! "${agentenv_tool_import_file}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ||
          "${AGENTENV_TOOL_ARCHIVE_PATH:-}" != "tools/${agentenv_tool_import_file}" ||
          ! "${tool_archive_expected:-}" =~ ^[a-f0-9]{64}$ ||
          -L "${OFFLINE_BUNDLE_DIR}/tools" || -L "${tool_archive}" ]]; then
      clog error "local tool import needs the verified offline archive under /opt/kubecube-offline/tools and no external claim"
      return 1
    fi
    tool_import_node=$(kubectl get nodes -o 'jsonpath={range .items[*]}{.metadata.labels.kubernetes\.io/hostname}{"\n"}{end}') || return 1
    if [[ ! "${tool_import_node}" =~ ^[[:alnum:]][[:alnum:]._-]*$ ]]; then
      clog error "local tool import requires one node with a hostname label"
      return 1
    fi
    agentenv_tool_import_claim="agentenv-tools-import"
  fi
  # The monitoring addon's Alertmanager secret hook uses a kubectl-tools image
  # whose architecture must match the node. The chart default is the published
  # amd64 image. An arm64 bundle defaults to the bundle's own image prefix and
  # tag; a full reference or registry/project/tag can override either.
  local kubectl_tools_arch="${ARCH:-}"
  if [ -z "${kubectl_tools_arch}" ]; then
    case "$(uname -m)" in
      aarch64 | arm64) kubectl_tools_arch="arm64" ;;
      *) kubectl_tools_arch="amd64" ;;
    esac
  fi
  local kubectl_tools_image="${KUBECUBE_KUBECTL_TOOLS_IMAGE:-}"
  if [ -z "${kubectl_tools_image}" ]; then
    local kubectl_tools_registry="${KUBECUBE_KUBECTL_TOOLS_REGISTRY:-}"
    local kubectl_tools_project="${KUBECUBE_KUBECTL_TOOLS_PROJECT:-}"
    local kubectl_tools_tag="${KUBECUBE_KUBECTL_TOOLS_TAG:-}"
    if [ "${kubectl_tools_arch}" = "arm64" ]; then
      kubectl_tools_registry="${kubectl_tools_registry:-${KUBECUBE_IMAGE_REGISTRY}}"
      kubectl_tools_project="${kubectl_tools_project:-${KUBECUBE_IMAGE_PROJECT}}"
      kubectl_tools_tag="${kubectl_tools_tag:-${KUBECUBE_IMAGE_TAG}}"
    else
      kubectl_tools_registry="${kubectl_tools_registry:-docker.io}"
      kubectl_tools_project="${kubectl_tools_project:-kubecube}"
      kubectl_tools_tag="${kubectl_tools_tag:-1.21.0}"
    fi
    kubectl_tools_image="${kubectl_tools_registry}/${kubectl_tools_project}/kubectl-tools:${kubectl_tools_tag}"
  fi

  clog info "render pivot values for kubecube chart values (image tag ${KUBECUBE_IMAGE_TAG})"
cat > render-values.yaml <<EOF
# pivot-value.yaml
#
# Written by install_kubecube.sh. Every key here is a deliberate deviation from
# the chart's defaults; see the comments at the top of that script.

global:
  # control-plane node IP which is used for exporting NodePort svc.
  nodeIP: ${IPADDR}

  hub:
    registry: ${KUBECUBE_IMAGE_REGISTRY}
    project: ${KUBECUBE_IMAGE_PROJECT}

  # Older bundles only record the common tag.
  images:
    kubecube: kubecube:${KUBECUBE_IMAGE_TAG}
    warden: warden:${KUBECUBE_IMAGE_TAG}
    wardenInit: warden-init:${KUBECUBE_WARDEN_INIT_TAG:-${KUBECUBE_IMAGE_TAG}}
    audit: audit:${KUBECUBE_AUDIT_TAG:-${KUBECUBE_IMAGE_TAG}}
    webconsole: webconsole:${KUBECUBE_WEBCONSOLE_TAG:-${KUBECUBE_IMAGE_TAG}}
    # The MCP server image is carried even when the component is off. Its entry
    # point needs the token secret and frontend proxy the chart renders with it;
    # the image is here so that enabling it through MCP_ENABLE needs no registry.
    mcp: mcp:${KUBECUBE_IMAGE_TAG}
    # The network-management component is optional, but its image is carried
    # so the switch below needs no registry.
    netmgmt: netmgmt:${KUBECUBE_NETMGMT_TAG:-${KUBECUBE_IMAGE_TAG}}
    cloudshell: cloudshell:${KUBECUBE_CLOUDSHELL_TAG:-${KUBECUBE_IMAGE_TAG}}
    frontend: frontend:${KUBECUBE_FRONTEND_TAG:-${KUBECUBE_IMAGE_TAG}}
    agentenv: agentenv:${KUBECUBE_AGENTENV_TAG:-${KUBECUBE_IMAGE_TAG}}
    envd: agentenv-envd:${KUBECUBE_AGENTENV_TAG:-${KUBECUBE_IMAGE_TAG}}
    agentenvBrowser: agentenv-browser:${KUBECUBE_AGENTENV_TAG:-${KUBECUBE_IMAGE_TAG}}
    agentenvRuntimeUbuntu: agentenv-runtime-ubuntu:${KUBECUBE_AGENTENV_TAG:-${KUBECUBE_IMAGE_TAG}}
    agentenvIdeVscode: agentenv-ide-vscode:${KUBECUBE_AGENTENV_TAG:-${KUBECUBE_IMAGE_TAG}}
    # Every other image the AgentEnv templates and runtime pods can request.
    agentenvPostgres: postgres:16-alpine
    agentenvCoreDNS: coredns:v1.11.1
    agentenvGit: git:2.45.2
    agentenvSocat: socat:latest
    pipelineScript: alpine:3.20
    pipelineBuilder: executor:v1.23.2-debug
    mcpSmoke: busybox:1.36
    dependenceJob: warden-dependence:${KUBECUBE_WARDEN_DEPENDENCE_TAG:-${KUBECUBE_IMAGE_TAG}}
    ingressController: ingress-nginx-controller:${KUBECUBE_INGRESS_CONTROLLER_TAG:-${KUBECUBE_IMAGE_TAG}}
    ingressControllerJob: ingress-nginx-kube-webhook-certgen:${KUBECUBE_INGRESS_CERTGEN_TAG:-${KUBECUBE_IMAGE_TAG}}
    localPathStorageProvisioner: rancher-local-path-provisioner:${KUBECUBE_LOCAL_PATH_PROVISIONER_TAG:-${KUBECUBE_IMAGE_TAG}}
    localPathStorageConfigmap: busybox:${KUBECUBE_LOCAL_PATH_CONFIGMAP_TAG:-${KUBECUBE_IMAGE_TAG}}
    metricsServer: ${KUBECUBE_METRICS_SERVER_IMAGE:-${metrics_server_image}}
    cfssl: cfssl:${KUBECUBE_CFSSL_TAG:-${KUBECUBE_IMAGE_TAG}}
    kubectl: bitnami-kubectl:${KUBECUBE_BITNAMI_KUBECTL_TAG:-${KUBECUBE_IMAGE_TAG}}
    # Monitoring addon Alertmanager secret hook (arch-matched kubectl-tools).
    kubectlTools: ${kubectl_tools_image}

  # the pre-install job mints the platform's TLS material with the bundled
  # cfssl image.
  certs:
    mode: auto

  # The hotplugs pull monitoring, thanos, logseer, logagent and elasticsearch,
  # which is several gigabytes of images this installer never staged. A cluster
  # that enables them installs nothing but ImagePullBackOff.
  hotPlugEnable:
    pivot:
      logseer: "disabled"
      logagent: "disabled"
      elasticsearch: "disabled"
      monitoring: "disabled"
      thanos: "disabled"
    common:
      logseer: "disabled"
      logagent: "disabled"
      elasticsearch: "disabled"
      monitoring: "disabled"
      thanos: "disabled"

  componentsEnable:
    kubecube: "true"
    warden: "true"
    audit: "true"
    webconsole: "true"
    cloudshell: "${CLOUDSHELL_ENABLE}"
    frontend: "${FRONTEND_ENABLE}"
    # Explicit switch from install.conf. Off by default like the chart; the
    # bundle carries the image (see images.mcp), so enabling it needs no network.
    # This only sets componentsEnable.mcp: /mcp keeps its session-token
    # authentication and /mcp/platform keeps its platform authorization.
    mcp: "${MCP_ENABLE:-false}"
    netmgmt: "${NETMGMT_ENABLE:-false}"
    agentenv: "${AGENTENV_ENABLE:-false}"

  dependencesEnable:
    ingressController: "${INGRESS_CONTROLLER_ENABLE}" # optional: the bundle stages its images
    localPathStorage: "${LOCAL_PATH_STORAGE_ENABLE}"
    metricServer: "${metric_server}"
  # The bundled controller runs on hostNetwork. Without a cloud load balancer
  # its LoadBalancer Service would stay pending forever, so expose it on the
  # nodes with the chart's internal NodePort option instead.
  ingressControllerServiceType: NodePort

  localKubeConfig: $(cat /root/.kube/config | base64 -w 0) # local cluster kubeconfig base64
  pivotKubeConfig: $(cat /root/.kube/config | base64 -w 0) # pivot cluster kubeconfig base64
${netmgmt_values}

frontend:
  tls:
    enabled: ${FRONTEND_TEST_TLS:-false}
    secretName: frontend-test-tls

# AgentEnv defaults to the local ServiceAccount identity when no explicit AK/SK
# is supplied. The workspace labels are optional and only pair together. The
# pool is the exclusive namespace set used by local dedicated_ns and AI working
# environments; the chart receives it as a list and passes the same names to the
# backend as comma-separated AGENTENV_LOCAL_NAMESPACE_POOL.
agentenv:
  cloudIDE:
    enabled: "${AGENTENV_CLOUD_IDE_ENABLE:-true}"
  # The installer uses the local pivot-cluster ServiceAccount identity, not the
  # Helm-provisioned KubeCube user identity the chart selects by default.
  cubeServiceAccount:
    create: false
  local:
    enabled: true
    namespacePool:
${namespace_pool}
    pool:
      # Control-plane addresses the apiserver Pod Proxy connects from, passed to the
      # backend as AGENTENV_POOL_PROXY_SOURCE_CIDRS. A pooled environment's envd and
      # noVNC are reachable from these addresses only; the apiserver runs with
      # hostNetwork, so it can only be named as an address range. Resolved from this
      # cluster's control-plane nodes, or from AGENTENV_POOL_PROXY_SOURCE_CIDRS when
      # set. An empty list keeps the port closed rather than open to every source.
      proxySourceCIDRs:
${proxy_list}
    workspace:
      tenant: "${AGENTENV_LOCAL_TENANT:-}"
      project: "${AGENTENV_LOCAL_PROJECT:-}"
  # Embedded tool source follows the agentenv component switch. Offline bundles
  # default to offline bootstrap and wait for a console upload or a pre-mounted
  # import PVC at /import; set AGENTENV_TOOL_IMPORT_CLAIM/FILE in install.conf to
  # wire a pre-staged archive instead.
  toolImportNode: "${tool_import_node}"
  toolSource:
    bootstrap:
      mode: "${agentenv_tool_source_mode}"
      importClaim: "${agentenv_tool_import_claim}"
      importFile: "${agentenv_tool_import_file}"

warden:
  containers:
    warden:
      args:
        cluster: "pivot-cluster"  # set current cluster name
EOF
}

# wait_platform_ready reports what is actually running, so a failed install says
# which component failed instead of only that helm gave up.
#
# The deployment count is part of the condition, not decoration: an empty
# namespace also has nothing that is not ready, so "no pod is unready" alone
# reports success for a release that installed nothing at all.
function wait_platform_ready() {
  clog info "waiting for the platform components"
  local expected=4
  local deadline=$((SECONDS + 600))
  while [ ${SECONDS} -lt ${deadline} ]; do
    local deploys rows
    rows=$(kubectl -n "${INSTALL_NAMESPACE}" get deploy -o custom-columns='DESIRED:.spec.replicas,UPDATED:.status.updatedReplicas,READY:.status.readyReplicas,AVAILABLE:.status.availableReplicas' --no-headers) || rows=""
    deploys=$(printf '%s\n' "$rows" | awk 'NF {n++} END {print n+0}')
    if [ "$deploys" -ge "$expected" ] && printf '%s\n' "$rows" | awk 'NF!=4 || $1+0<1 || $2!=$1 || $3!=$1 || $4!=$1 {exit 1}'; then
      kubectl -n "${INSTALL_NAMESPACE}" get deploy
      kubectl -n "${INSTALL_NAMESPACE}" get pods
      return 0
    fi
    sleep 10
  done

  clog error "the platform did not become ready in 600s (${deploys:-0} deployment(s) found, expected at least ${expected})"
  kubectl -n "${INSTALL_NAMESPACE}" get deploy
  kubectl -n "${INSTALL_NAMESPACE}" get pods
  /usr/local/bin/helm history kubecube -n "$INSTALL_NAMESPACE" --max 1
  kubectl -n "${INSTALL_NAMESPACE}" describe pods | tail -100
  exit 1
}

# AgentEnv is the only component with an exclusive-namespace pool, and the pool is
# what makes dedicated_ns and AI working environments possible in local mode. Check
# the configured list before rendering, so a bad one fails here rather than after a
# fifteen-minute install.
if [ "${AGENTENV_ENABLE}" = "true" ]; then
  validate_namespace_pool "${AGENTENV_LOCAL_NAMESPACE_POOL:-agentenv-isolated-0,agentenv-isolated-1}" \
    || exit 1
  clog info "agentenv namespace pool: ${AGENTENV_LOCAL_NAMESPACE_POOL:-agentenv-isolated-0,agentenv-isolated-1}"
fi

render_values || exit 1

# Render once before installing. A chart that cannot render would fail the install anyway,
# and a chart that renders without the warden's role installs a platform whose members
# cannot register: their warden gets 403, gives up after its deadline, and the member goes
# abnormal days later with nothing on the pivot to explain it. Both are cheaper to catch
# here than after a fifteen-minute wait.
clog info "checking the chart before installing it"
if ! /usr/local/bin/helm template kubecube /etc/kubecube/kubecube-chart -n "${INSTALL_NAMESPACE}" -f ./render-values.yaml "${release_values[@]}" > ./rendered-manifests.yaml; then
  clog error "the chart at /etc/kubecube/kubecube-chart does not render with this bundle's values"
  exit 1
fi
check_chart_grants_warden_role ./rendered-manifests.yaml || exit 1
if [ "${AGENTENV_ENABLE}" = "true" ]; then
  check_chart_provisions_agentenv_pool ./rendered-manifests.yaml \
    "${AGENTENV_LOCAL_NAMESPACE_POOL:-agentenv-isolated-0,agentenv-isolated-1}" || exit 1
fi

# The chart expects a pre-existing TLS Secret. Generate it only in the
# explicit lab profile, and never carry private keys in a bundle or values.
if [ "${FRONTEND_TEST_TLS:-false}" = true ] && [ "${FRONTEND_ENABLE}" = true ]; then
  (
    set -eo pipefail
    kubectl get namespace "${INSTALL_NAMESPACE}" >/dev/null 2>&1 || kubectl create namespace "${INSTALL_NAMESPACE}"
    if ! kubectl -n "${INSTALL_NAMESPACE}" get secret frontend-test-tls >/dev/null 2>&1; then
      temp=$(mktemp -d)
      trap 'rm -rf "$temp"' EXIT
      openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=${IPADDR}" \
        -addext "subjectAltName=IP:${IPADDR}" -keyout "$temp/key" -out "$temp/cert"
      kubectl -n "${INSTALL_NAMESPACE}" create secret tls frontend-test-tls --cert="$temp/cert" --key="$temp/key"
    fi
  )
  if [ "$?" -ne 0 ]; then exit 1; fi
fi

clog info "deploy kubecube"
# upgrade --install converges a rerun on the existing release and records each
# revision for helm rollback; the chart preserves agentenv-secrets and the
# workspace ownership through its lookup path.
if ! /usr/local/bin/helm upgrade --install kubecube -n "${INSTALL_NAMESPACE}" --create-namespace /etc/kubecube/kubecube-chart -f ./render-values.yaml "${release_values[@]}" --wait --timeout 15m; then
  clog error "Helm upgrade failed. Inspect the last revision before retrying."
  /usr/local/bin/helm history kubecube -n "$INSTALL_NAMESPACE" --max 1
  exit 1
fi

wait_platform_ready
clog info "kubecube is up in namespace ${INSTALL_NAMESPACE}"
