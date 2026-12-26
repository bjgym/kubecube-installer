#!/usr/bin/env bash
#
# Installer entry point.
#
# Two ways in:
#
#   * offline: this file sits inside a staged bundle (build-offline-bundle.sh
#     produces it). Everything the install needs is beside it, so nothing is
#     downloaded and no network is used.
#   * online: the released behaviour. The manifests and the chart are fetched
#     from the distribution host before anything else happens.
#
# The bundle is recognised by a bundle.env next to this script.

if [[ $UID -ne 0 && $# == 0 ]]; then
  echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[32mINFO\033[0m please use root to execute install shell"
  exit 1
fi

ENTRY_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_ENV="${ENTRY_DIR}/bundle.env"
MANIFEST_BASE="/etc/kubecube"

# env_check verifies the host prerequisites.
#
# Which prerequisites depends on the distribution, and the difference matters on
# a blank machine: kubeadm needs sshpass (to join nodes), conntrack (kube-proxy
# programs conntrack rules) and unzip. k0s needs none of them, and a fresh
# Ubuntu has neither sshpass nor conntrack installed, so demanding them would
# reject a host that can run the install perfectly well.
function env_check() {
    local distro=${1:-kubeadm}
    local need_full=true
    if [ "${distro}" = "k0s" ]; then
      need_full=false
    fi
    # An offline install needs none of the full set either: the bundle installs
    # the container runtime and conntrack from its packages, carries sshpass for
    # a password-authenticated node join, and nothing is downloaded, so unzip is
    # only for the online path. A fresh Ubuntu has none of the three, so
    # demanding them rejects a host that can run the install perfectly well.
    # Restricting this to NODE_MODE=master left a joining node unable to start
    # on exactly those missing tools the bundle was about to install.
    if [ "${OFFLINE}" = "true" ]; then
      need_full=false
    fi

    echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[32mINFO\033[0m environment checking (${distro})"

    env_ok=true
    libseccomp_has="✓"

    ldconfig -p | grep libseccomp > /dev/null
    if [ $? != 0 ]; then
      whereis libseccomp | grep .so > /dev/null
      if [ $? != 0 ]; then
        whereis -b libseccomp.so.2 | grep / > /dev/null
        if [ $? != 0 ]; then
          libseccomp_has="x"
          env_ok=false
        fi
      fi
    fi

    if [ "${need_full}" = "true" ]; then
      sshpass_has="✓"
      conntrack_has="✓"
      unzip_has="✓"

      which sshpass > /dev/null
      if [ $? != 0 ]; then
        sshpass_has="x"
        env_ok=false
      fi

      which conntrack > /dev/null
      if [ $? != 0 ]; then
        conntrack_has="x"
        env_ok=false
      fi

      which unzip > /dev/null
      if [ $? != 0 ]; then
        unzip_has="x"
        env_ok=false
      fi

      echo -e "\033[32m|---------------------------------------------------------------------|\033[0m"
      echo -e "\033[32m|     sshpass     |    conntrack    |      unzip    |  libseccomp     |\033[0m"
      echo -e "\033[32m|---------------------------------------------------------------------|\033[0m"
      echo -e "\033[32m|     ${sshpass_has}           |    ${conntrack_has}            |      ${unzip_has}        |         ${libseccomp_has}       |\033[0m"
      echo -e "\033[32m|---------------------------------------------------------------------|\033[0m"
    else
      echo -e "\033[32m|--------------------------------|\033[0m"
      echo -e "\033[32m|           libseccomp           |\033[0m"
      echo -e "\033[32m|--------------------------------|\033[0m"
      echo -e "\033[32m|              ${libseccomp_has}                 |\033[0m"
      echo -e "\033[32m|--------------------------------|\033[0m"
    fi

    if [ ${env_ok} = false ]; then
        echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[32mINFO\033[0m Install missing items above with your package manager (libseccomp2 on Debian, libseccomp on RPM systems), then repeat --check."
        exit 1
    fi
}

# bundle_stage copies the staged bundle into the layout the installer scripts
# expect (/etc/kubecube/manifests and /etc/kubecube/kubecube-chart) and installs
# the binaries the bundle carries.
function bundle_stage() {
  clog_info "staging the offline bundle from ${ENTRY_DIR}"

  mkdir -p "${MANIFEST_BASE}/down" "${MANIFEST_BASE}/bin"

  if [ ! -d "${ENTRY_DIR}/manifests" ]; then
    echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[31mERROR\033[0m the bundle has no manifests directory"
    exit 1
  fi

  rm -rf "${MANIFEST_BASE}/manifests"
  cp -a "${ENTRY_DIR}/manifests" "${MANIFEST_BASE}/manifests"

  # Use the outer configuration, which is copied into manifests below.
  if [[ ${INSTALL_KUBECUBE_PIVOT:-false} == true || ${INSTALL_KUBECUBE_MEMBER:-false} == true ]]; then
    if [ ! -d "${ENTRY_DIR}/charts/kubecube-chart" ]; then
      echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[31mERROR\033[0m this bundle installs the platform but has no charts/kubecube-chart"
      exit 1
    fi
    rm -rf "${MANIFEST_BASE}/kubecube-chart"
    cp -a "${ENTRY_DIR}/charts/kubecube-chart" "${MANIFEST_BASE}/kubecube-chart"
  else
    clog_info "this bundle installs a cluster only; there is no chart to stage"
  fi

  # helm and kubectl come from the bundle: the online path downloads helm and
  # the kubeadm path installs kubectl, and neither happens offline.
  local bin
  for bin in helm kubectl; do
    if [ -f "${ENTRY_DIR}/bin/${bin}" ]; then
      install -m 0755 "${ENTRY_DIR}/bin/${bin}" "/usr/local/bin/${bin}"
      clog_info "installed ${bin} from the bundle"
    elif [ "${bin}" = "helm" ]; then
      echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[31mERROR\033[0m the bundle has no helm binary"
      exit 1
    fi
  done

  # The bundle's own install.conf is the one that must win: it carries
  # OFFLINE="true" and the image tag the bundle was built with.
  cp -a "${ENTRY_DIR}/install.conf" "${MANIFEST_BASE}/manifests/install.conf"
}

function clog_info() {
  echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[32mINFO\033[0m $1"
}

function clog_error() {
  echo -e "$(date +'%Y-%m-%d %H:%M:%S') \033[31mERROR\033[0m $1"
}

# A version marker is written only after the expected files were extracted.
# Keep the previous copy and user settings until a replacement is complete.
fetch_component() {
  local component=$1 version=$2 url=$3 required=$4
  local destination="$MANIFEST_BASE/$component" temp
  if [[ -s "$destination/$required" && -f "$destination/.installer-version" && $(<"$destination/.installer-version") == "$version" ]]; then
    clog_info "Reusing $component $version"
    return 0
  fi
  temp=$(mktemp -d "$MANIFEST_BASE/.fetch.XXXXXX") || return 1
  clog_info "Fetching $component $version"
  if ! wget "$url" -O "$temp/archive" || ! tar -xzf "$temp/archive" -C "$temp" || [[ ! -s "$temp/$component/$required" ]]; then
    clog_error "Incomplete $component $version. Previous installation preserved. Retry after checking $url"
    return 1
  fi
  if [[ $component == manifests && -f $destination/install.conf ]]; then
    cp -p "$destination/install.conf" "$temp/manifests/install.conf" || return 1
  fi
  printf '%s\n' "$version" >"$temp/$component/.installer-version" || return 1
  if [[ -d $destination ]]; then mv "$destination" "$temp/previous" || return 1; fi
  if ! mv "$temp/$component" "$destination"; then
    [[ ! -d "$temp/previous" ]] || mv "$temp/previous" "$destination"
    return 1
  fi
  rm -f "$temp/archive"
  if [[ -d "$temp/previous" ]]; then
    clog_info "Previous $component retained at $temp/previous"
  else
    rmdir "$temp"
  fi
}

preflight() (
  local selected_chart=${KUBECUBE_LOCAL_CHART:-}
  local compact_dir=$1 config=$2
  [[ -r $config && -r $compact_dir/install-plan.sh && -r $compact_dir/utils.sh ]] || {
    echo 'Use a complete installer checkout or staged bundle with install.conf, install-plan.sh and utils.sh.' >&2
    exit 2
  }
  source "$compact_dir/utils.sh" || exit 2
  source "$config" || exit 2
  source "$compact_dir/install-plan.sh" || exit 2
  [[ ${KUBECUBE_LOCAL_CHART:-} == "$selected_chart" ]] || { echo "Export KUBECUBE_LOCAL_CHART in the shell before invoking entry.sh." >&2; exit 2; }
  echo "Configuration: $config"
  echo "Will update: $MANIFEST_BASE/manifests, $MANIFEST_BASE/kubecube-chart and installer binaries in /usr/local/bin"
  if [[ -f $BUNDLE_ENV ]]; then
    OFFLINE=true
    bundle_plan "$ENTRY_DIR" || exit $?
  fi
  if [[ ! -f $BUNDLE_ENV ]]; then
    if [[ -n ${KUBECUBE_LOCAL_CHART:-} ]]; then
      source "$compact_dir/release.sh" || exit 2
      check_release "$KUBECUBE_LOCAL_CHART" "$compact_dir/release-1.1.42.yaml" || exit 2
      check_kubeadm_inventory "$compact_dir" || exit 2
      [[ -n ${KUBECUBE_IMAGE_TAG:-} && -n ${KUBECUBE_VERSION:-} ]] || {
        echo 'Export KUBECUBE_VERSION=1.1.42 KUBECUBE_IMAGE_TAG=v1.8.3 for the local release.' >&2
        exit 2
      }
      echo "Installer=checkout Chart=$KUBECUBE_LOCAL_CHART"
    else
      [[ -n ${KUBECUBE_VERSION:-} ]] || { echo 'Set KUBECUBE_VERSION for the chart. Run bash entry.sh --check-release for the workspace mapping.' >&2; exit 2; }
      [[ $KUBECUBE_VERSION =~ ^[A-Za-z0-9._-]+$ && ${INSTALLER_VERSION:-v1.3} =~ ^[A-Za-z0-9._-]+$ ]] || { echo 'Check the installer and chart release names.' >&2; exit 2; }
      echo "Installer=${INSTALLER_VERSION:-v1.3} Chart=$KUBECUBE_VERSION"
    fi
  fi
  install_plan || exit $?
  env_check "${KUBERNETES_DISTRO:-kubeadm}"
)

case "$#:${1:-}" in
  0:) ;;
  1:--check) ;;
  1:--check-release)
    source "$ENTRY_DIR/release.sh" || exit 2
    chart=${KUBECUBE_LOCAL_CHART:-$ENTRY_DIR/../kubecube-chart}
    check_release "$chart" "$ENTRY_DIR/release-1.1.42.yaml" || exit 2
    printf 'export KUBECUBE_LOCAL_CHART=%q KUBECUBE_VERSION=1.1.42 KUBECUBE_IMAGE_TAG=v1.8.3\n' "$chart"
    exit 0 ;;
  1:--help|1:-h) echo 'Usage: bash entry.sh [--check | --check-release]. --check reads trusted local configuration. --check-release verifies the workspace chart and prints its version settings. CUSTOMIZE=true stages files and pauses.'; exit 0 ;;
  *) echo 'Usage: bash entry.sh [--check | --check-release]' >&2; exit 2 ;;
esac

if [[ -f $BUNDLE_ENV ]]; then
  preflight "$ENTRY_DIR/manifests" "$ENTRY_DIR/install.conf" || exit $?
  [[ ${1:-} != --check ]] || exit 0
  source "$ENTRY_DIR/install.conf" || exit 1
  set -e
  bundle_stage
  set +e
else
  config="$MANIFEST_BASE/manifests/install.conf"
  [[ -r $config ]] || config="$ENTRY_DIR/install.conf"
  if [[ -e $MANIFEST_BASE/manifests/.workspace-release && -z ${KUBECUBE_LOCAL_CHART:-} && -z ${INSTALLER_VERSION:-} ]]; then
    echo 'This host uses a workspace release. Run bash entry.sh --check-release and export the printed values, or explicitly set INSTALLER_VERSION to switch to archive mode.' >&2
    exit 2
  fi
  preflight "$ENTRY_DIR" "$config" || exit $?
  [[ ${1:-} != --check ]] || exit 0
  if [[ -n ${KUBECUBE_LOCAL_CHART:-} ]]; then
    source "$ENTRY_DIR/release.sh" || exit 2
    stage_release "$KUBECUBE_LOCAL_CHART" "$ENTRY_DIR" "$config" "$MANIFEST_BASE" || exit $?
  else
    : "${KUBECUBE_VERSION:?Set KUBECUBE_VERSION to the published chart release}"
    installer_version=${INSTALLER_VERSION:-v1.3}
    mkdir -p "$MANIFEST_BASE/down" "$MANIFEST_BASE/bin" || exit 1
    fetch_component manifests "$installer_version" "https://kubecube.nos-eastchina1.126.net/kubecube-installer/release/$installer_version/manifests.tar.gz" install.sh || exit 1
    if [[ $config == "$ENTRY_DIR/install.conf" ]]; then
      cp -p "$config" "$MANIFEST_BASE/manifests/install.conf" || exit 1
    fi
    # Use the same validated installer logic for fresh and resumed installs.
    for name in install.sh install-plan.sh install_k8s.sh install_k0s.sh install_kubecube.sh install_member.sh utils.sh; do
      cp "$ENTRY_DIR/$name" "$MANIFEST_BASE/manifests/$name" || exit 1
    done
    fetch_component kubecube-chart "$KUBECUBE_VERSION" "https://kubecube.nos-eastchina1.126.net/kubecube-chart/$KUBECUBE_VERSION/kubecube-chart.tar.gz" Chart.yaml || exit 1
  fi
fi

cd "$MANIFEST_BASE/manifests" || exit 1
if [[ ${CUSTOMIZE:-false} == true ]]; then
  echo "Staged files. Review $PWD/install.conf, then run: cd $PWD && bash install.sh"
  exit 0
fi
exec /bin/bash "$PWD/install.sh"
