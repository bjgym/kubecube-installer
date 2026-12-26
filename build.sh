#!/bin/sh
# Build, mirror, and push installer images under docker-hub.gitee.work/gitee-test.
# Usage: sh kubecube-installer/build.sh [all|<target>] | --list | list

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WORKSPACE_DIR=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)
HOTPLUGS_DIR="${WORKSPACE_DIR}/hotplugs"

REGISTRY="${REGISTRY:-docker-hub.gitee.work}"
NAMESPACE="${NAMESPACE:-gitee-test}"
REGISTRY_USER="${REGISTRY_USER:-gitee}"
REGISTRY_PASSWORD="${REGISTRY_PASSWORD:-gitee}"
PLATFORMS="${PLATFORMS:-linux/amd64}"
PUSH="${PUSH:-false}"
DRY_RUN="${DRY_RUN:-false}"
BUILDX_BUILDER="${BUILDX_BUILDER:-}"

USE_IMAGETOOLS="${USE_IMAGETOOLS:-false}"
MODE="${MODE:-mirror}"
BUNDLE_MODE="${BUNDLE_MODE:-false}"

DOCKER_HUB_MIRROR="${DOCKER_HUB_MIRROR:-}"
DOCKER_HUB_MIRROR="${DOCKER_HUB_MIRROR%/}"
KUBECUBE_DOCKER_MIRROR="${KUBECUBE_DOCKER_MIRROR:-}"
KUBECUBE_DOCKER_MIRROR="${KUBECUBE_DOCKER_MIRROR%/}"
K8S_REGISTRY_MIRROR="${K8S_REGISTRY_MIRROR:-}"
K8S_REGISTRY_MIRROR="${K8S_REGISTRY_MIRROR%/}"
KUBECTL_MIRROR="${KUBECTL_MIRROR:-https://dl.k8s.io/release}"
KUBECTL_MIRROR="${KUBECTL_MIRROR%/}"
ALPINE_MIRROR="${ALPINE_MIRROR:-}"
ALPINE_MIRROR="${ALPINE_MIRROR%/}"

AUDIT_IMAGE_TAG="${AUDIT_IMAGE_TAG:-v1.2.0}"
WEBCONSOLE_IMAGE_TAG="${WEBCONSOLE_IMAGE_TAG:-v1.3.0}"
WARDEN_INIT_IMAGE_TAG="${WARDEN_INIT_IMAGE_TAG:-v1.8.2}"
WARDEN_DEPENDENCE_IMAGE_TAG="${WARDEN_DEPENDENCE_IMAGE_TAG:-v1.2.0}"
CFSSL_IMAGE_TAG="${CFSSL_IMAGE_TAG:-v1.6.5}"
BITNAMI_KUBECTL_IMAGE_TAG="${BITNAMI_KUBECTL_IMAGE_TAG:-1.25.7}"
INGRESS_CONTROLLER_IMAGE_TAG="${INGRESS_CONTROLLER_IMAGE_TAG:-v1.2.0}"
INGRESS_CERTGEN_IMAGE_TAG="${INGRESS_CERTGEN_IMAGE_TAG:-v1.1.1}"
LOCAL_PATH_PROVISIONER_TAG="${LOCAL_PATH_PROVISIONER_TAG:-v0.0.19-m}"
LOCAL_PATH_CONFIGMAP_TAG="${LOCAL_PATH_CONFIGMAP_TAG:-latest-m}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-v0.7.2}"
CFSSL_VERSION="${CFSSL_VERSION:-v1.6.5}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.25.7}"

TMP_DIR=""

cleanup() {
  if [ -n "${TMP_DIR}" ]; then
    rm -rf "${TMP_DIR}"
  fi
}

trap cleanup EXIT

usage() {
  cat >&2 <<'EOF'
Usage: sh kubecube-installer/build.sh [all|<target>]
       sh kubecube-installer/build.sh list
Default: build or mirror locally for PLATFORMS=linux/amd64. Set PUSH=true to publish.
Use DRY_RUN=true to preview commands without login, builds or pushes.
For multi-architecture publication set PLATFORMS=linux/amd64,linux/arm64 PUSH=true.
Targets:
  audit webconsole warden-init warden-dependence cfssl bitnami-kubectl
  ingress-nginx-controller ingress-nginx-kube-webhook-certgen
  rancher-local-path-provisioner busybox (alias: busybox-configmap)
  metrics-server
EOF
}

list_targets() {
  printf '%s %s\n' audit "${REGISTRY}/${NAMESPACE}/audit:${AUDIT_IMAGE_TAG}"
  printf '%s %s\n' webconsole "${REGISTRY}/${NAMESPACE}/webconsole:${WEBCONSOLE_IMAGE_TAG}"
  printf '%s %s\n' warden-init "${REGISTRY}/${NAMESPACE}/warden-init:${WARDEN_INIT_IMAGE_TAG}"
  printf '%s %s\n' warden-dependence "${REGISTRY}/${NAMESPACE}/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}"
  printf '%s %s\n' cfssl "${REGISTRY}/${NAMESPACE}/cfssl:${CFSSL_IMAGE_TAG}"
  printf '%s %s\n' bitnami-kubectl "${REGISTRY}/${NAMESPACE}/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}"
  printf '%s %s\n' ingress-nginx-controller "${REGISTRY}/${NAMESPACE}/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}"
  printf '%s %s\n' ingress-nginx-kube-webhook-certgen "${REGISTRY}/${NAMESPACE}/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}"
  printf '%s %s\n' rancher-local-path-provisioner "${REGISTRY}/${NAMESPACE}/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}"
  printf '%s %s\n' busybox "${REGISTRY}/${NAMESPACE}/busybox:${LOCAL_PATH_CONFIGMAP_TAG}"
  printf '%s %s\n' metrics-server "${REGISTRY}/${NAMESPACE}/metrics-server:${METRICS_SERVER_VERSION}"
}

ensure_buildx_builder() {
  if docker buildx inspect 2>/dev/null | grep -q '^Driver:[[:space:]]*docker-container$'; then
    return 0
  fi
  if ! docker buildx inspect kubecube-multiarch >/dev/null 2>&1; then
    docker buildx create --name kubecube-multiarch --driver docker-container >/dev/null
  fi
  docker buildx use kubecube-multiarch
}

print_command() {
  printf 'DRY_RUN:'
  for _arg in "$@"; do
    printf ' %s' "${_arg}"
  done
  printf '\n'
}

print_login_command() {
  printf 'DRY_RUN: printf '\''%%s\\n'\'' "$REGISTRY_PASSWORD" | docker login %s -u %s --password-stdin\n' "${REGISTRY}" "${REGISTRY_USER}"
}

login_registry() {
  printf '%s\n' "${REGISTRY_PASSWORD}" | docker login "${REGISTRY}" -u "${REGISTRY_USER}" --password-stdin
}

prepare_tmp_dir() {
  if [ -z "${TMP_DIR}" ]; then
    TMP_DIR=$(mktemp -d)
  fi
}

buildx_build() {
  _build_context=$1
  _build_dockerfile=$2
  _build_target=$3
  shift 3

  if [ ! -f "${_build_dockerfile}" ]; then
    echo "error: Dockerfile not found: ${_build_dockerfile}" >&2
    return 1
  fi
  if [ ! -d "${_build_context}" ]; then
    echo "error: build context not found: ${_build_context}" >&2
    return 1
  fi

  _build_output=--push
  if [ "${PUSH}" = "false" ]; then
    _build_output=--load
  fi

  if [ -n "${BUILDX_BUILDER}" ]; then
    set -- buildx build --platform "${PLATFORMS}" --builder "${BUILDX_BUILDER}" \
      -f "${_build_dockerfile}" -t "${_build_target}" "$@" \
      "${_build_output}" "${_build_context}"
  else
    set -- buildx build --platform "${PLATFORMS}" \
      -f "${_build_dockerfile}" -t "${_build_target}" "$@" \
      "${_build_output}" "${_build_context}"
  fi

  if [ "${DRY_RUN}" = "true" ]; then
    printf 'DRY_RUN: target image: %s\n' "${_build_target}"
    print_command docker "$@"
    return 0
  fi

  docker "$@"
}

mirror_image() {
  _mirror_target=$1
  shift
  if [ "$#" -eq 0 ]; then
    echo "error: no source image supplied for ${_mirror_target}" >&2
    return 1
  fi

  if [ "${USE_IMAGETOOLS}" = "true" ] && [ "${PUSH}" = "true" ]; then
    _mirror_source=$1
    if [ "${DRY_RUN}" = "true" ]; then
      printf 'DRY_RUN: target image: %s\n' "${_mirror_target}"
      if [ -n "${BUILDX_BUILDER}" ]; then
        print_command docker buildx imagetools create --builder "${BUILDX_BUILDER}" \
          -t "${_mirror_target}" "${_mirror_source}"
      else
        print_command docker buildx imagetools create -t "${_mirror_target}" "${_mirror_source}"
      fi
      return 0
    fi
    if [ -n "${BUILDX_BUILDER}" ]; then
      if docker buildx imagetools create --builder "${BUILDX_BUILDER}" \
        -t "${_mirror_target}" "${_mirror_source}"; then
        return 0
      fi
    else
      if docker buildx imagetools create -t "${_mirror_target}" "${_mirror_source}"; then
        return 0
      fi
    fi
    echo "warning: imagetools mirror failed for ${_mirror_target}; using pull/tag/push" >&2
  fi

  for _mirror_source in "$@"; do
    if [ "${DRY_RUN}" = "true" ]; then
      printf 'DRY_RUN: target image: %s\n' "${_mirror_target}"
      if [ "${PUSH}" = "true" ]; then
        print_command docker pull "${_mirror_source}"
        print_command docker tag "${_mirror_source}" "${_mirror_target}"
        print_command docker push "${_mirror_target}"
      else
        print_command docker pull --platform "${PLATFORMS}" "${_mirror_source}"
        print_command docker tag "${_mirror_source}" "${_mirror_target}"
      fi
      return 0
    fi
    if { [ "$PUSH" = true ] && docker pull "$_mirror_source"; } ||
      { [ "$PUSH" = false ] && docker pull --platform "$PLATFORMS" "$_mirror_source"; }; then
      docker tag "${_mirror_source}" "${_mirror_target}"
      if [ "${PUSH}" = "true" ]; then
        docker push "${_mirror_target}"
      fi
      return 0
    fi
    echo "warning: could not pull ${_mirror_source}; trying next source" >&2
  done

  echo "error: could not mirror ${_mirror_target} from any source" >&2
  return 1
}

build_audit() {
  if [ -n "${DOCKER_HUB_MIRROR}" ]; then
    buildx_build \
      "${WORKSPACE_DIR}/kubecube-audit" \
      "${WORKSPACE_DIR}/kubecube-audit/Dockerfile" \
      "${REGISTRY}/${NAMESPACE}/audit:${AUDIT_IMAGE_TAG}" \
      --build-arg "GO_IMAGE=${DOCKER_HUB_MIRROR}/library/golang:1.16" \
      --build-arg "RUNTIME_IMAGE=${DOCKER_HUB_MIRROR}/library/alpine:3.13.4"
  else
    buildx_build \
      "${WORKSPACE_DIR}/kubecube-audit" \
      "${WORKSPACE_DIR}/kubecube-audit/Dockerfile" \
      "${REGISTRY}/${NAMESPACE}/audit:${AUDIT_IMAGE_TAG}"
  fi
}

build_webconsole() {
  if [ -n "${DOCKER_HUB_MIRROR}" ]; then
    buildx_build \
      "${WORKSPACE_DIR}/kubecube-webconsole" \
      "${WORKSPACE_DIR}/kubecube-webconsole/Dockerfile" \
      "${REGISTRY}/${NAMESPACE}/webconsole:${WEBCONSOLE_IMAGE_TAG}" \
      --build-arg "GO_IMAGE=${DOCKER_HUB_MIRROR}/library/golang:1.15" \
      --build-arg "RUNTIME_IMAGE=${DOCKER_HUB_MIRROR}/library/debian:stretch-slim"
  else
    buildx_build \
      "${WORKSPACE_DIR}/kubecube-webconsole" \
      "${WORKSPACE_DIR}/kubecube-webconsole/Dockerfile" \
      "${REGISTRY}/${NAMESPACE}/webconsole:${WEBCONSOLE_IMAGE_TAG}"
  fi
}

build_warden_init() {
  if [ ! -f "${HOTPLUGS_DIR}/third-charts.tar.gz" ] && [ "${DRY_RUN}" = "false" ]; then
    (cd "${HOTPLUGS_DIR}" && sh compress.sh)
  fi
  if [ -n "${DOCKER_HUB_MIRROR}" ]; then
    buildx_build \
      "${HOTPLUGS_DIR}" \
      "${HOTPLUGS_DIR}/Dockerfile" \
      "${REGISTRY}/${NAMESPACE}/warden-init:${WARDEN_INIT_IMAGE_TAG}" \
      --build-arg "BASE_IMAGE=${DOCKER_HUB_MIRROR}/library/alpine:3.18"
  else
    buildx_build \
      "${HOTPLUGS_DIR}" \
      "${HOTPLUGS_DIR}/Dockerfile" \
      "${REGISTRY}/${NAMESPACE}/warden-init:${WARDEN_INIT_IMAGE_TAG}"
  fi
}

build_warden_dependence() {
  if [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}" \
      "docker.io/kubecube/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}" \
      "docker.io/kubecube/warden-dependence:${WARDEN_DEPENDENCE_IMAGE_TAG}"
  fi
}

build_cfssl_source() {
  prepare_tmp_dir
  _source_context="${TMP_DIR}/cfssl"
  mkdir -p "${_source_context}"
  cat > "${_source_context}/Dockerfile" <<'EOF'
ARG BUILDPLATFORM
ARG GO_IMAGE=golang:1.22-alpine
ARG RUNTIME_IMAGE=alpine:3.18
FROM --platform=${BUILDPLATFORM} ${GO_IMAGE} AS builder
ARG TARGETOS
ARG TARGETARCH
ARG CFSSL_VERSION
ARG ALPINE_MIRROR=""
RUN if [ -n "${ALPINE_MIRROR}" ]; then \
      sed -i "s|https\?://dl-cdn.alpinelinux.org/alpine|${ALPINE_MIRROR}|g" /etc/apk/repositories; \
    fi \
    && apk add --no-cache ca-certificates \
    && mkdir -p /out \
    && GOBIN=/out GO111MODULE=on CGO_ENABLED=0 \
       GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH:-amd64} \
       go install "github.com/cloudflare/cfssl/cmd/cfssl@${CFSSL_VERSION}" \
    && GOBIN=/out GO111MODULE=on CGO_ENABLED=0 \
       GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH:-amd64} \
       go install "github.com/cloudflare/cfssl/cmd/cfssljson@${CFSSL_VERSION}"

FROM ${RUNTIME_IMAGE}
ARG ALPINE_MIRROR=""
RUN if [ -n "${ALPINE_MIRROR}" ]; then \
      sed -i "s|https\?://dl-cdn.alpinelinux.org/alpine|${ALPINE_MIRROR}|g" /etc/apk/repositories; \
    fi \
    && apk add --no-cache bash openssl
COPY --from=builder /out/cfssl /out/cfssljson /usr/local/bin/
EOF
  buildx_build \
    "${_source_context}" \
    "${_source_context}/Dockerfile" \
    "${REGISTRY}/${NAMESPACE}/cfssl:${CFSSL_IMAGE_TAG}" \
    --build-arg "CFSSL_VERSION=${CFSSL_VERSION}" \
    --build-arg "GO_IMAGE=${DOCKER_HUB_MIRROR:-docker.io}/library/golang:1.22-alpine" \
    --build-arg "RUNTIME_IMAGE=${DOCKER_HUB_MIRROR:-docker.io}/library/alpine:3.18" \
    --build-arg "ALPINE_MIRROR=${ALPINE_MIRROR}"
}

build_cfssl() {
  if [ "${MODE}" = "source" ]; then
    build_cfssl_source
  elif [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/cfssl:${CFSSL_IMAGE_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/cfssl:${CFSSL_IMAGE_TAG}" \
      "docker.io/kubecube/cfssl:${CFSSL_IMAGE_TAG}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/cfssl:${CFSSL_IMAGE_TAG}" \
      "docker.io/kubecube/cfssl:${CFSSL_IMAGE_TAG}"
  fi
}

build_kubectl_source() {
  prepare_tmp_dir
  _source_context="${TMP_DIR}/kubectl"
  mkdir -p "${_source_context}"
  cat > "${_source_context}/Dockerfile" <<'EOF'
ARG RUNTIME_IMAGE=alpine:3.18
FROM ${RUNTIME_IMAGE}
ARG TARGETARCH
ARG KUBECTL_VERSION
ARG KUBECTL_MIRROR=https://dl.k8s.io/release
ARG ALPINE_MIRROR=""
RUN if [ -n "${ALPINE_MIRROR}" ]; then \
      sed -i "s|https\?://dl-cdn.alpinelinux.org/alpine|${ALPINE_MIRROR}|g" /etc/apk/repositories; \
    fi \
    && apk add --no-cache bash ca-certificates curl \
    && arch="${TARGETARCH:-amd64}" \
    && curl -fsSL -o /usr/local/bin/kubectl \
       "${KUBECTL_MIRROR}/${KUBECTL_VERSION}/bin/linux/${arch}/kubectl" \
    && chmod 0755 /usr/local/bin/kubectl
EOF
  buildx_build \
    "${_source_context}" \
    "${_source_context}/Dockerfile" \
    "${REGISTRY}/${NAMESPACE}/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}" \
    --build-arg "KUBECTL_VERSION=${KUBECTL_VERSION}" \
    --build-arg "KUBECTL_MIRROR=${KUBECTL_MIRROR}" \
    --build-arg "RUNTIME_IMAGE=${DOCKER_HUB_MIRROR:-docker.io}/library/alpine:3.18" \
    --build-arg "ALPINE_MIRROR=${ALPINE_MIRROR}"
}

build_bitnami_kubectl() {
  if [ "${MODE}" = "source" ]; then
    build_kubectl_source
  elif [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}" \
      "docker.io/kubecube/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}" \
      "docker.io/kubecube/bitnami-kubectl:${BITNAMI_KUBECTL_IMAGE_TAG}"
  fi
}

build_ingress_controller() {
  if [ -n "${KUBECUBE_DOCKER_MIRROR}" ] && [ -n "${K8S_REGISTRY_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "${K8S_REGISTRY_MIRROR}/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "docker.io/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "registry.k8s.io/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}"
  elif [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "docker.io/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "registry.k8s.io/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}"
  elif [ -n "${K8S_REGISTRY_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "${K8S_REGISTRY_MIRROR}/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "docker.io/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "registry.k8s.io/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "docker.io/kubecube/ingress-nginx-controller:${INGRESS_CONTROLLER_IMAGE_TAG}" \
      "registry.k8s.io/ingress-nginx/controller:${INGRESS_CONTROLLER_IMAGE_TAG}"
  fi
}

build_ingress_certgen() {
  if [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}" \
      "docker.io/kubecube/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}" \
      "docker.io/kubecube/ingress-nginx-kube-webhook-certgen:${INGRESS_CERTGEN_IMAGE_TAG}"
  fi
}

build_local_path_provisioner() {
  if [ -n "${KUBECUBE_DOCKER_MIRROR}" ] && [ -n "${DOCKER_HUB_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "${DOCKER_HUB_MIRROR}/rancher/local-path-provisioner:v0.0.19" \
      "docker.io/kubecube/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "docker.io/rancher/local-path-provisioner:v0.0.19"
  elif [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "docker.io/kubecube/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "docker.io/rancher/local-path-provisioner:v0.0.19"
  elif [ -n "${DOCKER_HUB_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "${DOCKER_HUB_MIRROR}/rancher/local-path-provisioner:v0.0.19" \
      "docker.io/kubecube/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "docker.io/rancher/local-path-provisioner:v0.0.19"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "docker.io/kubecube/rancher-local-path-provisioner:${LOCAL_PATH_PROVISIONER_TAG}" \
      "docker.io/rancher/local-path-provisioner:v0.0.19"
  fi
}

build_busybox() {
  if [ -n "${KUBECUBE_DOCKER_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/busybox:${LOCAL_PATH_CONFIGMAP_TAG}" \
      "${KUBECUBE_DOCKER_MIRROR}/kubecube/busybox:${LOCAL_PATH_CONFIGMAP_TAG}" \
      "docker.io/kubecube/busybox:${LOCAL_PATH_CONFIGMAP_TAG}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/busybox:${LOCAL_PATH_CONFIGMAP_TAG}" \
      "docker.io/kubecube/busybox:${LOCAL_PATH_CONFIGMAP_TAG}"
  fi
}

build_metrics_server() {
  if [ -n "${K8S_REGISTRY_MIRROR}" ]; then
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/metrics-server:${METRICS_SERVER_VERSION}" \
      "${K8S_REGISTRY_MIRROR}/metrics-server/metrics-server:${METRICS_SERVER_VERSION}" \
      "docker.io/kubecube/metrics-server:${METRICS_SERVER_VERSION}" \
      "registry.k8s.io/metrics-server/metrics-server:${METRICS_SERVER_VERSION}"
  else
    mirror_image \
      "${REGISTRY}/${NAMESPACE}/metrics-server:${METRICS_SERVER_VERSION}" \
      "docker.io/kubecube/metrics-server:${METRICS_SERVER_VERSION}" \
      "registry.k8s.io/metrics-server/metrics-server:${METRICS_SERVER_VERSION}"
  fi
}

build_all() {
  build_audit
  build_webconsole
  build_warden_init
  build_warden_dependence
  build_cfssl
  build_bitnami_kubectl
  build_ingress_controller
  build_ingress_certgen
  build_local_path_provisioner
  build_busybox
  build_metrics_server
}

run_bundle_mode() {
  if [ "${DRY_RUN}" = "true" ]; then
    printf 'DRY_RUN: IMAGE_REGISTRY=%s IMAGE_PROJECT=%s USE_CHART_TAGS=true PUSH_IMAGES=%s REGISTRY_USER=%s REGISTRY_PASSWORD="$REGISTRY_PASSWORD" bash %s\n' \
      "${REGISTRY}" "${NAMESPACE}" "${PUSH}" "${REGISTRY_USER}" "${SCRIPT_DIR}/build-offline-bundle.sh"
    return 0
  fi

  IMAGE_REGISTRY="${REGISTRY}" \
  IMAGE_PROJECT="${NAMESPACE}" \
  USE_CHART_TAGS=true \
  PUSH_IMAGES="${PUSH}" \
  REGISTRY_USER="${REGISTRY_USER}" \
  REGISTRY_PASSWORD="${REGISTRY_PASSWORD}" \
  bash "${SCRIPT_DIR}/build-offline-bundle.sh"
}

if [ "$#" -gt 1 ]; then
  usage
  exit 2
fi

target=${1:-all}
case "$DRY_RUN" in true|false) ;; *) echo 'DRY_RUN must be true or false' >&2; exit 2 ;; esac

case "${target}" in
  --help|-h) usage; exit 0 ;;
  list|--list)
    list_targets
    exit 0
    ;;
esac

case "${target}" in
  all|audit|webconsole|warden-init|warden-dependence|cfssl|bitnami-kubectl|\
  ingress-nginx-controller|ingress-nginx-kube-webhook-certgen|\
  rancher-local-path-provisioner|busybox|busybox-configmap|metrics-server)
    ;;
  *)
    echo "error: unknown target: ${target}" >&2
    usage
    exit 2
    ;;
esac

case "${PUSH}" in
  true|false)
    ;;
  *)
    echo "error: PUSH must be true or false (got '${PUSH}')" >&2
    exit 1
    ;;
esac

if [ "${PUSH}" = "false" ]; then
  case "${PLATFORMS}" in
    *,*)
      echo "error: multi-platform builds require PUSH=true (PLATFORMS=${PLATFORMS})" >&2
      exit 1
      ;;
  esac
fi

printf 'Registry=%s/%s target=%s platforms=%s publish=%s preview=%s\n' "$REGISTRY" "$NAMESPACE" "$target" "$PLATFORMS" "$PUSH" "$DRY_RUN"
if [ "${BUNDLE_MODE}" = "true" ]; then
  run_bundle_mode
  exit 0
fi

if [ "${DRY_RUN}" = "true" ]; then
  if [ "${PUSH}" = "true" ]; then
    print_login_command
  fi
else
  if [ "${PUSH}" = "true" ] && [ -z "${BUILDX_BUILDER}" ]; then
    ensure_buildx_builder
  fi
  if [ "${PUSH}" = "true" ]; then
    login_registry
  fi
fi

case "${target}" in
  all) build_all ;;
  audit) build_audit ;;
  webconsole) build_webconsole ;;
  warden-init) build_warden_init ;;
  warden-dependence) build_warden_dependence ;;
  cfssl) build_cfssl ;;
  bitnami-kubectl) build_bitnami_kubectl ;;
  ingress-nginx-controller) build_ingress_controller ;;
  ingress-nginx-kube-webhook-certgen) build_ingress_certgen ;;
  rancher-local-path-provisioner) build_local_path_provisioner ;;
  busybox|busybox-configmap) build_busybox ;;
  metrics-server) build_metrics_server ;;
esac
