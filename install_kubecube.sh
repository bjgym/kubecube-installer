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

function render_values() {
  # k0s ships its own metrics-server, and the chart's subchart collides with it:
  # helm refuses to adopt the ServiceAccount k0s already created, and the whole
  # release fails with "exists and cannot be imported into the current release".
  # The cluster has metrics either way; this only decides who provides them.
  local metric_server="${METRIC_SERVER_ENABLE}"
  if [ "${KUBERNETES_DISTRO}" = "k0s" ]; then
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
    # The MCP server image is in the bundle but the component stays off: its
    # entry point needs a token secret and the frontend proxy, which the chart
    # only renders together. An operator turns it on with
    # --set-string global.componentsEnable.mcp=true after installing the chart;
    # the image is here so that switch needs no registry.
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
    # Default off, like the chart default it overrides; the offline bundle does
    # carry the image (see images.mcp above), so turning it on needs no network.
    mcp: "false"
    netmgmt: "${NETMGMT_ENABLE:-false}"
    agentenv: "${AGENTENV_ENABLE:-false}"

  dependencesEnable:
    ingressController: "${INGRESS_CONTROLLER_ENABLE}" # optional: the bundle stages its images
    localPathStorage: "${LOCAL_PATH_STORAGE_ENABLE}"
    metricServer: "${metric_server}" # k0s ships its own, so this stays "false" there.
  # The bundled controller runs on hostNetwork. Without a cloud load balancer
  # its LoadBalancer Service would stay pending forever, so expose it on the
  # nodes with the chart's internal NodePort option instead.
  ingressControllerServiceType: NodePort

  localKubeConfig: $(cat /root/.kube/config | base64 -w 0) # local cluster kubeconfig base64
  pivotKubeConfig: $(cat /root/.kube/config | base64 -w 0) # pivot cluster kubeconfig base64

agentenv:
  # The installer uses the local pivot-cluster ServiceAccount identity, not the
  # Helm-provisioned KubeCube user identity the chart selects by default.
  cubeServiceAccount:
    create: false
  local:
    enabled: true
    workspace:
      tenant: "${AGENTENV_LOCAL_TENANT:-}"
      project: "${AGENTENV_LOCAL_PROJECT:-}"
  # Embedded tool source follows the agentenv component switch. Offline bundles
  # default to offline bootstrap and wait for a console upload or a pre-mounted
  # import PVC at /import; set AGENTENV_TOOL_IMPORT_CLAIM/FILE in install.conf to
  # wire a pre-staged archive instead.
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

render_values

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
