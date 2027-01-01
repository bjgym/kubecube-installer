#!/usr/bin/env bash
#
# Builds the offline bundle.
#
# This is a *build* tool: it runs on a host that has network access, docker and
# Go, and it produces a directory that carries everything an install needs, so
# the install itself can run on a machine with no network at all.
#
#   ./build-offline-bundle.sh
#   OUT=/opt/kubecube-offline WORKSPACE=/root/kubecube-src ./build-offline-bundle.sh
#
# What it collects:
#
#   k0s/k0s-<arch>        the k0s binary, extracted from the released image
#   images/*.tar          every image the cluster and the platform need, saved
#                         under the names the manifests will ask for
#   charts/kubecube-chart the platform chart, from the workspace
#   charts/cilium         the Cilium chart, pulled as an OCI artifact
#   bin/helm bin/kubectl  the binaries the offline install cannot download
#   manifests/            the installer scripts
#   bundle.env            the image tag and the versions this bundle carries
#   bundle.manifest       sha256 of every file above
#
# bundle.env records the tags used for the images saved in this bundle.
# The pivot and member installers render those same tags into the chart.

set -euo pipefail

# ------------------------------------------------------------------ settings

WORKSPACE=${WORKSPACE:-/root/kubecube-src}
OUT=${OUT:-/opt/kubecube-offline}
KUBECUBE_VERSION=${KUBECUBE_VERSION:-v1.9.2}
BUILD_DATE=${BUILD_DATE:-$(date +%Y%m%d)}
IMAGE_REGISTRY=${IMAGE_REGISTRY:-docker-hub.gitee.work}
IMAGE_PROJECT=${IMAGE_PROJECT:-gitee-test}
PUSH_IMAGES=${PUSH_IMAGES:-false}
REGISTRY_USER=${REGISTRY_USER:-gitee}
REGISTRY_PASSWORD=${REGISTRY_PASSWORD:-gitee}
USE_CHART_TAGS=${USE_CHART_TAGS:-false}
HELM_VERSION=${HELM_VERSION:-v3.14.4}
# kubectl tracks the cluster version; keep the two in step with install.conf.
KUBECTL_VERSION=${KUBECTL_VERSION:-v1.28.15}
LOCAL_PATH_VERSION=${LOCAL_PATH_VERSION:-v0.0.28}
CFSSL_VERSION=${CFSSL_VERSION:-v1.6.5}
# The chart's metrics-server sub chart default; keep the two in step.
METRICS_SERVER_VERSION=${METRICS_SERVER_VERSION:-v0.7.2}
AUDIT_IMAGE_TAG=${AUDIT_IMAGE_TAG:-v1.2.0}
WEBCONSOLE_IMAGE_TAG=${WEBCONSOLE_IMAGE_TAG:-v1.3.0}
WARDEN_INIT_IMAGE_TAG=${WARDEN_INIT_IMAGE_TAG:-v1.8.2}
WARDEN_DEPENDENCE_IMAGE_TAG=${WARDEN_DEPENDENCE_IMAGE_TAG:-v1.2.0}
CFSSL_IMAGE_TAG=${CFSSL_IMAGE_TAG:-v1.6.5}
BITNAMI_KUBECTL_IMAGE_TAG=${BITNAMI_KUBECTL_IMAGE_TAG:-1.25.7}
INGRESS_CONTROLLER_IMAGE_TAG=${INGRESS_CONTROLLER_IMAGE_TAG:-v1.2.0}
INGRESS_CERTGEN_IMAGE_TAG=${INGRESS_CERTGEN_IMAGE_TAG:-v1.1.1}
LOCAL_PATH_PROVISIONER_TAG=${LOCAL_PATH_PROVISIONER_TAG:-v0.0.19-m}
LOCAL_PATH_CONFIGMAP_TAG=${LOCAL_PATH_CONFIGMAP_TAG:-latest-m}
# The frontend image's two bases. Its Dockerfile pins them too; these are what the
# builder pulls from a mirror this network can reach before building it. The
# builder stage moved to Node 24 when the console moved to React 19/Vite, and the
# base is the alpine variant the Dockerfile names.
NODE_VERSION=${NODE_VERSION:-24}
NGINX_VERSION=${NGINX_VERSION:-1.27}
# Flipped to true by build_frontend_image when it actually builds that image, and
# written into the bundle's install.conf. A bundle whose workspace has no
# kubecube-front is still a valid bundle, with the feature off.
FRONTEND_ENABLE=${FRONTEND_ENABLE:-false}
BUNDLE_AGENTENV_ENABLE=${AGENTENV_ENABLE:-}
BUNDLE_AGENTENV_CLOUD_IDE_ENABLE=${AGENTENV_CLOUD_IDE_ENABLE:-}
BUNDLE_AGENTENV_CLOUD_IDE_REQUIRE_PRESETS=${AGENTENV_CLOUD_IDE_REQUIRE_PRESETS:-}
BUNDLE_MCP_ENABLE=${MCP_ENABLE:-}
BUNDLE_AGENTENV_LEGACY_RUNTIMES=${AGENTENV_LEGACY_RUNTIMES:-}
BUNDLE_AGENTENV_LOCAL_TOOL_IMPORT=${AGENTENV_LOCAL_TOOL_IMPORT:-}
BUNDLE_AGENTENV_TOOL_ARCHIVE=${AGENTENV_TOOL_ARCHIVE:-}
BUNDLE_AGENTENV_TOOL_IMPORT_CLAIM=${AGENTENV_TOOL_IMPORT_CLAIM:-}
BUNDLE_AGENTENV_TOOL_IMPORT_FILE=${AGENTENV_TOOL_IMPORT_FILE:-}
BUNDLE_AGENTENV_TOOL_SOURCE_MODE=${AGENTENV_TOOL_SOURCE_MODE:-}

INSTALLER_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Sourced through sed rather than directly. A Windows checkout hands this file
# over with CRLF, and bash then reports every line as "$'\r': command not
# found"; the build host may be either kind of checkout, so read the values
# without depending on which one it is.
# shellcheck source=/dev/null
source <(sed 's/\r$//' "${INSTALLER_DIR}/install.conf")

# The repository's install.conf is the default. These settings can still be chosen
# per bundle from the environment, which is how one build host produces both a
# k0s bundle and a kubeadm bundle (with or without agentenv) without editing the
# repository between runs. They are read after the file is sourced, so the
# environment wins over install.conf.
KUBERNETES_DISTRO=${BUNDLE_DISTRO:-${KUBERNETES_DISTRO}}
KUBERNETES_VERSION=${BUNDLE_KUBERNETES_VERSION:-${KUBERNETES_VERSION}}
AGENTENV_ENABLE=${BUNDLE_AGENTENV_ENABLE:-${AGENTENV_ENABLE:-false}}
AGENTENV_CLOUD_IDE_ENABLE=${BUNDLE_AGENTENV_CLOUD_IDE_ENABLE:-${AGENTENV_CLOUD_IDE_ENABLE:-true}}
AGENTENV_CLOUD_IDE_REQUIRE_PRESETS=${BUNDLE_AGENTENV_CLOUD_IDE_REQUIRE_PRESETS:-${AGENTENV_CLOUD_IDE_REQUIRE_PRESETS:-false}}
MCP_ENABLE=${BUNDLE_MCP_ENABLE:-${MCP_ENABLE:-false}}
# Opt into legacy images only for upgrades that still need them.
AGENTENV_LEGACY_RUNTIMES=${BUNDLE_AGENTENV_LEGACY_RUNTIMES:-${AGENTENV_LEGACY_RUNTIMES:-false}}
# Optional prebuilt offline tool archive. When set, the bundle copies it under
# tools/ and writes an independent tools/SHA256SUMS checksum manifest. The
# target expects the archive on a PVC mounted read-only at /import.
AGENTENV_LOCAL_TOOL_IMPORT=${BUNDLE_AGENTENV_LOCAL_TOOL_IMPORT:-${AGENTENV_LOCAL_TOOL_IMPORT:-false}}
AGENTENV_TOOL_ARCHIVE=${BUNDLE_AGENTENV_TOOL_ARCHIVE:-${AGENTENV_TOOL_ARCHIVE:-}}
AGENTENV_TOOL_IMPORT_CLAIM=${BUNDLE_AGENTENV_TOOL_IMPORT_CLAIM:-${AGENTENV_TOOL_IMPORT_CLAIM:-}}
AGENTENV_TOOL_IMPORT_FILE=${BUNDLE_AGENTENV_TOOL_IMPORT_FILE:-${AGENTENV_TOOL_IMPORT_FILE:-}}
AGENTENV_TOOL_SOURCE_MODE=${BUNDLE_AGENTENV_TOOL_SOURCE_MODE:-${AGENTENV_TOOL_SOURCE_MODE:-}}
AGENTENV_TOOL_ARCHIVE_RELPATH=""
AGENTENV_TOOL_ARCHIVE_SHA256=""

# Default the build mode here, too: the script runs with set -u and
# BUNDLE_MINIMAL is read in preflight and Main, where an unset one aborts the
# build before it starts ("BUNDLE_MINIMAL: unbound variable").
BUNDLE_MINIMAL=${BUNDLE_MINIMAL:-false}

# Repack mode is for changes to the installer scripts only. It verifies the
# existing bundle and its artifact settings first, then reuses the images,
# charts, binaries and offline packages while replacing only the scripts and
# bundle metadata. It never builds, saves or pushes images.
BUNDLE_REPACK_ONLY=${BUNDLE_REPACK_ONLY:-false}

# The scripts copied into manifests/ (entry.sh is also copied to the bundle root).
INSTALLER_BUNDLE_SCRIPT_FILES=(
  entry.sh install.sh install-plan.sh install_k8s.sh install_k0s.sh install_kubecube.sh install_member.sh utils.sh
  cleanup.sh cleanup-blank.sh prepare-build-host.sh build-offline-bundle.sh normalize-image-tar.py
)

# The minimal-mode guard lives in Main(), not here: BUNDLE_MINIMAL is not reliable this
# early - install.conf is sourced just above and can clear it - so a check placed here
# reads an empty variable and never fires. Main() is where the mode is consulted.

# The kubeadm path installs calico and only calico: it applies
# manifests/cni/<cni>/v<version>, and the offline package fetches the calico
# manifest. Deciding it here rather than in one of the files written below keeps
# bundle.env and install.conf from disagreeing about which CNI the bundle is for.
if [ "${KUBERNETES_DISTRO}" = "kubeadm" ]; then
  CNI="calico"
fi

# The image repository the kubeadm path tells kubeadm to use. install_k8s.sh
# picks it from ZONE and writes it into the kubeadm config as imageRepository, so
# the bundle has to carry the images under that same name or the install pulls
# from a registry an offline machine cannot reach. Keep the two in step.
if [ "${ZONE}" = "cn" ]; then
  KUBEADM_IMAGE_REPOSITORY="registry.cn-hangzhou.aliyuncs.com/google_containers"
else
  KUBEADM_IMAGE_REPOSITORY="k8s.gcr.io"
fi

ARCH=$(uname -m)
case "${ARCH}" in
  x86_64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) echo "unsupported architecture: ${ARCH}" >&2; exit 1 ;;
esac

IMAGE_TAG=${IMAGE_TAG:-${KUBECUBE_VERSION}-${BUILD_DATE}-${ARCH}}
K0S_IMAGE="quay.io/k0sproject/k0s:v${K0S_VERSION}-k0s.0"

function log() { echo -e "\033[32m[bundle]\033[0m $*"; }
function warn() { echo -e "\033[33m[bundle]\033[0m $*"; }
function die() {
  echo -e "\033[31m[bundle] $*\033[0m" >&2
  exit 1
}

# normalize_lines strips CR from the text files under a directory.
#
# The build host is often a Windows checkout with core.autocrlf=true, which
# leaves CRLF in the working tree, and a tarball taken from that tree carries
# them. bash on the target refuses such a file outright — "syntax error near
# unexpected token `$'{\r''" — and that is the very first thing the install
# runs, so the bundle has to carry LF.
function normalize_lines() {
  local dir=$1
  local n=0
  local f
  while IFS= read -r -d '' f; do
    if grep -q $'\r' "$f" 2> /dev/null; then
      sed -i 's/\r$//' "$f"
      n=$((n + 1))
    fi
  done < <(find "${dir}" -type f \( -name '*.sh' -o -name 'Dockerfile' -o -name '*.yaml' -o -name '*.yml' \
    -o -name '*.tpl' -o -name '*.conf' -o -name '*.list' -o -name '*.json' -o -name '*.md' \) -print0)
  if [ "${n}" -gt 0 ]; then
    log "normalized line endings in ${n} file(s) under ${dir}"
  fi
}

# prune_macos_metadata removes the sidecar files a workspace copied through
# macOS carries: "._<name>" AppleDouble files and .DS_Store. They are not
# content the chart or image needs, and in a chart they are worse than noise:
# Helm treats a ._foo.yaml under templates/ as a template, tries to parse the
# AppleDouble header as YAML and fails the whole install with a control
# character error. A workspace on Linux never has them, but a bundle built from
# a source tree that passed through macOS otherwise cannot render its chart.
function prune_macos_metadata() {
  local dir=$1
  local n=0
  local f
  while IFS= read -r -d '' f; do
    rm -f "${f}"
    n=$((n + 1))
  done < <(find "${dir}" -type f \( -name '._*' -o -name '.DS_Store' \) -print0)
  if [ "${n}" -gt 0 ]; then
    log "removed ${n} macOS metadata file(s) under ${dir}"
  fi
}

# --------------------------------------------------------------- preflight

function preflight() {
  # What the build needs depends on which build it is. A minimal build produces the
  # distribution's own artefacts and skips build_k0s, build_charts and save_images, so
  # go, helm and the component sources are never invoked. docker is not in that list:
  # minimal mode still pulls the distribution's images and saves them into
  # offline/offline_images.tar, which is what makes the bundle installable at all.
  # Leaving docker out let a build start on a host that could not finish it, and the
  # directory it left behind looked like a bundle.
  local tools="curl sha256sum python3"
  local dirs=""
  if [ "${BUNDLE_REPACK_ONLY}" = "true" ]; then
    tools="sha256sum python3"
    dirs=""
    log "repack build: installer scripts only; images, charts and binaries are reused"
  elif [ "${BUNDLE_MINIMAL}" = "true" ]; then
    tools="${tools} docker"
    log "minimal build: go, helm and the component sources are not required"
  else
    tools="${tools} docker go helm"
    dirs="KubeCube kubecube-audit kubecube-webconsole kubecube-chart hotplugs kubecube-netmgmt"
  fi

  local missing=()
  for cmd in ${tools}; do
    command -v "${cmd}" > /dev/null || missing+=("${cmd}")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    die "missing tools: ${missing[*]}"
  fi

  for dir in ${dirs}; do
    [ -d "${WORKSPACE}/${dir}" ] || die "${WORKSPACE}/${dir} is missing"
  done

  log "workspace   : ${WORKSPACE}"
  log "bundle      : ${OUT}"
  log "arch        : ${ARCH}"
  log "image tag   : ${IMAGE_TAG}"
  if [ "${BUNDLE_REPACK_ONLY}" = "true" ]; then
    log "mode        : repack installer scripts only"
  elif [ "${BUNDLE_MINIMAL}" = "true" ]; then
    log "mode        : minimal, distribution artefacts only"
  else
    log "k0s         : ${K0S_VERSION} (${K0S_IMAGE})"
    log "cilium      : ${CILIUM_VERSION}"
  fi
}

# fetch downloads a URL, treating a stalled connection as a failure.
#
# --speed-limit/--speed-time matter here: dl.k8s.io serves at roughly 40KB/s on
# some networks, and without a floor a connection that stops moving leaves the
# build hanging with no output instead of failing.
function fetch() {
  # Two things this network taught this function.
  #
  # A single connection to the Kubernetes release bucket runs at tens of KB/s,
  # while the same host over eight connections runs at several MB/s: the
  # bottleneck is the connection, not the server. aria2c is used when it is
  # installed, and curl remains the fallback.
  #
  # And a file that is already there is not fetched again, so a build that was
  # interrupted resumes instead of starting its downloads from zero. That matters
  # most for the three kubeadm binaries, which are the largest things fetched
  # here.
  local out="" url="" a
  while [ $# -gt 0 ]; do
    a="$1"
    shift
    case "${a}" in
      -o)
        out="$1"
        shift
        ;;
      -L | -s | -S | -f) ;;
      *) url="${a}" ;;
    esac
  done

  if [ -n "${out}" ] && [ -s "${out}" ]; then
    log "have $(basename "${out}"), not fetching it again"
    return 0
  fi

  if command -v aria2c > /dev/null 2>&1; then
    # aria2c's -o is relative to --dir and it drops a leading slash, so an
    # absolute destination has to be split into the two arguments it understands.
    # Passing -o /tmp/x/helm.tgz made aria2 write to $PWD/tmp/x/helm.tgz, and the
    # tar that follows failed on a file that was never where it was asked for.
    if [ -n "${out}" ]; then
      aria2c -x8 -s8 -k1M --file-allocation=none --summary-interval=0 \
        --allow-overwrite=true --retry-wait=5 -m 5 \
        --dir "$(dirname "${out}")" -o "$(basename "${out}")" "${url}"
    else
      aria2c -x8 -s8 -k1M --file-allocation=none --summary-interval=0 \
        --allow-overwrite=true --retry-wait=5 -m 5 "${url}"
    fi
    return $?
  fi

  curl -sSLf --retry 5 --retry-delay 5 --retry-all-errors --speed-limit 1024 --speed-time 60 \
    ${out:+-o "${out}"} "${url}"
}

# pull_with_fallback pulls an image trying each source in turn, and retags it to
# the name the manifests will ask for.
#
# The mirrors here are the ones that answered from this network; a source that
# is unreachable or does not carry the repository is skipped with a warning
# rather than failing the build, so one dead mirror does not stop everything.
function pull_with_fallback() {
  local target=$1
  shift
  # Docker on a containerd image store will happily pull a single-architecture
  # image for another platform. Several mirrors carry the ingress images as
  # amd64-only manifests under tags whose upstream registries publish arm64;
  # taking the first successful pull leaves an ARM64 bundle with images the
  # bundle's containerd cannot import. Pin the platform and verify what Docker
  # actually resolved before accepting a source.
  local want="linux/${ARCH}"
  # Only reuse an exact upstream reference that is also one of the sources this
  # call would pull. That covers the Kubernetes, Calico and pause images, whose
  # tags are the version. Anything under the project's own registry
  # (${IMAGE_REGISTRY}) is a business or platform image whose target tag can
  # describe different content between builds; it is rebuilt or pulled again.
  local candidate
  local exact=false
  for candidate in "$@"; do
    if [ "${candidate}" = "${target}" ]; then
      exact=true
      break
    fi
  done
  if [ "${exact}" = "true" ] \
    && [ "${target#"${IMAGE_REGISTRY}/"}" = "${target}" ] \
    && [ "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${target}" 2> /dev/null)" = "${want}" ]; then
    log "have image ${target} (linux/${ARCH}), not pulling it again"
    return 0
  fi
  local source actual
  for source in "$@"; do
    log "pulling ${source}"
    if docker pull --platform "${want}" "${source}" > /dev/null 2>&1; then
      actual=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${source}" 2> /dev/null || true)
      if [ "${actual}" != "${want}" ]; then
        warn "${source} resolved to ${actual:-an unknown platform}, expected ${want}; trying the next source"
        continue
      fi
      docker tag "${source}" "${target}"
      return 0
    fi
    warn "${source} did not work, trying the next source"
  done
  die "could not pull ${target} from any source: $*"
}

function login_registry() {
  printf '%s\n' "${REGISTRY_PASSWORD}" | docker login "${IMAGE_REGISTRY}" -u "${REGISTRY_USER}" --password-stdin
}

function push_image_if_enabled() {
  local image=$1
  if [ "${PUSH_IMAGES}" = "true" ]; then
    log "pushing ${image}"
    docker push "${image}"
  fi
}

function tag_for() {
  if [ "${USE_CHART_TAGS}" != "true" ]; then
    echo "${IMAGE_TAG}"
    return 0
  fi

  case "$1" in
    cloudshell) echo "${CLOUDSHELL_IMAGE_TAG:-v1.2.6}" ;;
    frontend) echo "${FRONTEND_IMAGE_TAG:-v1.3.0-multi}" ;;
    agentenv) echo "${AGENTENV_IMAGE_TAG:-v0.1.3}" ;;
    netmgmt) echo "${NETMGMT_IMAGE_TAG:-${IMAGE_TAG}}" ;;
    audit) echo "${AUDIT_IMAGE_TAG}" ;;
    webconsole) echo "${WEBCONSOLE_IMAGE_TAG}" ;;
    warden-init) echo "${WARDEN_INIT_IMAGE_TAG}" ;;
    warden-dependence) echo "${WARDEN_DEPENDENCE_IMAGE_TAG}" ;;
    cfssl) echo "${CFSSL_IMAGE_TAG}" ;;
    bitnami-kubectl) echo "${BITNAMI_KUBECTL_IMAGE_TAG}" ;;
    rancher-local-path-provisioner) echo "${LOCAL_PATH_PROVISIONER_TAG}" ;;
    ingress-nginx-controller) echo "${INGRESS_CONTROLLER_IMAGE_TAG}" ;;
    ingress-nginx-kube-webhook-certgen) echo "${INGRESS_CERTGEN_IMAGE_TAG}" ;;
    busybox) echo "${LOCAL_PATH_CONFIGMAP_TAG}" ;;
    metrics-server) echo "${METRICS_SERVER_VERSION}" ;;
    *) die "unknown chart image tag key: $1" ;;
  esac
}

# kubectl_tools_image_ref is the monitoring hook image the bundle and the
# installer agree on. It mirrors install_kubecube.sh: a full reference wins,
# otherwise registry/project/tag are combined; the amd64 default stays the
# published Docker Hub image while an arm64 bundle defaults to this bundle's
# registry/project and image tag.
function kubectl_tools_image_ref() {
  if [ -n "${KUBECUBE_KUBECTL_TOOLS_IMAGE:-}" ]; then
    printf '%s\n' "${KUBECUBE_KUBECTL_TOOLS_IMAGE}"
    return 0
  fi
  local registry="${KUBECUBE_KUBECTL_TOOLS_REGISTRY:-}"
  local project="${KUBECUBE_KUBECTL_TOOLS_PROJECT:-}"
  local tag="${KUBECUBE_KUBECTL_TOOLS_TAG:-}"
  if [ "${ARCH}" = "arm64" ]; then
    registry="${registry:-${IMAGE_REGISTRY}}"
    project="${project:-${IMAGE_PROJECT}}"
    tag="${tag:-${IMAGE_TAG}}"
  else
    registry="${registry:-docker.io}"
    project="${project:-kubecube}"
    tag="${tag:-1.21.0}"
  fi
  printf '%s/%s/kubectl-tools:%s\n' "${registry}" "${project}" "${tag}"
}

function stage_optional_image() {
  local target=$1
  shift
  if ! (pull_with_fallback "${target}" "$@"); then
    warn "could not stage optional image ${target}; continuing"
  fi
}

# ------------------------------------------------------------------- k0s

function build_k0s() {
  log "extracting the k0s binary from ${K0S_IMAGE}"
  docker pull --platform "linux/${ARCH}" "${K0S_IMAGE}" > /dev/null

  local tmp="k0s-extract-$$"
  docker rm -f "${tmp}" > /dev/null 2>&1 || true
  docker create --name "${tmp}" --platform "linux/${ARCH}" "${K0S_IMAGE}" > /dev/null
  docker cp "${tmp}:/usr/local/bin/k0s" "${OUT}/k0s/k0s-${ARCH}"
  docker rm "${tmp}" > /dev/null
  chmod 0755 "${OUT}/k0s/k0s-${ARCH}"

  local version
  version=$("${OUT}/k0s/k0s-${ARCH}" version)
  log "k0s binary: ${version}"
  case "${version}" in
    *"${K0S_VERSION}"*) ;;
    *) die "the extracted k0s binary is ${version}, expected ${K0S_VERSION}" ;;
  esac
}

# ------------------------------------------------------------------ charts

function build_charts() {
  log "vendoring kubecube-chart ${KUBECUBE_VERSION}"
  rm -rf "${OUT}/charts/kubecube-chart"
  cp -a "${WORKSPACE}/kubecube-chart" "${OUT}/charts/kubecube-chart"
  rm -rf "${OUT}/charts/kubecube-chart/.git"
  # The chart travels as it is written, and a Windows checkout hands it over
  # with CRLF. YAML survives that; a template that emits a value into a base64
  # field does not — the carriage return lands inside the base64 — so the chart
  # is normalised like everything else that runs on the target.
  prune_macos_metadata "${OUT}/charts/kubecube-chart"
  normalize_lines "${OUT}/charts/kubecube-chart"

  log "packaging the third-party charts (hotplugs)"
  # Everything that runs on the target is built from a normalised copy, so a
  # Windows working tree cannot leak CRLF into the bundle. The copy stays at a
  # fixed path because the warden-init image is built from the same tree.
  rm -rf "${OUT}/.hotplugs-build"
  cp -a "${WORKSPACE}/hotplugs" "${OUT}/.hotplugs-build"
  rm -rf "${OUT}/.hotplugs-build/.git"
  prune_macos_metadata "${OUT}/.hotplugs-build"
  normalize_lines "${OUT}/.hotplugs-build"

  if (cd "${OUT}/.hotplugs-build" && sh compress.sh > /dev/null 2>&1); then
    cp -a "${OUT}/.hotplugs-build/third-charts.tar.gz" "${OUT}/charts/"
  else
    warn "compress.sh failed; the warden-init image carries its own copy, so this is not fatal"
  fi

  # A kubeadm bundle installs Calico and never applies Cilium. Pulling the
  # Cilium chart here was enough to make the whole kubeadm build depend on a
  # Helm repository it does not use (and this network's Helm repository does
  # not answer reliably), so a kubeadm bundle stopped before its own artifacts
  # were ever built.
  if [ "${KUBERNETES_DISTRO}" = "kubeadm" ]; then
    log "kubeadm bundle: skipping the cilium chart"
  else
    log "pulling the cilium chart ${CILIUM_VERSION}"
    rm -rf "${OUT}/charts/cilium" /tmp/cilium-chart
    mkdir -p /tmp/cilium-chart
    # The project's Helm repository is the first choice; the OCI artifact on
    # quay.io is the fallback. quay answers 401 to an anonymous manifest HEAD even
    # for its public repositories, so OCI cannot be the path an offline build
    # depends on.
    if ! helm repo add cilium https://helm.cilium.io/ --force-update > /dev/null 2>&1 \
      || ! helm pull cilium/cilium --version "${CILIUM_VERSION}" -d /tmp/cilium-chart > /dev/null 2>&1; then
      warn "the helm repository did not answer; falling back to the OCI artifact"
      helm pull oci://quay.io/cilium-charts/cilium --version "${CILIUM_VERSION}" -d /tmp/cilium-chart
    fi
    tar -xzf /tmp/cilium-chart/cilium-"${CILIUM_VERSION}".tgz -C "${OUT}/charts"
    [ -f "${OUT}/charts/cilium/Chart.yaml" ] || die "the cilium chart did not unpack"
    log "cilium chart: $(helm show chart "${OUT}/charts/cilium" | awk '/^version:/ {print $2}')"

    cilium_values_write
  fi
}

# cilium_values_write records the values the install will use, inside the bundle.
#
# The bundle and the install have to agree on these, because they decide which
# images the chart asks for: an image the bundle did not stage is an install
# that never starts a pod. One file in the bundle is what keeps them in step,
# and the installer layers only the node address on top of it.
#
# image.useDigest=false is deliberate, and it is needed for every image the
# chart can pin that way. Cilium 1.16 pins its images by digest by default, and
# a docker archive does not carry the registry's manifest digest: containerd
# recomputes it on import, so a reference of the form "tag@sha256:..." matches
# nothing and the pod sits in ImagePullBackOff on a machine with no network.
# The agent and the operator were the obvious two; cilium-envoy has its own
# switch, and leaving it on is what broke the first successful install.
function cilium_values_write() {
  cat > "${OUT}/charts/cilium-values.yaml" << EOF
# Written by build-offline-bundle.sh for cilium ${CILIUM_VERSION}.
kubeProxyReplacement: ${CILIUM_KUBE_PROXY_REPLACEMENT}
ipam:
  mode: kubernetes
image:
  useDigest: false
operator:
  replicas: 1
  image:
    useDigest: false
envoy:
  image:
    useDigest: false
hubble:
  enabled: false
EOF
}

# cilium_images renders the chart with the values the installer will use and
# reports the images it references. Rendering beats a hardcoded list: the chart
# decides which images it needs, so a version bump that adds one — 1.16 added
# cilium-envoy — is picked up here instead of failing at install time.
function cilium_images() {
  # The chart writes its images both quoted and unquoted depending on the
  # template, so match either and strip the quotes afterwards.
  #
  # The digest is stripped as well. Cilium's chart renders its envoy image as
  # "tag@sha256:...", and docker pull on a reference that carries a digest
  # leaves the image untagged however clear the tag in it is. An untagged image
  # survives docker save but not containerd's importer, which skips it — and the
  # cilium-envoy DaemonSet then sits in ImagePullBackOff on a machine with no
  # network to fall back on. Pulling by tag keeps the tag, and the content digest
  # is the same either way, so the chart's digest reference still resolves.
  helm template cilium "${OUT}/charts/cilium" --namespace kube-system \
    --values "${OUT}/charts/cilium-values.yaml" \
    | grep -oE 'image: "?[^"[:space:]]+"?' \
    | sed -E 's/image: "?([^"]+)"?/\1/' \
    | sed -E 's/@sha256:.*$//' \
    | sort -u
}

function build_cilium_images() {
  local images
  images=$(cilium_images)
  [ -n "${images}" ] || die "could not work out which images cilium needs"

  local image
  for image in ${images}; do
    log "pulling cilium image ${image}"
    docker pull --platform "linux/${ARCH}" "${image}" > /dev/null
  done
}

# ------------------------------------------------------------- platform

# go_build compiles one of the Go components statically.
#
# CGO_ENABLED=0 is not an optimisation: the images are alpine, and a binary
# linked against glibc fails there with "required file not found" before it
# prints a single line.
function go_build() {
  local dir=$1
  shift
  log "building $(basename "${dir}")"
  (cd "${dir}" && GO111MODULE=on GOPROXY="${GOPROXY:-https://goproxy.cn,direct}" GOFLAGS=-mod=mod \
    CGO_ENABLED=0 go build "$@")
}

# thin_image writes a Dockerfile that is only a binary and an entry point.
#
# ENTRYPOINT, never CMD: the chart passes the component's flags as container
# args, and args only reach an entry point. With a CMD the flags are taken for
# the executable and the container dies with
#   exec: "-log-file=/etc/logs/cube.log": no such file or directory
function thin_image() {
  local name=$1
  local binary=$2
  local context=$3
  local tag=${4:-${IMAGE_TAG}}
  local extra=""
  if [ "${name}" = kubecube ]; then
    # Use the same three onboarding artifacts as the normal control plane
    # image. Without the bootstrap script the registration API returns 503.
    make -C "${context}" install-bundle INSTALLER_DIR="${INSTALLER_DIR}" CHART_DIR="${OUT}/charts/kubecube-chart"
    extra="COPY build/cube/install-bundle/ /opt/kubecube/install/"
  fi

  cat > "${context}/Dockerfile.bundle" << EOF
FROM alpine:3.18
COPY ${binary} /
${extra}
ENTRYPOINT ["/${binary}"]
EOF
  docker build -q -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/${name}:${tag}" -f "${context}/Dockerfile.bundle" "${context}" > /dev/null
}

function build_platform_images() {
  log "building the platform images (tag ${IMAGE_TAG})"

  # alpine is the base of every thin image; pull it once, by a name that works
  # from this network, or reuse it when a rerun finds it already local.
  pull_with_fallback "alpine:3.18" \
    "docker.1ms.run/library/alpine:3.18" \
    "docker.m.daocloud.io/library/alpine:3.18" \
    "hub.rat.dev/library/alpine:3.18" \
    "alpine:3.18"

  go_build "${WORKSPACE}/KubeCube" -o cube ./cmd/cube
  go_build "${WORKSPACE}/KubeCube" -o warden ./cmd/warden
  # The image is named "kubecube", not "cube", because that is what the chart
  # composes from hub.project + images.kubecube and what the upstream image is
  # called. The binary inside stays "cube".
  thin_image kubecube cube "${WORKSPACE}/KubeCube"
  thin_image warden warden "${WORKSPACE}/KubeCube"

  # The MCP server is built and staged unconditionally, even though the chart
  # installs it only when componentsEnable.mcp is on (it is off by default). A
  # bundle serves an operator who has no registry to pull from and who may turn
  # the component on after the install, so carrying the image is what makes
  # that switch usable; staging it on a build host's environment variable would
  # put the decision where the target cannot see it.
  go_build "${WORKSPACE}/KubeCube" -o mcp ./cmd/kubecube-mcp
  thin_image mcp mcp "${WORKSPACE}/KubeCube"

  # Like MCP, netmgmt is optional at runtime but its image must be carried so
  # the component switch can be turned on without a registry. Build the static
  # binary on the build host (the source layer needs no Go base image) and keep
  # the runtime scratch image the component's own Dockerfile uses.
  log "building the netmgmt image (${ARCH})"
  local netmgmt_ctx="${OUT}/.netmgmt-build"
  rm -rf "${netmgmt_ctx}"
  mkdir -p "${netmgmt_ctx}"
  (
    cd "${WORKSPACE}/kubecube-netmgmt/backend"
    GO111MODULE=on GOPROXY=off GOFLAGS=-mod=vendor GOTOOLCHAIN=local CGO_ENABLED=0 \
      go build -trimpath -buildvcs=false -ldflags "-s -w" -o "${netmgmt_ctx}/netmgmt" ./cmd/netmgmt
  )
  cat > "${netmgmt_ctx}/Dockerfile" << 'EOF'
FROM scratch
COPY netmgmt /netmgmt
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/netmgmt"]
EOF
  docker build -q -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/netmgmt:$(tag_for netmgmt)" \
    -f "${netmgmt_ctx}/Dockerfile" "${netmgmt_ctx}" > /dev/null
  rm -rf "${netmgmt_ctx}"

  go_build "${WORKSPACE}/kubecube-audit" -o audit .
  thin_image audit audit "${WORKSPACE}/kubecube-audit" "$(tag_for audit)"

  go_build "${WORKSPACE}/kubecube-webconsole" -o webconsole .
  thin_image webconsole webconsole "${WORKSPACE}/kubecube-webconsole" "$(tag_for webconsole)"

  build_warden_init_image
  build_cfssl_image
  build_kubectl_image
  build_cloudshell_image
  build_frontend_image
  build_agentenv_images

  log "retagging the local path provisioner"
  local local_path_image="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/rancher-local-path-provisioner:$(tag_for rancher-local-path-provisioner)"
  pull_with_fallback "${local_path_image}" \
    "docker.1ms.run/rancher/local-path-provisioner:${LOCAL_PATH_VERSION}" \
    "hub.rat.dev/rancher/local-path-provisioner:${LOCAL_PATH_VERSION}" \
    "docker.m.daocloud.io/rancher/local-path-provisioner:${LOCAL_PATH_VERSION}"

  local warden_dependence_image="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden-dependence:$(tag_for warden-dependence)"
  log "staging warden-dependence"
  local warden_dependence_sources=(
    "docker.1ms.run/kubecube/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}"
    "docker.io/kubecube/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}"
  )
  # Upstream publishes no linux/arm64 manifest for this image. The project
  # registry carries the ARM64 build under the chart's tag, so an ARM64
  # builder has to use it or the member loses its install-dependence job.
  if [ "${ARCH}" = "arm64" ]; then
    warden_dependence_sources+=("${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}")
  fi
  stage_optional_image "${warden_dependence_image}" "${warden_dependence_sources[@]}"

  local ingress_controller_image="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/ingress-nginx-controller:$(tag_for ingress-nginx-controller)"
  log "staging ingress-nginx-controller"
  stage_optional_image "${ingress_controller_image}" \
    "docker.1ms.run/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
    "docker.io/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
    "registry.k8s.io/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}"

  local ingress_certgen_image="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/ingress-nginx-kube-webhook-certgen:$(tag_for ingress-nginx-kube-webhook-certgen)"
  log "staging ingress-nginx-kube-webhook-certgen"
  stage_optional_image "${ingress_certgen_image}" \
    "docker.1ms.run/kubecube/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}" \
    "docker.io/kubecube/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}" \
    "registry.k8s.io/ingress-nginx/kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}"

  local busybox_image="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/busybox:$(tag_for busybox)"
  log "staging busybox"
  pull_with_fallback "${busybox_image}" "${busybox_image}" \
    "docker.1ms.run/kubecube/busybox:${LOCAL_PATH_CONFIGMAP_TAG}" \
    "docker.io/kubecube/busybox:${LOCAL_PATH_CONFIGMAP_TAG}"

  local smoke_image="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/busybox:1.36"
  stage_optional_image "${smoke_image}" "docker.1ms.run/library/busybox:1.36" "docker.io/library/busybox:1.36"

  # The chart's metrics-server sub chart, from upstream rather than the Rancher
  # repackaging it used to name. rancher-metrics-server:v0.4.1-m publishes only
  # amd64, so on an arm64 node the kubelet cannot resolve the manifest list, treats
  # the image as absent, tries to pull it, and the pod sits in ImagePullBackOff
  # while every metric in the console stays zero. The sub chart's arguments and
  # probes are upstream's flags, so this is a drop-in.
  #
  # The reference is the one the installer asks for (see metrics_server_image), so
  # the release pulls exactly what this bundle carries.
  local metrics_image
  metrics_image=$(metrics_server_image)
  log "staging metrics-server (${metrics_image})"
  if [ "${USE_CHART_TAGS}" = "true" ] || [ "${ZONE:-}" != "cn" ]; then
    pull_with_fallback "${metrics_image}" \
      "docker.1ms.run/kubecube/metrics-server:${METRICS_SERVER_VERSION}" \
      "docker.io/kubecube/metrics-server:${METRICS_SERVER_VERSION}" \
      "registry.cn-hangzhou.aliyuncs.com/google_containers/metrics-server:${METRICS_SERVER_VERSION}" \
      "registry.k8s.io/metrics-server/metrics-server:${METRICS_SERVER_VERSION}"
  else
    pull_with_fallback "${metrics_image}" "${metrics_image}"
  fi

  if [ "${PUSH_IMAGES}" = "true" ]; then
    local push_images=(
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/kubecube:${IMAGE_TAG}"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden:${IMAGE_TAG}"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/mcp:${IMAGE_TAG}"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/netmgmt:$(tag_for netmgmt)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/audit:$(tag_for audit)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/webconsole:$(tag_for webconsole)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden-init:$(tag_for warden-init)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/cfssl:$(tag_for cfssl)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/bitnami-kubectl:$(tag_for bitnami-kubectl)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/cloudshell:$(tag_for cloudshell)"
      "${local_path_image}"
      "${metrics_image}"
      "${warden_dependence_image}"
      "${ingress_controller_image}"
      "${ingress_certgen_image}"
      "${busybox_image}"
    )
    if [ "${FRONTEND_ENABLE}" = "true" ]; then
      push_images+=("${IMAGE_REGISTRY}/${IMAGE_PROJECT}/frontend:$(tag_for frontend)")
    fi
    if [ "${AGENTENV_ENABLE}" = "true" ]; then
      push_images+=(
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv:$(tag_for agentenv)"
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-envd:$(tag_for agentenv)"
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-browser:$(tag_for agentenv)"
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-ubuntu:$(tag_for agentenv)"
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-ide-vscode:$(tag_for agentenv)"
      )
      if [ "${AGENTENV_LEGACY_RUNTIMES}" = "true" ]; then
        push_images+=(
          "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-node-python:$(tag_for agentenv)"
          "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-java:$(tag_for agentenv)"
          "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-go:$(tag_for agentenv)"
        )
      fi
    fi

    login_registry
    local image
    for image in "${push_images[@]}"; do
      if docker image inspect "${image}" > /dev/null 2>&1; then
        push_image_if_enabled "${image}"
      else
        warn "image ${image} is not present locally; not pushing it"
      fi
    done
  fi
}

# metrics_server_image prints the reference both this bundle and the installer use:
# the public mirror on a cn build, the project's own name elsewhere. A full reference
# is what the chart's sub chart takes as written.
function metrics_server_image() {
  if [ "${USE_CHART_TAGS}" = "true" ]; then
    echo "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/metrics-server:$(tag_for metrics-server)"
  elif [ "${ZONE:-}" = "cn" ]; then
    echo "registry.cn-hangzhou.aliyuncs.com/google_containers/metrics-server:${METRICS_SERVER_VERSION}"
  else
    echo "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/metrics-server:${IMAGE_TAG}"
  fi
}

# build_warden_init_image packages the third-party charts.
#
# The context is the normalised hotplugs copy build_charts prepared. The image
# runs install_hotplug.sh through /bin/sh, and a CRLF script fails there with
# "not found" on its second line.
function build_warden_init_image() {
  log "building warden-init"
  local ctx="${OUT}/.hotplugs-build"
  if [ ! -f "${ctx}/Dockerfile" ]; then
    die "the hotplugs build copy is missing at ${ctx}; build_charts should have made it"
  fi
  docker build -q -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden-init:$(tag_for warden-init)" "${ctx}" > /dev/null
}

# build_cfssl_image is the pre-install job's certificate image. The job runs
# `bash` and `openssl`, so the image carries both.
function build_cfssl_image() {
  log "building cfssl"
  local ctx
  ctx=$(mktemp -d)
  GOBIN="${ctx}" GO111MODULE=on GOPROXY="${GOPROXY:-https://goproxy.cn,direct}" CGO_ENABLED=0 \
    go install "github.com/cloudflare/cfssl/cmd/cfssl@${CFSSL_VERSION}"
  GOBIN="${ctx}" GO111MODULE=on GOPROXY="${GOPROXY:-https://goproxy.cn,direct}" CGO_ENABLED=0 \
    go install "github.com/cloudflare/cfssl/cmd/cfssljson@${CFSSL_VERSION}"

  cat > "${ctx}/Dockerfile.bundle" << 'EOF'
FROM alpine:3.18
RUN apk add --no-cache bash openssl
COPY cfssl cfssljson /usr/local/bin/
EOF
  docker build -q -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/cfssl:$(tag_for cfssl)" -f "${ctx}/Dockerfile.bundle" "${ctx}" > /dev/null
  rm -rf "${ctx}"
}

# kubectl_reusable reports whether the binary at $1 is the kubectl this bundle
# pins: same version, linux/${ARCH}, and a sha256 that matches either the
# previous bundle.manifest entry (where it was verified) or the published
# .sha256 sidecar. A version string alone is not evidence of the bytes.
function kubectl_reusable() {
  local bin=$1
  local version
  local platform
  local want
  local got
  local rel

  version=$("${bin}" version --client=true --output=yaml 2> /dev/null \
    | awk '/^[[:space:]]*gitVersion:/ {print $2; exit}')
  platform=$("${bin}" version --client=true --output=yaml 2> /dev/null \
    | awk '/^[[:space:]]*platform:/ {print $2; exit}')
  [ "${version}" = "${KUBECTL_VERSION}" ] || return 1
  [ "${platform}" = "linux/${ARCH}" ] || return 1

  rel=${bin#"${OUT}/"}
  want=$(awk -v f="${rel}" '$2 == f {print $1}' "${OUT}/bundle.manifest" 2> /dev/null)
  if [ -z "${want}" ]; then
    want=$(curl -sSLf "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl.sha256" 2> /dev/null \
      | tr -d '[:space:]' | cut -c1-64)
  fi
  [ -n "${want}" ] || return 1
  got=$(sha256sum "${bin}" | cut -d' ' -f1)
  [ "${want}" = "${got}" ]
}

# build_kubectl_image is the image the chart's post-install job uses to apply the
# warden webhook configuration.
function build_kubectl_image() {
  log "building the kubectl image"
  local ctx
  ctx=$(mktemp -d)

  # Reuse the binary the bundle already carries. Fetching it twice cost twenty
  # minutes on a network where dl.k8s.io serves at about 40KB/s, and the second
  # copy would be byte for byte the first. A rerun finds the verified copy in
  # offline/ even though Main has just removed bin/, so it can reuse that too.
  if [ -x "${OUT}/bin/kubectl" ]; then
    cp -a "${OUT}/bin/kubectl" "${ctx}/kubectl"
  elif [ -x "${OUT}/offline/kubectl" ] && kubectl_reusable "${OUT}/offline/kubectl"; then
    cp -a "${OUT}/offline/kubectl" "${ctx}/kubectl"
  else
    fetch "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" -o "${ctx}/kubectl"
    chmod 0755 "${ctx}/kubectl"
  fi

  cat > "${ctx}/Dockerfile.bundle" << 'EOF'
FROM alpine:3.18
RUN apk add --no-cache bash
COPY kubectl /usr/local/bin/kubectl
EOF
  docker build -q -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/bitnami-kubectl:$(tag_for bitnami-kubectl)" -f "${ctx}/Dockerfile.bundle" "${ctx}" > /dev/null
  rm -rf "${ctx}"
}

# build_cloudshell_image builds the terminal image the CloudShell feature runs.
#
# Two stages, because the repository builds it that way: cloudshell/base/Dockerfile
# produces the base, and cloudshell/<arch>/Dockerfile takes it as BASE_IMG and
# adds the kubectl the chroot copies. Both are built here rather than pulled — the
# tag the arch Dockerfiles default to is local on purpose, and the base the
# project used to publish sits on a registry that no longer answers, built from an
# Ubuntu release whose archive is gone.
#
# The kubectl download inside the second stage is the slow part: dl.k8s.io serves
# at roughly 40KB/s on this network, and the image wants its own copy for the
# chroot rather than the one in ${OUT}/bin, which is a different architecture's
# file in a cross build.
function build_cloudshell_image() {
  log "building the cloudshell image (base + ${ARCH})"

  local base_tag="kubecube/cloudshell-base:24.04"
  local ctx="${WORKSPACE}/kubecube-webconsole/cloudshell"

  [ -f "${ctx}/base/Dockerfile" ] || die "no cloudshell base Dockerfile at ${ctx}/base/Dockerfile"
  [ -f "${ctx}/${ARCH}/Dockerfile" ] || die "no cloudshell Dockerfile for ${ARCH}"

  docker build -q -t "${base_tag}" -f "${ctx}/base/Dockerfile" "${ctx}" > /dev/null \
    || die "could not build the cloudshell base image"

  docker build -q -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/cloudshell:$(tag_for cloudshell)" \
    --build-arg "BASE_IMG=${base_tag}" \
    -f "${ctx}/${ARCH}/Dockerfile" "${ctx}" > /dev/null \
    || die "could not build the cloudshell image for ${ARCH}"
}

# build_frontend_image builds the web UI image: a node stage that produces static
# files, then nginx serving them. It is architecture-independent by construction —
# the output is a directory of files, and only nginx has to match the node — but
# the build itself is not, and two things about it are not obvious from the
# Dockerfile:
#
#   * the builder stage is pinned with --platform=$BUILDPLATFORM so that a buildx
#     release on an amd64 host does not emulate node. That pin needs the variable
#     to be declared as a Dockerfile-level ARG to resolve at all; without the
#     declaration it is empty and the build dies before its first layer with
#     `failed to parse platform : "" is an invalid OS component`. buildx fills it
#     in by itself, the plain builder does not, so it is passed here.
#
#   * the Dockerfile's builder stage is `node:24-alpine`. The builder has to
#     stage that exact base under its own name before `docker build`, because
#     the build host cannot reach docker.io to resolve the FROM line. The rest
#     of the front end's toolchain comes from the npm registry inside that stage.
#
# The source has to be in the workspace. Without it this skips, warns, and leaves
# the feature off, so a bundle built from a workspace that has no kubecube-front
# is still a bundle.
function build_frontend_image() {
  local ctx="${WORKSPACE}/kubecube-front"

  if [ ! -f "${ctx}/Dockerfile" ]; then
    warn "no ${ctx}/Dockerfile: skipping the frontend image, FRONTEND_ENABLE stays false"
    return 0
  fi

  log "building the frontend image (node ${NODE_VERSION}-alpine, nginx ${NGINX_VERSION}, ${ARCH})"

  # docker.io is not reachable from this network; the mirrors are, so both bases
  # are pulled from them and then tagged under the names the Dockerfile asks
  # for. Try more than one mirror: one of them answering is not the same as one
  # of them carrying a particular tag, and a failed base pull must not leave a
  # bundle that silently loses its console.
  pull_with_fallback "node:${NODE_VERSION}-alpine" \
    "docker.1ms.run/library/node:${NODE_VERSION}-alpine" \
    "docker.m.daocloud.io/library/node:${NODE_VERSION}-alpine" \
    "hub.rat.dev/library/node:${NODE_VERSION}-alpine" \
    "docker.io/library/node:${NODE_VERSION}-alpine" \
    "node:${NODE_VERSION}-alpine"
  pull_with_fallback "nginx:${NGINX_VERSION}" \
    "docker.1ms.run/library/nginx:${NGINX_VERSION}" \
    "docker.m.daocloud.io/library/nginx:${NGINX_VERSION}" \
    "hub.rat.dev/library/nginx:${NGINX_VERSION}" \
    "docker.io/library/nginx:${NGINX_VERSION}" \
    "nginx:${NGINX_VERSION}"

  if docker build -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/frontend:$(tag_for frontend)" \
    --build-arg "BUILDPLATFORM=linux/${ARCH}" \
    -f "${ctx}/Dockerfile" "${ctx}"; then
    FRONTEND_ENABLE="true"
  else
    warn "could not build the frontend image: FRONTEND_ENABLE stays false"
  fi
}

agentenv_upstream_images=(
  docker.io/library/postgres:16-alpine
  docker.io/alpine/git:2.45.2
  docker.io/alpine/socat:latest
  registry.k8s.io/coredns/coredns:v1.11.1
  docker.io/library/alpine:3.20
  gcr.io/kaniko-project/executor:v1.23.2-debug
)

function build_agentenv_images() {
  if [ "${AGENTENV_ENABLE}" != "true" ]; then
    return 0
  fi

  local ctx="${WORKSPACE}/kubecube-agentenv"
  if [ ! -f "${ctx}/Dockerfile" ]; then
    warn "no ${ctx}/Dockerfile: skipping agentenv images, AGENTENV_ENABLE reset to false"
    AGENTENV_ENABLE="false"
    return 0
  fi

  log "building the agentenv control plane image (${ARCH})"
  docker build -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv:$(tag_for agentenv)" \
    --build-arg "BUILDPLATFORM=linux/${ARCH}" \
    -f "${ctx}/Dockerfile" "${ctx}"

  local agentenv_targets=(envd browser runtime-ubuntu)
  if [ "${AGENTENV_LEGACY_RUNTIMES}" = "true" ]; then
    agentenv_targets+=(runtime-node-python runtime-java runtime-go)
  fi

  local target
  for target in "${agentenv_targets[@]}"; do
    local df="${ctx}/images/${target}/Dockerfile"
    if [ -f "${df}" ]; then
      log "building agentenv-${target} image (${ARCH})"
      docker build -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-${target}:$(tag_for agentenv)" \
        --build-arg "BUILDPLATFORM=linux/${ARCH}" \
        -f "${df}" "${ctx}"
    fi
  done

  local ide_df="${ctx}/images/ide-vscode/Dockerfile"
  if [ -f "${ide_df}" ]; then
    log "building agentenv-ide-vscode image (${ARCH})"
    docker build -t "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-ide-vscode:$(tag_for agentenv)" \
      --build-arg "BUILDPLATFORM=linux/${ARCH}" \
      --build-arg "BASE_IMAGE=${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-ubuntu:$(tag_for agentenv)" \
      -f "${ide_df}" "${ctx}"
  fi

  # Flatten upstream repositories to match the chart's global.images names.
  local source
  for source in "${agentenv_upstream_images[@]}"; do
    target="${IMAGE_REGISTRY}/${IMAGE_PROJECT}/${source##*/}"
    stage_optional_image "${target}" "${target}" "${source/docker.io/docker.1ms.run}" "${source}"
  done
  stage_optional_image "docker.io/library/redis:7.2-alpine" "docker.1ms.run/library/redis:7.2-alpine" "docker.io/library/redis:7.2-alpine"

  # Build custom middleware kit images from their checked-in Dockerfiles when available.
  local kit_builds=(
    "mysql|mysql-custom:8-1"
    "postgresql|postgres-custom:14"
    "redis|redis-custom:7.2"
    "minio|minio-custom:latest"
  )
  local kit_dir kit_tag
  for entry in "${kit_builds[@]}"; do
    IFS='|' read -r kit_dir kit_tag <<< "${entry}"
    if [ -f "${ctx}/kits/${kit_dir}/Dockerfile" ] && ! docker image inspect "${kit_tag}" > /dev/null 2>&1; then
      log "building local middleware kit image ${kit_tag}"
      if ! docker build -t "${kit_tag}" "${ctx}/kits/${kit_dir}"; then
        warn "could not build optional middleware kit image ${kit_tag}"
      fi
    fi
  done
}

# collect_agentenv_tools_archive copies an optional prebuilt offline tool
# archive into the bundle and writes its independent checksum manifest. The
# chart mounts the target-side PVC read-only at /import, and
# agentenv.toolSource.bootstrap.importFile names this archive relative to it.
function collect_agentenv_tools_archive() {
  if [ -z "${AGENTENV_TOOL_ARCHIVE}" ]; then
    log "no offline agentenv tool archive configured; skipping tools/SHA256SUMS"
    return 0
  fi
  if [ ! -f "${AGENTENV_TOOL_ARCHIVE}" ]; then
    die "AGENTENV_TOOL_ARCHIVE names a missing file: ${AGENTENV_TOOL_ARCHIVE}"
  fi

  local archive_name
  archive_name=$(basename "${AGENTENV_TOOL_ARCHIVE}")
  mkdir -p "${OUT}/tools"
  cp -a "${AGENTENV_TOOL_ARCHIVE}" "${OUT}/tools/${archive_name}"
  (
    cd "${OUT}/tools"
    sha256sum "${archive_name}" > SHA256SUMS
  )
  AGENTENV_TOOL_ARCHIVE_RELPATH="tools/${archive_name}"
  AGENTENV_TOOL_ARCHIVE_SHA256=$(sha256sum "${OUT}/tools/${archive_name}" | awk '{print $1}')
  if [ -z "${AGENTENV_TOOL_IMPORT_FILE}" ]; then
    AGENTENV_TOOL_IMPORT_FILE="${archive_name}"
  fi
  log "offline agentenv tool archive: ${AGENTENV_TOOL_ARCHIVE_RELPATH} (${AGENTENV_TOOL_ARCHIVE_SHA256})"
}

# --------------------------------------------------- k0s component images

# k0s_component_images lists the images k0s itself pulls for this configuration.
#
# The list lives in images/k0s/<version>/, beside the CNI-specific files, so it
# is reviewable and versioned with the installer rather than buried in this
# script. Two things are applied on top of the file:
#
#   * ${K0S_VERSION} is expanded, so the file does not pin a patch twice
#   * kube-proxy is dropped when Cilium replaces it: k0s is told not to run
#     kube-proxy at all, and shipping its image would only bloat the bundle
#
# Cilium has no list here on purpose: its images are whatever the chart renders,
# and cilium_images() reads them from the chart.
function k0s_component_images() {
  local dir="${INSTALLER_DIR}/images/k0s/v${K0S_VERSION}"
  [ -f "${dir}/images.list" ] || die "no image list at ${dir}/images.list"

  local files=("${dir}/images.list")
  case "${CNI}" in
    calico)
      [ -f "${dir}/images-cni-calico.list" ] && files+=("${dir}/images-cni-calico.list")
      ;;
    kuberouter)
      [ -f "${dir}/images-cni-kuberouter.list" ] && files+=("${dir}/images-cni-kuberouter.list")
      ;;
  esac

  local lines
  # s/\r$// is not cosmetic: an images.list from a Windows checkout ends every
  # line with CR, which ends up inside the image reference and makes docker pull
  # fail on a name nobody can see.
  lines=$(cat "${files[@]}" \
    | sed -e 's/#.*$//' -e 's/\r$//' -e '/^[[:space:]]*$/d' -e "s/\\\${K0S_VERSION}/${K0S_VERSION}/")

  if [ "${CILIUM_KUBE_PROXY_REPLACEMENT}" = "true" ]; then
    lines=$(echo "${lines}" | grep -v -E '^quay\.io/k0sproject/kube-proxy:' || true)
  fi

  printf '%s\n' "${lines}"
}

# pull_k0s_component tries the upstream name and, for registry.k8s.io images,
# the aliyun mirror that carries the same images on this network.
function pull_k0s_component() {
  local image=$1
  local mirror=""

  case "${image}" in
    registry.k8s.io/*)
      # registry.cn-hangzhou.aliyuncs.com/google_containers mirrors
      # registry.k8s.io under a flat name.
      local flat
      flat=$(echo "${image}" | sed -e 's#registry.k8s.io/##' -e 's#.*/##')
      mirror="registry.cn-hangzhou.aliyuncs.com/google_containers/${flat}"
      ;;
  esac

  if [ -n "${mirror}" ]; then
    pull_with_fallback "${image}" "${mirror}" "${image}"
  else
    pull_with_fallback "${image}" "${image}"
  fi
}

function build_k0s_component_images() {
  log "pulling the k0s component images (cni: ${CNI})"
  local image
  while read -r image; do
    [ -n "${image}" ] || continue
    log "pulling ${image}"
    pull_k0s_component "${image}"
  done < <(k0s_component_images)

  # The sandbox image, under the name the kubelet asks for. k0s composes the
  # reference itself, so overriding it in the config produces "pause:3.8:3.8";
  # importing it under its own name is the way that works.
  log "preparing registry.k8s.io/pause:3.8"
  pull_with_fallback "registry.k8s.io/pause:3.8" \
    "registry.cn-hangzhou.aliyuncs.com/google_containers/pause:3.8"
}

# ------------------------------------------------------------- save images

# save_archive exports images and rewrites the archive into the classic docker
# format.
#
# Docker 29 writes an archive that carries both a docker manifest.json and an
# OCI layout. The OCI index names every platform's manifest while the archive
# only carries the pulled platform's blobs, so containerd's importer follows the
# OCI side and fails with "content digest sha256:...: not found" on an archive
# whose docker side is complete. k0s imports these archives on the target, so
# the difference is a failed install.
function save_archive() {
  local out=$1
  shift
  local ref actual
  for ref in "$@"; do
    actual=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${ref}" 2> /dev/null || true)
    if [ "${actual}" != "linux/${ARCH}" ]; then
      die "refusing to export ${ref}: image is ${actual:-missing}, expected linux/${ARCH}"
    fi
  done
  local raw="${out}.raw"
  docker save -o "${raw}" "$@"
  python3 "${INSTALLER_DIR}/normalize-image-tar.py" "${raw}" "${out}"
  rm -f "${raw}"
  for ref in "$@"; do printf 'included %s (%s)\n' "$ref" "${out##*/}" >> "$OUT/bundle.images"; done
}

function save_images() {
  log "saving the images into ${OUT}/images"

  local platform_images=(
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/kubecube:${IMAGE_TAG}"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden:${IMAGE_TAG}"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden-init:$(tag_for warden-init)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/audit:$(tag_for audit)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/webconsole:$(tag_for webconsole)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/mcp:${IMAGE_TAG}"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/netmgmt:$(tag_for netmgmt)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/cfssl:$(tag_for cfssl)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/bitnami-kubectl:$(tag_for bitnami-kubectl)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/cloudshell:$(tag_for cloudshell)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/rancher-local-path-provisioner:$(tag_for rancher-local-path-provisioner)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/busybox:$(tag_for busybox)"
    "$(metrics_server_image)"
  )

  # Only when it was built: build_frontend_image leaves the flag false on a
  # workspace without the source, and saving an image that is not there fails the
  # archive.
  if [ "${FRONTEND_ENABLE}" = "true" ]; then
    platform_images+=("${IMAGE_REGISTRY}/${IMAGE_PROJECT}/frontend:$(tag_for frontend)")
  fi

  # The monitoring addon's Alertmanager secret hook. On arm64 this is the
  # project's arm64 kubectl-tools image (built by C); amd64 keeps the published
  # Docker Hub one. Only staged when present, like the other optional images.
  local kubectl_tools_image
  kubectl_tools_image=$(kubectl_tools_image_ref)
  if docker image inspect "${kubectl_tools_image}" > /dev/null 2>&1; then
    platform_images+=("${kubectl_tools_image}")
  else
    warn "monitoring hook image ${kubectl_tools_image} not present locally; skipping"
  fi

  local optional_platform_images=(
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/warden-dependence:$(tag_for warden-dependence)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/ingress-nginx-controller:$(tag_for ingress-nginx-controller)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/ingress-nginx-kube-webhook-certgen:$(tag_for ingress-nginx-kube-webhook-certgen)"
    "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/busybox:1.36"
  )
  local optional_image
  : > "${OUT}/bundle.images"
  for optional_image in "${optional_platform_images[@]}"; do
    if docker image inspect "${optional_image}" > /dev/null 2>&1; then
      platform_images+=("${optional_image}")
    else
      warn "optional platform image ${optional_image} not present locally; skipping"
      echo "skipped ${optional_image} (unavailable locally)" >> "${OUT}/bundle.images"
    fi
  done

  local k0s_images=()
  local cilium_image_list=()
  if [ "${KUBERNETES_DISTRO}" != "kubeadm" ]; then
    local image
    while read -r image; do
      [ -n "${image}" ] || continue
      k0s_images+=("${image}")
    done < <(k0s_component_images)
    k0s_images+=("registry.k8s.io/pause:3.8")

    while read -r image; do
      [ -n "${image}" ] || continue
      cilium_image_list+=("${image}")
    done < <(cilium_images)
  fi

  save_archive "${OUT}/images/platform.tar" "${platform_images[@]}"

  if [[ $FRONTEND_ENABLE != true ]]; then echo 'skipped frontend (source absent or disabled)' >> "${OUT}/bundle.images"; fi
  if [ "${AGENTENV_ENABLE}" = "true" ]; then
    local agentenv_images=(
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv:$(tag_for agentenv)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-envd:$(tag_for agentenv)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-browser:$(tag_for agentenv)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-ubuntu:$(tag_for agentenv)"
      "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-ide-vscode:$(tag_for agentenv)"
      "docker.io/library/redis:7.2-alpine"
      "mysql-custom:8-1"
      "postgres-custom:14"
      "redis-custom:7.2"
      "minio-custom:latest"
    )
    if [ "${AGENTENV_LEGACY_RUNTIMES}" = "true" ]; then
      agentenv_images+=(
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-node-python:$(tag_for agentenv)"
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-java:$(tag_for agentenv)"
        "${IMAGE_REGISTRY}/${IMAGE_PROJECT}/agentenv-runtime-go:$(tag_for agentenv)"
      )
    fi
    local source
    for source in "${agentenv_upstream_images[@]}"; do
      agentenv_images+=("${IMAGE_REGISTRY}/${IMAGE_PROJECT}/${source##*/}")
    done
    local existing_agentenv_images=()
    local img
    for img in "${agentenv_images[@]}"; do
      if docker image inspect "${img}" > /dev/null 2>&1; then
        existing_agentenv_images+=("${img}")
      else
        warn "agentenv image ${img} not present locally; load incrementally after install"
        echo "skipped $img (AgentEnv dependency unavailable locally)" >> "$OUT/bundle.images"
      fi
    done
    if [ "${#existing_agentenv_images[@]}" -gt 0 ]; then
      save_archive "${OUT}/images/agentenv.tar" "${existing_agentenv_images[@]}"
    fi
  else
    echo 'skipped agentenv (AGENTENV_ENABLE=false)' >> "$OUT/bundle.images"
  fi
  if [ "${KUBERNETES_DISTRO}" != "kubeadm" ]; then
    save_archive "${OUT}/images/k0s-components.tar" "${k0s_images[@]}"
    save_archive "${OUT}/images/cilium.tar" "${cilium_image_list[@]}"
  fi

  log "images saved:"
  ls -la "${OUT}/images"
}

# -------------------------------------------------------------- binaries

function build_binaries() {
  log "collecting helm ${HELM_VERSION} and kubectl ${KUBECTL_VERSION}"
  local tmp
  tmp=$(mktemp -d)

  fetch "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz" -o "${tmp}/helm.tgz"
  tar -xzf "${tmp}/helm.tgz" -C "${tmp}"
  install -m 0755 "${tmp}/linux-${ARCH}/helm" "${OUT}/bin/helm"

  if [ -x "${OUT}/offline/kubectl" ] && kubectl_reusable "${OUT}/offline/kubectl"; then
    install -m 0755 "${OUT}/offline/kubectl" "${OUT}/bin/kubectl"
    log "reusing the sha256-verified offline kubectl ${KUBECTL_VERSION}"
  else
    fetch "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" -o "${OUT}/bin/kubectl"
    chmod 0755 "${OUT}/bin/kubectl"
  fi

  rm -rf "${tmp}"
  "${OUT}/bin/helm" version --short
  "${OUT}/bin/kubectl" version --client=true --output=yaml 2> /dev/null | grep -m1 gitVersion || true
}

# ----------------------------------------------------------- bundle files

function write_bundle_files() {
  log "writing bundle.env, install.conf and bundle.manifest"

  cat > "${OUT}/bundle.env" << EOF
# Written by build-offline-bundle.sh. Sourced by the installer scripts.
KUBECUBE_IMAGE_TAG=${IMAGE_TAG}
KUBECUBE_IMAGE_REGISTRY=${IMAGE_REGISTRY}
KUBECUBE_IMAGE_PROJECT=${IMAGE_PROJECT}
KUBECUBE_WARDEN_INIT_TAG=$(tag_for warden-init)
KUBECUBE_AUDIT_TAG=$(tag_for audit)
KUBECUBE_WEBCONSOLE_TAG=$(tag_for webconsole)
KUBECUBE_WARDEN_DEPENDENCE_TAG=$(tag_for warden-dependence)
KUBECUBE_INGRESS_CONTROLLER_TAG=$(tag_for ingress-nginx-controller)
KUBECUBE_INGRESS_CERTGEN_TAG=$(tag_for ingress-nginx-kube-webhook-certgen)
KUBECUBE_LOCAL_PATH_PROVISIONER_TAG=$(tag_for rancher-local-path-provisioner)
KUBECUBE_LOCAL_PATH_CONFIGMAP_TAG=$(tag_for busybox)
KUBECUBE_CFSSL_TAG=$(tag_for cfssl)
KUBECUBE_BITNAMI_KUBECTL_TAG=$(tag_for bitnami-kubectl)
KUBECUBE_METRICS_SERVER_IMAGE=$(metrics_server_image)
KUBECUBE_CLOUDSHELL_TAG=$(tag_for cloudshell)
KUBECUBE_FRONTEND_TAG=$(tag_for frontend)
KUBECUBE_AGENTENV_TAG=$(tag_for agentenv)
KUBECUBE_AGENTENV_LEGACY_RUNTIMES=${AGENTENV_LEGACY_RUNTIMES}
KUBECUBE_AGENTENV_TOOL_ARCHIVE=${AGENTENV_TOOL_ARCHIVE_RELPATH}
KUBECUBE_AGENTENV_TOOL_ARCHIVE_SHA256=${AGENTENV_TOOL_ARCHIVE_SHA256}
KUBECUBE_AGENTENV_TOOL_IMPORT_CLAIM=${AGENTENV_TOOL_IMPORT_CLAIM}
KUBECUBE_AGENTENV_TOOL_IMPORT_FILE=${AGENTENV_TOOL_IMPORT_FILE}
KUBECUBE_AGENTENV_TOOL_SOURCE_MODE=${AGENTENV_TOOL_SOURCE_MODE}
KUBECUBE_NETMGMT_TAG=$(tag_for netmgmt)
KUBECUBE_VERSION=${KUBECUBE_VERSION}
K0S_VERSION=${K0S_VERSION}
CILIUM_VERSION=${CILIUM_VERSION}
CNI=${CNI}
ARCH=${ARCH}
BUILT_AT=$(date -Iseconds)
EOF

  # The bundle's install.conf is the repository's, plus the assignments that
  # describe this bundle. Appending works because bash lets the last assignment
  # win, so the file stays readable next to the original.
  cp -a "${INSTALLER_DIR}/install.conf" "${OUT}/manifests/install.conf"
  cat >> "${OUT}/manifests/install.conf" << EOF

#######################################################################
# written by build-offline-bundle.sh -- these win over the values above
#######################################################################
OFFLINE="true"
OFFLINE_BUNDLE_DIR="${OUT}"
KUBERNETES_DISTRO="${KUBERNETES_DISTRO}"
KUBERNETES_VERSION="${KUBERNETES_VERSION}"
CNI="${CNI}"
KUBECUBE_IMAGE_TAG="${IMAGE_TAG}"
KUBECUBE_IMAGE_REGISTRY="${IMAGE_REGISTRY}"
KUBECUBE_IMAGE_PROJECT="${IMAGE_PROJECT}"
AGENTENV_LEGACY_RUNTIMES="${AGENTENV_LEGACY_RUNTIMES}"
AGENTENV_LOCAL_TOOL_IMPORT="${AGENTENV_LOCAL_TOOL_IMPORT}"
AGENTENV_TOOL_ARCHIVE_PATH="${AGENTENV_TOOL_ARCHIVE_RELPATH}"
AGENTENV_TOOL_ARCHIVE_SHA256="${AGENTENV_TOOL_ARCHIVE_SHA256}"
AGENTENV_TOOL_IMPORT_CLAIM="${AGENTENV_TOOL_IMPORT_CLAIM}"
AGENTENV_TOOL_IMPORT_FILE="${AGENTENV_TOOL_IMPORT_FILE}"
AGENTENV_TOOL_SOURCE_MODE="${AGENTENV_TOOL_SOURCE_MODE}"

# The kubeadm path reads its distribution binary, its images and its container
# runtime from a directory of loose files rather than from the network; the two
# variables that switch it on were referenced in install_k8s.sh and defined
# nowhere, which is what made that branch dead code.
OFFLINE_INSTALL="true"
OFFLINE_PKG_PATH="${OUT}/offline"
EOF

  # A minimal bundle carries the distribution's own artefacts only: no platform
  # images and no chart. Two consequences have to be written down with it, or the
  # install walks into a wall:
  #   - the pivot cannot be installed from it (its images are not here), and
  #   - the kubeadm offline path takes its container runtime from the bundle's
  #     packages, where docker would need cri-dockerd, which no reachable source
  #     provides on this network.
  if [ "${BUNDLE_MINIMAL}" = "true" ]; then
    cat >> "${OUT}/manifests/install.conf" << EOF
INSTALL_KUBECUBE_PIVOT="false"
CONTAINER_RUNTIME="containerd"
EOF
  fi

  # The kubeadm path installs calico and only calico: it applies
  # manifests/cni/<cni>/v<version> and the offline package fetches the calico
  # manifest. Writing the repository default (cilium) into a kubeadm bundle sends
  # the install looking for a manifest the bundle does not carry.
  if [ "${KUBERNETES_DISTRO}" = "kubeadm" ]; then
    cat >> "${OUT}/manifests/install.conf" << EOF
CNI="calico"

# The offline kubeadm package carries containerd, runc and their dependencies,
# not a docker binary; and from Kubernetes 1.24 the docker path also needs
# cri-dockerd, which the package does not carry. Selecting containerd here is
# what makes a full kubeadm bundle install the same runtime its minimal bundle
# already did. Leaving the repository default (docker) asked the target for a
# tarball that was never in the bundle.
CONTAINER_RUNTIME="containerd"
EOF
  fi

  cat >> "${OUT}/manifests/install.conf" << EOF
# The terminal image is built by build_cloudshell_image and carried in
# platform.tar, so that feature can be on.
#
# The front end follows its own build: build_frontend_image sets FRONTEND_ENABLE
# when the source is in the workspace, and warns and leaves it false when it is
# not, so a bundle built without kubecube-front is still a valid bundle rather
# than a failed build.
CLOUDSHELL_ENABLE="true"
FRONTEND_ENABLE="${FRONTEND_ENABLE}"
AGENTENV_ENABLE="${AGENTENV_ENABLE}"
AGENTENV_CLOUD_IDE_ENABLE="${AGENTENV_CLOUD_IDE_ENABLE}"
AGENTENV_CLOUD_IDE_REQUIRE_PRESETS="${AGENTENV_CLOUD_IDE_REQUIRE_PRESETS}"
MCP_ENABLE="${MCP_ENABLE}"
# The exclusive local namespace pool for dedicated_ns and AI working
# environments travels with the bundle: the chart pre-provisions every listed
# namespace, and an offline target has no registry to fall back on. A bundle
# built with the component off still records the default, so an operator can
# turn agentenv on later and get a pool without rebuilding the bundle.
AGENTENV_LOCAL_NAMESPACE_POOL="${AGENTENV_LOCAL_NAMESPACE_POOL}"
# The control-plane Pod Proxy source travels with the bundle: an offline target
# still resolves it from its own nodes unless the operator pinned it here.
AGENTENV_POOL_PROXY_SOURCE_CIDRS="${AGENTENV_POOL_PROXY_SOURCE_CIDRS:-}"

# Ingress stays disabled by default for compatibility with existing bundles.
# The controller and certgen are staged when their upstream images are reachable,
# so an operator can enable the subchart once both images are present.
INGRESS_CONTROLLER_ENABLE="false"
EOF
  cp -a "${OUT}/manifests/install.conf" "${OUT}/install.conf"

  # The conf is sourced on the target, and one carriage return is enough to make it
  # read wrong: `[ ${NODE_MODE} = master ]` compares "master\r" and refuses the
  # install with "NODE_MODE illegal" over a line that plainly says master. The
  # scripts and the chart are normalised above; this file has to be too, because a
  # bundle built from a Windows checkout carries the CRLF the checkout has.
  sed -i 's/\r$//' "${OUT}/install.conf"

  # checksums over everything that is not the manifest itself
  (cd "${OUT}" && find . -type f ! -name bundle.manifest -printf '%P\n' \
    | sort \
    | xargs -I{} sha256sum {} > bundle.manifest)
  log "bundle.manifest: $(wc -l < "${OUT}/bundle.manifest") files"
}

# last_conf_value returns the last assignment of KEY in a config file, with
# surrounding double quotes removed. The installer configs append overrides, so
# the last assignment is the one the target sources.
function last_conf_value() {
  local file=$1
  local key=$2
  awk -v k="${key}" '
    index($0, k "=") == 1 {
      value = substr($0, length(k) + 2)
      if (value ~ /^".*"$/) value = substr(value, 2, length(value) - 2)
      last = value
    }
    END { if (last != "") print last }
  ' "${file}"
}

function check_repack_value() {
  local file=$1
  local key=$2
  local expected=$3
  local got
  got=$(last_conf_value "${file}" "${key}")
  if [ "${got}" != "${expected}" ]; then
    die "repack mismatch in ${file#"${OUT}/"}: ${key} is '${got:-unknown}', this build expects '${expected}'; refusing to change installer scripts over different artifacts or a customized bundle"
  fi
}

# repack_installer_only replaces the installer scripts that travel in the
# bundle without rebuilding any image, chart or binary. It is only for changes
# to the installer scripts: the existing bundle has to verify, its artifact
# settings have to match this build, and its config has to be the unmodified
# distribution one.
function repack_installer_only() {
  log "repacking installer scripts into ${OUT}; images, charts and binaries are reused"
  [ -f "${OUT}/bundle.manifest" ] \
    || die "repack mode needs an existing bundle.manifest under ${OUT}"
  if ! (cd "${OUT}" && sha256sum -c bundle.manifest --quiet); then
    die "the existing bundle does not verify against its bundle.manifest; refusing to repack over a changed or incomplete bundle"
  fi

  local expected_runtime="${CONTAINER_RUNTIME}"
  if [ "${KUBERNETES_DISTRO}" = "kubeadm" ] || [ "${BUNDLE_MINIMAL}" = "true" ]; then
    expected_runtime="containerd"
  fi
  local expected_pivot="${INSTALL_KUBECUBE_PIVOT}"
  if [ "${BUNDLE_MINIMAL}" = "true" ]; then
    expected_pivot="false"
  fi

  local env="${OUT}/bundle.env"
  check_repack_value "${env}" KUBECUBE_IMAGE_TAG "${IMAGE_TAG}"
  check_repack_value "${env}" KUBECUBE_IMAGE_REGISTRY "${IMAGE_REGISTRY}"
  check_repack_value "${env}" KUBECUBE_IMAGE_PROJECT "${IMAGE_PROJECT}"
  check_repack_value "${env}" KUBECUBE_WARDEN_INIT_TAG "$(tag_for warden-init)"
  check_repack_value "${env}" KUBECUBE_AUDIT_TAG "$(tag_for audit)"
  check_repack_value "${env}" KUBECUBE_WEBCONSOLE_TAG "$(tag_for webconsole)"
  check_repack_value "${env}" KUBECUBE_WARDEN_DEPENDENCE_TAG "$(tag_for warden-dependence)"
  check_repack_value "${env}" KUBECUBE_INGRESS_CONTROLLER_TAG "$(tag_for ingress-nginx-controller)"
  check_repack_value "${env}" KUBECUBE_INGRESS_CERTGEN_TAG "$(tag_for ingress-nginx-kube-webhook-certgen)"
  check_repack_value "${env}" KUBECUBE_LOCAL_PATH_PROVISIONER_TAG "$(tag_for rancher-local-path-provisioner)"
  check_repack_value "${env}" KUBECUBE_LOCAL_PATH_CONFIGMAP_TAG "$(tag_for busybox)"
  check_repack_value "${env}" KUBECUBE_CFSSL_TAG "$(tag_for cfssl)"
  check_repack_value "${env}" KUBECUBE_BITNAMI_KUBECTL_TAG "$(tag_for bitnami-kubectl)"
  check_repack_value "${env}" KUBECUBE_METRICS_SERVER_IMAGE "$(metrics_server_image)"
  check_repack_value "${env}" KUBECUBE_CLOUDSHELL_TAG "$(tag_for cloudshell)"
  check_repack_value "${env}" KUBECUBE_FRONTEND_TAG "$(tag_for frontend)"
  check_repack_value "${env}" KUBECUBE_AGENTENV_TAG "$(tag_for agentenv)"
  check_repack_value "${env}" KUBECUBE_VERSION "${KUBECUBE_VERSION}"
  check_repack_value "${env}" K0S_VERSION "${K0S_VERSION}"
  check_repack_value "${env}" CILIUM_VERSION "${CILIUM_VERSION}"
  check_repack_value "${env}" CNI "${CNI}"
  check_repack_value "${env}" ARCH "${ARCH}"

  local conf="${OUT}/manifests/install.conf"
  check_repack_value "${conf}" KUBERNETES_DISTRO "${KUBERNETES_DISTRO}"
  check_repack_value "${conf}" KUBERNETES_VERSION "${KUBERNETES_VERSION}"
  check_repack_value "${conf}" CNI "${CNI}"
  check_repack_value "${conf}" KUBECUBE_IMAGE_TAG "${IMAGE_TAG}"
  check_repack_value "${conf}" KUBECUBE_IMAGE_REGISTRY "${IMAGE_REGISTRY}"
  check_repack_value "${conf}" KUBECUBE_IMAGE_PROJECT "${IMAGE_PROJECT}"
  check_repack_value "${conf}" OFFLINE "true"
  check_repack_value "${conf}" OFFLINE_INSTALL "true"
  check_repack_value "${conf}" OFFLINE_BUNDLE_DIR "${OUT}"
  check_repack_value "${conf}" OFFLINE_PKG_PATH "${OUT}/offline"
  check_repack_value "${conf}" CONTAINER_RUNTIME "${expected_runtime}"
  check_repack_value "${conf}" CLOUDSHELL_ENABLE "${CLOUDSHELL_ENABLE}"
  check_repack_value "${conf}" FRONTEND_ENABLE "${FRONTEND_ENABLE}"
  check_repack_value "${conf}" AGENTENV_ENABLE "${AGENTENV_ENABLE}"
  local cloud_ide_conf cloud_ide_presets_conf
  cloud_ide_conf=$(last_conf_value "${conf}" AGENTENV_CLOUD_IDE_ENABLE)
  cloud_ide_conf=${cloud_ide_conf:-true}
  if [ "${cloud_ide_conf}" != "${AGENTENV_CLOUD_IDE_ENABLE}" ]; then
    die "repack mismatch in ${conf#"${OUT}/"}: AGENTENV_CLOUD_IDE_ENABLE is '${cloud_ide_conf}', this build expects '${AGENTENV_CLOUD_IDE_ENABLE}'; refusing to change installer scripts over different artifacts or a customized bundle"
  fi
  cloud_ide_presets_conf=$(last_conf_value "${conf}" AGENTENV_CLOUD_IDE_REQUIRE_PRESETS)
  cloud_ide_presets_conf=${cloud_ide_presets_conf:-false}
  if [ "${cloud_ide_presets_conf}" != "${AGENTENV_CLOUD_IDE_REQUIRE_PRESETS}" ]; then
    die "repack mismatch in ${conf#"${OUT}/"}: AGENTENV_CLOUD_IDE_REQUIRE_PRESETS is '${cloud_ide_presets_conf}', this build expects '${AGENTENV_CLOUD_IDE_REQUIRE_PRESETS}'; refusing to change installer scripts over different artifacts or a customized bundle"
  fi
  # Bundles built before MCP_ENABLE existed hardcoded false; treat the missing
  # key as false so repacking them is safe, while never allowing a true value
  # to be silently dropped.
  local mcp_conf
  mcp_conf=$(last_conf_value "${conf}" MCP_ENABLE)
  mcp_conf=${mcp_conf:-false}
  if [ "${mcp_conf}" != "${MCP_ENABLE}" ]; then
    die "repack mismatch in ${conf#"${OUT}/"}: MCP_ENABLE is '${mcp_conf}', this build expects '${MCP_ENABLE}'; refusing to change installer scripts over different artifacts or a customized bundle"
  fi
  check_repack_value "${conf}" AGENTENV_LOCAL_NAMESPACE_POOL "${AGENTENV_LOCAL_NAMESPACE_POOL}"
  check_repack_value "${conf}" AGENTENV_POOL_PROXY_SOURCE_CIDRS "${AGENTENV_POOL_PROXY_SOURCE_CIDRS:-}"
  check_repack_value "${conf}" INGRESS_CONTROLLER_ENABLE "false"
  check_repack_value "${conf}" INSTALL_KUBECUBE_PIVOT "${expected_pivot}"
  check_repack_value "${conf}" NODE_MODE "${NODE_MODE}"
  check_repack_value "${conf}" MASTER_IP "${MASTER_IP}"
  check_repack_value "${conf}" ACCESS_PASSWORD "${ACCESS_PASSWORD}"
  check_repack_value "${conf}" ACCESS_PRIVATE_KEY_PATH "${ACCESS_PRIVATE_KEY_PATH}"

  # A scripts-only repack reuses the verified images and tool archive.
  # Restore their settings before write_bundle_files regenerates both configs.
  AGENTENV_LEGACY_RUNTIMES=$(last_conf_value "${conf}" AGENTENV_LEGACY_RUNTIMES)
  AGENTENV_LEGACY_RUNTIMES=${AGENTENV_LEGACY_RUNTIMES:-false}
  AGENTENV_LOCAL_TOOL_IMPORT=$(last_conf_value "${conf}" AGENTENV_LOCAL_TOOL_IMPORT)
  AGENTENV_TOOL_ARCHIVE_RELPATH=$(last_conf_value "${conf}" AGENTENV_TOOL_ARCHIVE_PATH)
  AGENTENV_TOOL_ARCHIVE_SHA256=$(last_conf_value "${conf}" AGENTENV_TOOL_ARCHIVE_SHA256)
  AGENTENV_TOOL_IMPORT_CLAIM=$(last_conf_value "${conf}" AGENTENV_TOOL_IMPORT_CLAIM)
  AGENTENV_TOOL_IMPORT_FILE=$(last_conf_value "${conf}" AGENTENV_TOOL_IMPORT_FILE)
  AGENTENV_TOOL_SOURCE_MODE=$(last_conf_value "${conf}" AGENTENV_TOOL_SOURCE_MODE)

  if [ "${BUNDLE_MINIMAL}" != "true" ] && [ ! -s "${OUT}/images/platform.tar" ]; then
    die "repack mode is reusing a full bundle but images/platform.tar is missing; run a full build"
  fi
  if [ "${KUBERNETES_DISTRO}" = "kubeadm" ]; then
    local missing=""
    local f
    for f in offline/offline_images.tar offline/kubeadm offline/kubelet offline/kubectl \
      manifests/cni/calico/v${KUBERNETES_VERSION}/calico.yaml; do
      [ -s "${OUT}/${f}" ] || missing="${missing} ${f}"
    done
    if [ -n "${missing}" ]; then
      die "the existing kubeadm package is incomplete; missing or empty:${missing}; run a full build"
    fi
  fi

  local f
  for f in "${INSTALLER_BUNDLE_SCRIPT_FILES[@]}"; do
    [ -f "${INSTALLER_DIR}/${f}" ] || die "installer source ${INSTALLER_DIR}/${f} is missing"
  done
  for f in "${INSTALLER_BUNDLE_SCRIPT_FILES[@]}"; do
    rm -f "${OUT}/manifests/${f}"
    cp -a "${INSTALLER_DIR}/${f}" "${OUT}/manifests/${f}"
    case "${f}" in
      *.sh)
        bash -n "${OUT}/manifests/${f}" || die "syntax check failed for ${OUT}/manifests/${f}"
        ;;
    esac
  done
  cp -a "${INSTALLER_DIR}/entry.sh" "${OUT}/entry.sh"
  bash -n "${OUT}/entry.sh" || die "syntax check failed for ${OUT}/entry.sh"

  write_bundle_files
  if ! (cd "${OUT}" && sha256sum -c bundle.manifest --quiet); then
    die "the repacked bundle does not verify against its new bundle.manifest"
  fi
  log "bundle repacked: ${OUT}"
  log "size: $(du -sh "${OUT}" | awk '{print $1}')"
}

# ------------------------------------------------------------------- main

# ------------------------------------------------- kubeadm offline package

# build_kubeadm_offline writes the directory install_k8s.sh reads when
# OFFLINE_INSTALL is true.
#
# Every name below is that script's contract: it moves or untars each one by
# name. That path had never been reachable — OFFLINE_INSTALL and OFFLINE_PKG_PATH
# are referenced in install_k8s.sh and defined nowhere — so the names had never
# been exercised by anything.
#
# Only sources that answer on this network are used: dl.k8s.io for the binaries,
# the Ubuntu archive for the CNI plugins and the container runtime (GitHub, the
# distribution host and registry.k8s.io do not), and the calico project's docs
# host for the CNI manifest.
function build_kubeadm_offline() {
  local dir="${OUT}/offline"
  local release="v${KUBERNETES_VERSION}"
  local cni_version="v0.8.2"
  local tmp
  tmp=$(mktemp -d)

  # Deliberately not cleaned first: fetch skips files that are already there, so
  # an interrupted build picks up where it stopped instead of re-downloading the
  # three binaries, which are the largest things this function fetches.
  mkdir -p "${dir}"

  log "kubeadm offline package for kubernetes ${KUBERNETES_VERSION} (${ARCH})"

  # 1. the three binaries, each checked against the checksum the release bucket
  # publishes beside it.
  #
  # The check is not decoration: these are the largest downloads here, a fetch
  # that fails leaves a truncated file behind, and a truncated kubelet produces a
  # bundle that installs a cluster that will not come up — a failure that would
  # otherwise only appear at the far end of an acceptance run. The .sha256 files
  # hold the bare hash with no filename, so sha256sum -c cannot read them; the two
  # hashes are compared directly.
  local b want got
  for b in kubeadm kubelet kubectl; do
    fetch "https://dl.k8s.io/release/${release}/bin/linux/${ARCH}/${b}" -o "${dir}/${b}" \
      || die "could not fetch ${b}"
    # curl rather than fetch: this one has to arrive on stdout, and fetch without
    # an output file hands the download to aria2, which writes a file named after
    # the URL instead of printing it.
    want=$(curl -sSLf "https://dl.k8s.io/release/${release}/bin/linux/${ARCH}/${b}.sha256" \
      | tr -d '[:space:]' | cut -c1-64)
    got=$(sha256sum "${dir}/${b}" | cut -d' ' -f1)
    if [ -z "${want}" ] || [ "${want}" != "${got}" ]; then
      # Removed before failing: fetch skips a file that is already there, so
      # leaving a truncated one behind would make every later run reuse it and
      # fail the same way, with no way back except deleting it by hand.
      rm -f "${dir}/${b}" "${dir}/${b}.aria2"
      die "${b} does not match its published checksum (want ${want:-none}, got ${got})"
    fi
    log "${b} verified: ${got}"
    chmod 0755 "${dir}/${b}"
  done

  # 2. the kubelet units. Their usual source is raw.githubusercontent, which is
  # blocked here, so the repository carries them.
  cp -a "${INSTALLER_DIR}/kubeadm/kubelet.service" "${dir}/kubelet.service"
  cp -a "${INSTALLER_DIR}/kubeadm/10-kubeadm.conf" "${dir}/10-kubeadm.conf"

  # 3. the CNI plugins, out of the Ubuntu package that carries them: GitHub,
  # where they are normally published, is not reachable.
  (cd "${tmp}" && apt-get download containernetworking-plugins > /dev/null 2>&1) \
    || die "could not download containernetworking-plugins, the only reachable source of the CNI plugins"
  dpkg-deb -x "${tmp}"/containernetworking-plugins_*.deb "${tmp}/cni"

  # Ubuntu 24.04 ships these under /usr/lib/cni and older releases shipped them
  # under /opt/cni/bin, so take whichever this release has rather than assuming
  # one: assuming /opt/cni/bin is what failed this step on every attempt. The
  # tarball lays them out flat either way, because install_k8s.sh extracts it
  # into /opt/cni/bin on the target.
  local cni_bin=""
  local candidate
  for candidate in "${tmp}/cni/opt/cni/bin" "${tmp}/cni/usr/lib/cni"; do
    if [ -d "${candidate}" ]; then
      cni_bin="${candidate}"
      break
    fi
  done
  [ -n "${cni_bin}" ] || die "the CNI plugin package carried no CNI plugin directory"
  log "CNI plugins from ${cni_bin#"${tmp}/cni"}"
  tar -czf "${dir}/cni-plugins-linux-${ARCH}-${cni_version}.tgz" -C "${cni_bin}" .
  rm -rf "${tmp}/cni"

  # 3b. crictl, which kubeadm's preflight refuses to run without: "crictl not
  # found in system path" is a fatal error, not a warning. It is published on
  # GitHub releases, which is blocked here, so the mirrors that carry GitHub
  # content are tried. The version follows the Kubernetes minor version because
  # install_k8s.sh derives it the same way — crictl up to 1.25 speaks CRI
  # v1alpha2, containerd 2.x serves only v1, and the older client makes a working
  # runtime look broken.
  local crictl_version="v1.17.0"
  if [ "$(echo "${KUBERNETES_VERSION}" | cut -d. -f2)" -ge 22 ]; then
    crictl_version="v1.$(echo "${KUBERNETES_VERSION}" | cut -d. -f2).0"
  fi
  local crictl_tar="${dir}/crictl-${crictl_version}-linux-${ARCH}.tar.gz"
  if [ -s "${crictl_tar}" ]; then
    log "have crictl ${crictl_version}, not fetching it again"
  else
    local crictl_src
    for crictl_src in \
      "https://ghfast.top/https://github.com/kubernetes-sigs/cri-tools/releases/download/${crictl_version}" \
      "https://gh-proxy.com/https://github.com/kubernetes-sigs/cri-tools/releases/download/${crictl_version}"; do
      if curl -sSLf -m 300 -o "${crictl_tar}" "${crictl_src}/crictl-${crictl_version}-linux-${ARCH}.tar.gz"; then
        log "crictl ${crictl_version} from ${crictl_src%%/https*}"
        break
      fi
      warn "${crictl_src} did not work"
    done
  fi
  # A truncated download installs a crictl that kubeadm then fails to run, so
  # check the archive really carries the binary.
  tar -tzf "${crictl_tar}" 2> /dev/null | grep -qx crictl \
    || die "crictl-${crictl_version}-linux-${ARCH}.tar.gz does not contain crictl"

  # 4. the container runtime, as packages rather than the tarball the online path
  # downloads from the distribution host, plus the two tools kubeadm's preflight
  # insists on.
  #
  # Every package is named and fetched with "apt-get download" rather than
  # "install --download-only": the latter resolves dependencies against what the
  # build host already has, and a host with docker already has containerd and
  # runc, so it downloaded neither — the bundle shipped without runc and dpkg on
  # the target refused to configure containerd at all. conntrack is here because
  # kubeadm refuses to run without the binary, and libnetfilter-conntrack3 is its
  # library, which the same reasoning would otherwise leave behind. sshpass is
  # what a node joins a password-authenticated master with; a blank target has
  # neither it nor a way to fetch it once the offline install starts.
  (cd "${dir}" && apt-get download containerd runc conntrack libnetfilter-conntrack3 sshpass > /dev/null 2>&1) \
    || die "could not download the runtime, conntrack and sshpass packages"
  local pkg
  for pkg in containerd runc conntrack libnetfilter-conntrack3 sshpass; do
    ls "${dir}"/"${pkg}"_*.deb > /dev/null 2>&1 || die "no ${pkg} package landed in ${dir}"
  done

  # 5. the CNI manifest, and a check that the images it names are the ones this
  # bundle carries. install_k8s.sh applies manifests/cni/<cni>/v<version>, so it
  # has to live in the bundle's manifests tree.
  #
  # The calico version comes from images.list rather than from "latest". Two
  # things make "latest" wrong here: docs.tigera.io redirects to
  # raw.githubusercontent, which is blocked on this network, and its latest is a
  # different calico release from the images this bundle stages, so the
  # cross-check below would fail on the mismatch it exists to catch. The mirrors
  # are tried in turn; the first two are reachable where GitHub is not.
  local calico_version
  calico_version=$(grep -oE 'calico/node:v[0-9.]+' "${INSTALLER_DIR}/images/k8s/v${KUBERNETES_VERSION}/images.list" \
    | head -1 | sed 's#.*:##')
  [ -n "${calico_version}" ] || die "images/k8s/v${KUBERNETES_VERSION}/images.list names no calico/node image to take a version from"
  log "calico manifest for ${calico_version}"

  local calico_manifest="${dir}/calico.yaml"
  local calico_src
  for calico_src in \
    "https://gitee.com/mirrors/calico/raw/${calico_version}/manifests/calico.yaml" \
    "https://gh-proxy.com/https://raw.githubusercontent.com/projectcalico/calico/${calico_version}/manifests/calico.yaml" \
    "https://ghfast.top/https://raw.githubusercontent.com/projectcalico/calico/${calico_version}/manifests/calico.yaml"; do
    # curl rather than fetch: fetch hands the download to aria2, which reported
    # zero bytes on the redirecting URL and left an empty file behind.
    if curl -sSLf -m 120 -o "${calico_manifest}" "${calico_src}"; then
      log "calico manifest from ${calico_src%%/manifests*}"
      break
    fi
    warn "${calico_src} did not work"
  done
  [ -s "${calico_manifest}" ] || die "could not fetch the calico manifest for ${calico_version}"

  mkdir -p "${OUT}/manifests/cni/calico/${release}"
  cp -a "${calico_manifest}" "${OUT}/manifests/cni/calico/${release}/calico.yaml"

  # 6. the images: the control-plane set comes from kubeadm itself, the CNI images
  # from images.list, and the manifest above has to agree with the second.
  #
  # Asking kubeadm rather than reading a hand-written list is what keeps this
  # right: "kubeadm config images list" prints exactly what "kubeadm init" will
  # pull, tags included. A hand-written list is correct until a patch release
  # moves a tag — 1.28.15 wants etcd 3.5.15-0, not the 3.5.9-0 the file used to
  # name — and the failure then lands on an offline machine as an ImagePull error
  # from a registry it cannot reach.
  local images=()
  local image
  while read -r image; do
    [ -n "${image}" ] || continue
    images+=("${image}")
  done < <("${dir}/kubeadm" config images list --kubernetes-version "v${KUBERNETES_VERSION}" \
    --image-repository "${KUBEADM_IMAGE_REPOSITORY}" 2> /dev/null)
  [ ${#images[@]} -gt 0 ] || die "kubeadm config images list named no images"

  # the CNI images, which kubeadm knows nothing about
  while read -r image; do
    [ -n "${image}" ] || continue
    images+=("${image}")
  done < <(sed -e 's/#.*$//' -e '/^[[:space:]]*$/d' "${INSTALLER_DIR}/images/k8s/v${KUBERNETES_VERSION}/images.list" \
    | grep '^docker\.io/calico/')
  [ ${#images[@]} -gt 0 ] || die "images/k8s/v${KUBERNETES_VERSION}/images.list names no calico images"

  local from_manifest
  from_manifest=$(grep -oE 'image: *"?[^"[:space:]]+"?' "${dir}/calico.yaml" \
    | sed -E 's/image: *"?([^"]+)"?/\1/' | sort -u)
  local missing_count=0
  for image in ${from_manifest}; do
    case " ${images[*]} " in
      *" ${image} "*) ;;
      *) warn "the calico manifest names ${image}, which images.list does not"; missing_count=$((missing_count + 1)) ;;
    esac
  done
  if [ "${missing_count}" -gt 0 ]; then
    die "the calico manifest and images/k8s/v${KUBERNETES_VERSION}/images.list disagree"
  fi

  for image in "${images[@]}"; do
    # Mirrors that answer where docker.io and registry.k8s.io do not. The target
    # name is always the one images.list and the calico manifest agree on, so a
    # mirror is pulled from and then retagged.
    local sources=()
    case "${image}" in
      docker.io/*) sources+=("$(echo "${image}" | sed 's#^docker\.io/#docker.1ms.run/#')") ;;
      registry.k8s.io/*) sources+=("$(echo "${image}" | sed 's#^registry\.k8s\.io/#registry.cn-hangzhou.aliyuncs.com/google_containers/#')") ;;
    esac
    # calico publishes the same images on quay.io, which answered for the ones
    # the docker.io mirrors did not carry
    case "${image}" in
      docker.io/calico/*)
        sources+=("quay.io/$(echo "${image}" | sed 's#^docker\.io/##')")
        sources+=("hub.rat.dev/$(echo "${image}" | sed 's#^docker\.io/##')")
        ;;
    esac
    sources+=("${image}")
    pull_with_fallback "${image}" "${sources[@]}"
  done

  save_archive "${dir}/offline_images.tar" "${images[@]}"

  log "kubeadm offline package: $(du -sh "${dir}" | awk '{print $1}')"
}

function Main() {
  preflight

  if [ "${BUNDLE_REPACK_ONLY}" = "true" ]; then
    if [ "${PUSH_IMAGES}" = "true" ]; then
      die "BUNDLE_REPACK_ONLY reuses existing images and cannot push; set PUSH_IMAGES=false"
    fi
    repack_installer_only
    return 0
  fi

  # The cloudshell base image comes from the project's registry, so the build
  # needs to be logged in before docker pulls it. Logging in only at the push
  # step was too late: with push enabled the build failed earlier, while
  # pulling the base, on a registry it had not authenticated to yet.
  if [ "${PUSH_IMAGES}" = "true" ]; then
    login_registry
  fi

  # offline/ is deliberately kept. It holds the three Kubernetes binaries, the
  # largest downloads in a kubeadm bundle, and fetch skips a file that is already
  # there. Wiping the whole bundle made every retry re-download 200MB, which is
  # how one failing step turned into four attempts. Everything else is rebuilt
  # from scratch, so nothing stale can reach the manifest.
  # shellcheck disable=SC2115  # OUT is assigned above with a default and set -u is on, so it cannot be empty here.
  rm -rf "${OUT}/bin" "${OUT}/charts" "${OUT}/k0s" "${OUT}/images" "${OUT}/manifests" "${OUT}/tools"
  mkdir -p "${OUT}"/{manifests,charts,k0s,images,bin}

  # the installer scripts travel in the bundle: the target machine has no copy.
  # The build and ops tools travel too, so the bundle can rebuild itself and be
  # returned to a blank host without the repository.
  for f in "${INSTALLER_BUNDLE_SCRIPT_FILES[@]}"; do
    if [ -f "${INSTALLER_DIR}/${f}" ]; then
      cp -a "${INSTALLER_DIR}/${f}" "${OUT}/manifests/"
    else
      warn "${f} is missing from ${INSTALLER_DIR}"
    fi
  done

  # entry.sh also belongs at the bundle root: that path is the one command the
  # operator runs, and it is what finds bundle.env next to itself.
  if [ -f "${INSTALLER_DIR}/entry.sh" ]; then
    cp -a "${INSTALLER_DIR}/entry.sh" "${OUT}/entry.sh"
  else
    die "entry.sh is missing from ${INSTALLER_DIR}"
  fi

  # A minimal bundle skips build_k0s, so kubeadm is the only distro it can build. The
  # repository's install.conf defaults the distro to k0s, so the default way to run a
  # minimal build skipped build_k0s because the mode says so and build_kubeadm_offline
  # because the distro was not kubeadm - and still reported "bundle ready" over a
  # directory with no Kubernetes payload in it. Refuse the combination instead.
  if [ "${BUNDLE_MINIMAL}" = "true" ] && [ "${KUBERNETES_DISTRO}" != "kubeadm" ]; then
    die "BUNDLE_MINIMAL=true builds a kubeadm bundle only, but KUBERNETES_DISTRO is '${KUBERNETES_DISTRO}'. Set BUNDLE_DISTRO=kubeadm: minimal mode skips build_k0s, so any other distro leaves the bundle with no distribution payload at all."
  fi

  # BUNDLE_MINIMAL builds a bundle for a cluster only: the distribution's own
  # artefacts, no platform images and no charts. It exists so a kubeadm bundle
  # can be produced on a host that does not have the component sources: the
  # platform images are the same images under the same tag as the k0s bundle's,
  # so a member install takes them from there.
  if [ "${BUNDLE_MINIMAL}" != "true" ]; then
    # Only the k0s path owns the k0s binary, the Cilium chart/images and k0s'
    # component images. A full kubeadm bundle needs the platform chart and
    # images instead: building k0s-only artifacts there made a kubeadm build
    # fail on downloads its install never uses.
    if [ "${KUBERNETES_DISTRO}" != "kubeadm" ]; then
      build_k0s
    fi
    build_charts
    build_platform_images
    if [ "${KUBERNETES_DISTRO}" != "kubeadm" ]; then
      build_cilium_images
      build_k0s_component_images
    fi
    collect_agentenv_tools_archive
  fi
  build_binaries
  if [ "${KUBERNETES_DISTRO}" = "kubeadm" ]; then
    build_kubeadm_offline

    # A kubeadm bundle is only a bundle if it can install a cluster, and the pieces
    # that make it one used to go unchecked: a directory tree with the binaries and
    # no images was indistinguishable from a finished build. `offline/` is where the
    # minimal mode carries them, and nothing downstream can substitute for a missing
    # image on a machine with no registry.
    local missing=""
    for f in offline/offline_images.tar offline/kubeadm offline/kubelet offline/kubectl \
      manifests/cni/calico/v${KUBERNETES_VERSION}/calico.yaml; do
      [ -s "${OUT}/${f}" ] || missing="${missing} ${f}"
    done
    if [ -n "${missing}" ]; then
      die "the kubeadm package is incomplete; missing or empty:${missing}"
    fi
  fi
  # a minimal bundle carries the kubeadm images inside offline/ instead
  if [ "${BUNDLE_MINIMAL}" != "true" ]; then
    save_images
  fi
  # the normalised hotplugs copy is a build input, not part of the bundle
  rm -rf "${OUT}/.hotplugs-build"
  write_bundle_files

  log "bundle ready: ${OUT}"
  if [[ -r $OUT/bundle.images ]]; then cat "$OUT/bundle.images"; fi
  log "size: $(du -sh "${OUT}" | awk '{print $1}')"
  cat << EOF

Install it on a blank machine with:

  bash ${OUT}/entry.sh

EOF
}

Main
