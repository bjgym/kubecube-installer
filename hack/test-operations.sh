#!/usr/bin/env bash
# No host configuration, network, Docker daemon or live cluster is required.
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
[[ -n $work && -d $work && $work != / ]] || exit 1
trap 'rm -rf -- "$work"' EXIT
cd "$work"
for f in "$src"/*.sh "$src"/hack/*.sh; do
  sed 's/\r$//' "$f" > "${f##*/}"
  bash -n "${f##*/}"
done
check() {
  local status=0 expected=$1
  shift
  ( "$@" ) >output 2>&1 || status=$?
  if [[ $status != "$expected" ]]; then
    cat output >&2
    echo "Expected $expected, got $status for $*" >&2
    exit 1
  fi
}
source install-plan.sh
source <(sed -n '/^ip_to_int()/,/^# check_chart_grants/p' utils.sh)
clog() { echo "$*"; }
ip() { printf '%s\n' '1: nic0 inet 192.0.2.1/24' '2: nic1 inet 192.0.3.1/24'; }
hostname() { echo '192.0.2.1 192.0.3.1'; }
INSTALL_KUBERNETES=true KUBERNETES_DISTRO=k0s CNI=cilium NODE_MODE=master
INSTALL_KUBECUBE_PIVOT=true KUBECUBE_IMAGE_TAG=''
check 2 install_plan
grep -q KUBECUBE_IMAGE_TAG output
KUBECUBE_IMAGE_TAG="<replace me>" check 2 install_plan
KUBECUBE_IMAGE_TAG=test
PRE_DOWNLOAD=true check 2 install_plan
grep -q 'requires INSTALL_KUBERNETES' output
PRE_DOWNLOAD=true INSTALL_KUBERNETES=false KUBERNETES_DISTRO=kubeadm check 2 install_plan
source <(sed -n '/^function k0s_check_config()/,/^}/p' install_k0s.sh)
PRE_DOWNLOAD=true check 2 k0s_check_config
grep -q 'does not support PRE_DOWNLOAD' output
check 0 install_plan
grep -q '192.0.2.1 (first host' output
KUBERNETES_BIND_ADDRESS=192.0.3.1
MASTER_IP=192.0.3.2 CONTROL_PLANE_ENDPOINT=vip.example:8443 check 0 install_plan
grep -q '192.0.3.1 (KUBERNETES' output
grep -q 'API=192.0.3.1:6443' output
# Render only the actual provider's YAML into this temporary directory.
(
  IPADDR=192.0.2.1 OFFLINE_BUNDLE_DIR=. CILIUM_KUBE_PROXY_REPLACEMENT=true
  source <(sed -n '/^IPADDR=/,/^CILIUM_CHART_DIR=/p; /^function k0s_config_render()/,/^}/p' install_k0s.sh)
  mkdir() { :; }
  K0S_BIN=true K0S_CONFIG=cluster.yaml
  k0s_config_render
  grep -q '^    address: 192.0.3.1$' cluster.yaml
  grep -q '^      - 192.0.3.1$' cluster.yaml
)
POD_CIDR=192.0.3.0/24 check 1 install_plan
grep -q '192.0.3.1' output
NODE_MODE=node-join-master check 2 install_plan
INSTALL_KUBECUBE_MEMBER=true
check 2 install_plan
INSTALL_KUBECUBE_PIVOT=false PIVOT_CUBE_HOST=192.0.2.2:30443
check 0 install_plan
grep -q Role=member output
KUBERNETES_DISTRO=kubeadm CNI=calico NODE_MODE=node-join-master CONTAINER_RUNTIME=containerd
MASTER_IP=192.0.3.2 SSH_PORT=22 SSH_USER=user ACCESS_PRIVATE_KEY_PATH=''
check 2 install_plan
ACCESS_PASSWORD=private-value PRE_DOWNLOAD=true CONTROL_PLANE_ENDPOINT=vip.example:8443 check 0 install_plan
grep -q 'installs the container runtime' output
grep -q 'No cluster initialization, join or platform deployment' output
grep -q 'API=192.0.3.2:6443' output
! grep -q private-value output
NODE_MODE=control-plane-master CONTROL_PLANE_ENDPOINT=vip.example:8443 check 0 install_plan
grep -q 'API=vip.example:8443' output
NODE_MODE=control-plane-master CONTROL_PLANE_ENDPOINT=vip.example check 0 install_plan
grep -q 'API=vip.example:6443' output
echo 'PASS role, network, CIDR conflict, join and download plans'

mkdir -p bundle/{manifests,bin,charts/kubecube-chart}
echo test >bundle/bin/helm
echo test >bundle/manifests/install.sh
echo : >bundle/manifests/utils.sh
cp install-plan.sh bundle/manifests/
cp entry.sh bundle/
echo : >bundle/bundle.env
echo INSTALL_KUBECUBE_MEMBER=false >bundle/manifests/install.conf
cat >bundle/install.conf <<'EOF'
KUBECUBE_IMAGE_TAG=test
INSTALL_KUBECUBE_MEMBER=true
PIVOT_CUBE_HOST=192.0.2.1:30443
KUBERNETES_BIND_ADDRESS=192.0.2.1
EOF
ldconfig() { echo libseccomp; }
export -f ldconfig
check 2 bash bundle/entry.sh --check
grep -q 'Chart.yaml' output
echo test >bundle/charts/kubecube-chart/Chart.yaml
check 0 bash bundle/entry.sh --check
grep -q Role=member output
[[ $(<bundle/manifests/install.conf) == INSTALL_KUBECUBE_MEMBER=false ]]
for name in warden warden-init cfssl bitnami-kubectl kubecube audit webconsole; do
  echo "included registry/$name:v1 (platform.tar)" >>bundle/bundle.images
done
check 2 bundle_plan bundle
grep -q 'required cloudshell' output
echo 'included registry/cloudshell:v1 (platform.tar)' >>bundle/bundle.images
check 0 bundle_plan bundle
INSTALL_KUBECUBE_MEMBER=false INSTALL_KUBECUBE_PIVOT=true INGRESS_CONTROLLER_ENABLE=true
echo 'included registry/ingress-nginx-controller:v1 (platform.tar)' >>bundle/bundle.images
check 2 bundle_plan bundle
grep -q certgen output
echo 'included registry/ingress-nginx-kube-webhook-certgen:v1 (platform.tar)' >>bundle/bundle.images
check 0 bundle_plan bundle
LOCAL_PATH_STORAGE_ENABLE=true check 2 bundle_plan bundle
grep -q 'LOCAL_PATH_STORAGE_ENABLE=false' output
METRIC_SERVER_ENABLE=true check 2 bundle_plan bundle
grep -q 'METRIC_SERVER_ENABLE=false' output
METRIC_SERVER_ENABLE=true KUBERNETES_DISTRO=k0s check 0 bundle_plan bundle
echo 'PASS outer settings, member-only chart, unchanged files and image requirements'

source <(sed -n '/^fetch_component()/,/^}/p' entry.sh)
clog_info() { echo "$*"; }
clog_error() { echo "$*"; }
MANIFEST_BASE=$work/stage
mkdir -p stage/manifests manifests kubecube-chart
echo keep >stage/manifests/install.conf
echo test >manifests/install.sh
echo test >kubecube-chart/Chart.yaml
tar czf manifests.tgz manifests
tar czf chart.tgz kubecube-chart
wget() { echo "$1" >>fetches; cp "$1" "$3"; }
for version in 1 1 2; do
  fetch_component manifests "$version" manifests.tgz install.sh
  fetch_component kubecube-chart 1 chart.tgz Chart.yaml
done
[[ $(<stage/manifests/install.conf) == keep && $(wc -l <fetches) -eq 3 ]]
rm stage/kubecube-chart/Chart.yaml
fetch_component kubecube-chart 1 chart.tgz Chart.yaml
[[ $(wc -l <fetches) -eq 4 ]]
echo 'PASS resume, version change and independent chart refresh'

# Extract just readiness and the Helm error branch. No installer body runs.
sed -n '/^function wait_platform_ready()/,/^}/p; /^if ! .*helm upgrade/,/^fi/p' install_kubecube.sh | sed 's|/usr/local/bin/helm|helm|g' >wait.sh
helm() {
  case "$1" in
    history) echo 'revision 8' ;;
    upgrade) return "$helm_status" ;;
  esac
}
kubectl() { printf '%s\n' "$row" "$row" "$row" "$row"; }
sleep() { SECONDS=$((SECONDS+601)); }
INSTALL_NAMESPACE=test
helm_status=1 check 1 source ./wait.sh
grep -q 'revision 8' output
helm_status=0 source ./wait.sh
row='1 1 0 0' check 1 wait_platform_ready
grep -q 'revision 8' output
row='1 1 1 1' check 0 wait_platform_ready
echo 'PASS Helm refusal, unavailable deployment and ready revision'

docker() { echo forbidden >>docker-called; return 1; }
export -f docker
DRY_RUN=true check 0 sh build.sh busybox
grep -q 'platforms=linux/amd64 publish=false' output
DRY_RUN=true PUSH=true PLATFORMS=linux/amd64,linux/arm64 check 0 sh build.sh busybox
grep -q 'linux/arm64 publish=true' output
[[ ! -e docker-called ]]
sed -n '/^function verify_bundle()/,/^}/p' cleanup-blank.sh >verify.sh
source verify.sh
log() { echo "$*"; }
warn() { echo "$*"; }
OUT=$work/bundle
(cd bundle && sha256sum install.conf >bundle.manifest)
check 0 verify_bundle
echo changed >>bundle/install.conf
check 1 verify_bundle
grep -q install.conf output
echo 'PASS dry-run and corrupted bundle refusal'

for distro in k0s kubeadm; do
  file=acceptance-offline-$distro.sh
  check 2 bash "$file"
  check 0 bash "$file" --help
  source <(sed -n '/^function section()/p; /^function finish()/,/^}/p' "$file")
  EVID=test fail=0 check 0 finish
  for n in 1 2 5; do
    EVID=test fail=$n check 1 finish
    grep -q "$n check" output
  done
done
NS= check 2 bash credflow-acceptance.sh
grep -Eq '^Create namespace=credflow-[0-9]+-[0-9]+ ' output
grep -q -- --write output
# Only substitute scripts below can be called by the wrapper.
echo 'echo "$1" >>calls' >block-egress.sh
echo 'exit 0' >acceptance-offline-k0s.sh
printf '%s\n' 'kill -TERM "$"' >> run-offline-acceptance.sh
iptables() { echo safe; }
export -f iptables
TUNNEL_HOST=192.0.2.3 check 1 bash run-offline-acceptance.sh k0s --install
[[ $(paste -sd ' ' calls) == 'apply check undo' ]]
echo 'PASS write guards, failure counts and emergency firewall restoration'
