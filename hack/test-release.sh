#!/usr/bin/env bash
# Only stage into a new temporary directory and render templates offline.
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)
chart=${KUBECUBE_LOCAL_CHART:-$src/../kubecube-chart}
chart=$(cd "$chart" && pwd)
export KUBECONFIG=/dev/null KUBECUBE_LOCAL_CHART=$chart
unset INSTALLER_VERSION KUBECUBE_VERSION KUBECUBE_IMAGE_TAG
work=$(mktemp -d)
[[ -n $work && -d $work && $work != / ]] || exit 1
trap 'rm -rf -- "$work"' EXIT
cd "$work"
for name in entry.sh release.sh; do sed 's/\r$//' "$src/$name" >"$name"; done
cp "$src/release-1.1.42.yaml" .
source ./release.sh
bash entry.sh --check-release >result
grep -q 'KUBECUBE_VERSION=1.1.42 KUBECUBE_IMAGE_TAG=v1.8.3' result
reject() {
  local rc=0
  ( "$@" ) >result 2>&1 || rc=$?
  [[ $rc == 2 ]] || { echo 'Expected a release mismatch' >&2; exit 1; }
}
KUBECUBE_IMAGE_TAG=v1.8.2 reject bash entry.sh --check-release
KUBECUBE_VERSION=1.1.43 reject bash entry.sh --check-release
echo '# existing configuration' >install.conf
export KUBECUBE_VERSION=1.1.42 KUBECUBE_IMAGE_TAG=v1.8.3
stage_release "$chart" "$src" "$PWD/install.conf" "$PWD/stage"
grep -q 'existing configuration' stage/manifests/install.conf
stage_release "$chart" "$src" "$PWD/stage/manifests/install.conf" "$PWD/stage"
[[ $(grep -c '^KUBECUBE_IMAGE_TAG=' stage/manifests/install.conf) == 1 ]]
test -d stage/manifests/cni
INSTALL_KUBERNETES=true KUBERNETES_DISTRO=kubeadm KUBERNETES_VERSION=1.23.5 check_kubeadm_inventory "$PWD/stage/manifests"
INSTALL_KUBERNETES=true KUBERNETES_DISTRO=kubeadm KUBERNETES_VERSION=0.0.0 reject check_kubeadm_inventory "$PWD/stage/manifests"
grep -q 'pre-pull inventory' result
test -s stage/manifests/install.sh
chart="$PWD/stage/kubecube-chart"
lock="$PWD/stage/manifests/release-1.1.42.yaml"
echo 'global: {nodeIP: 192.0.2.1, images: {kubecube: "kubecube:v1.8.3", warden: "warden:v1.8.3"}}' >overrides.yaml
source "$PWD/stage/manifests/install-plan.sh"
OFFLINE=true workspace_release_values "$PWD/stage"
[[ ${#release_values[@]} == 0 ]]
helm template kubecube "$chart" -n kubecube-system -f overrides.yaml "${release_values[@]}" >rendered
grep -q '/kubecube:v1.8.3' rendered
mv stage/manifests/.workspace-release saved-marker
OFFLINE=false workspace_release_values "$PWD/stage"
[[ ${#release_values[@]} == 0 ]]
mv saved-marker stage/manifests/.workspace-release
OFFLINE=false workspace_release_values "$PWD/stage"
[[ ${release_values[1]} == "$lock" ]]
helm template kubecube "$chart" -n kubecube-system -f overrides.yaml "${release_values[@]}" >rendered
grep -q '/cube:v1.8.3' rendered
grep -q '/warden:v1.8.2' rendered
! grep -q '/kubecube:v1.8.3' rendered
sed -i 's/warden:v1.8.2/warden:v1.8.9/' "$chart/values.yaml"
reject check_release "$chart" "$lock"
grep -q 'global.images.warden' result
sed -i 's/warden:v1.8.9/warden:v1.8.2/' "$chart/values.yaml"
sed -i '/cube:v1.8.3/d' "$chart/images.list"
reject check_release "$chart" "$lock"
grep -q 'images.list' result
sed -i 's/^version: 1.1.42/version: 1.2.0/' "$chart/Chart.yaml"
reject check_release "$chart" "$lock"
grep -q 'Chart.yaml' result
echo 'PASS release metadata, 28 image references, isolated staging and real Helm overrides'
