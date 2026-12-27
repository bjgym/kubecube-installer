#!/usr/bin/env bash
# Check staged kubeadm manifests and k0s configuration without a live cluster.
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
for script in install_k8s.sh install_k0s.sh; do
  sed 's/\r$//' "$src/$script" > "$script"
done
clog() { :; }
fail() { echo "FAIL: $*" >&2; exit 1; }
source <(sed -n '/^function k8s_calico_/,/^}/p' install_k8s.sh)
source <(sed -n '/^function k0s_config_render()/,/^}/p; /^function cni_wait_ready()/,/^}/p' install_k0s.sh)
CNI=calico POD_CIDR=10.244.0.0/16
stage() {
  k8s_calico_prepare_manifest calico.yaml
  grep -A1 'name: CALICO_IPV4POOL_CIDR$' calico.yaml | grep -q '10.244.0.0/16'
  cp calico.yaml first.yaml
  k8s_calico_prepare_manifest calico.yaml
  cmp first.yaml calico.yaml
}
for manifest in "$src"/cni/calico/*/calico.yaml; do
  sed 's/\r$//' "$manifest" >calico.yaml
  stage
  grep -A3 'name: IP$' calico.yaml | grep -q 'fieldPath: status.hostIP' ||
    fail "legacy Calico must use the node host IP in $manifest"
  ! grep -q 'kubernetes-internal-ip' calico.yaml || fail 'unsupported method on legacy Calico'
done

# Exercise the downloaded 3.26.x manifest shape and another container's IP.
sed -e 's/\r$//' -e 's|hub.c.163.com/kubecube/calico/node:v3.19.1-m.*|docker.io/calico/node:v3.26.4|' \
  "$src/cni/calico/v1.26.0/calico.yaml" >modern.yaml
cat >> modern.yaml <<'EOF'
---
kind: DaemonSet
metadata:
  name: other
  namespace: kube-system
spec:
  template:
    spec:
      containers:
        - name: other
          env:
            - name: IP
              value: "autodetect"
EOF
cp modern.yaml calico.yaml
stage
[[ $(grep -c 'name: IP_AUTODETECTION_METHOD$' calico.yaml) == 1 ]] || fail 'missing or duplicate method'
grep -A1 'name: IP_AUTODETECTION_METHOD$' calico.yaml | grep -q 'kubernetes-internal-ip'
[[ $(grep -c 'value: "autodetect"' calico.yaml) == 2 ]] || fail 'changed another IP'
sed -i 's/kubernetes-internal-ip/interface=ens5/' calico.yaml
stage
grep -q 'interface=ens5' calico.yaml || fail 'lost explicit NIC'
sed -i 's/interface=ens5/first-found/' calico.yaml
stage
grep -q 'kubernetes-internal-ip' calico.yaml || fail 'left first-found active'
sed 's/name: IP$/name: IP_MISSING/' modern.yaml >calico.yaml
if (k8s_calico_prepare_manifest calico.yaml); then fail 'accepted an unrecognized manifest'; fi

K0S_CONFIG="$work/k0s.yaml" K0S_BIN=true IPADDR=192.0.2.10 K0S_API_PORT=6443
K0S_POD_CIDR=10.244.0.0/16 K0S_SERVICE_CIDR=10.96.0.0/12 CILIUM_KUBE_PROXY_REPLACEMENT=true
for CNI in calico cilium kuberouter; do
  k0s_config_render
  if [[ $CNI == calico ]]; then
    grep -A1 '^    calico:$' "$K0S_CONFIG" | grep -q '^      ipAutodetectionMethod: kubernetes-internal-ip$'
  elif grep -q 'ipAutodetectionMethod' "$K0S_CONFIG"; then
    fail "unexpected Calico settings for $CNI"
  fi
done

# Check the actual migration path with a fake service and local config. A
# running single-node controller must never invoke k0s reset on upgrade.
source <(sed -n '/^function k0s_reuse_calico()/,/^)/p; /^function Main()/,/^}/p;
  /^function k0s_service_start()/,/^}/p; /^function k0s_verify_checksum()/,/^}/p;
  /^function k0s_images_import()/,/^}/p' install_k0s.sh)
CNI=calico
K0S_BIN=fake_k0s K0S_VERSION=1.28.15
OFFLINE=true OFFLINE_BUNDLE_DIR="$work"
mkdir images
echo 'new platform release' >images/platform.tar
sha256sum images/platform.tar >bundle.manifest
fake_k0s() {
  echo "$*" >> calls
  case "$*" in
    "config validate "*) return 0 ;;
    "ctr -n k8s.io images ls") echo registry.k8s.io/pause:3.8 ;;
    "ctr -n k8s.io images import $work/images/platform.tar") [[ ${import_error:-false} == false ]] ;;
    *"get daemonset/calico-node"*) echo kubernetes-internal-ip ;;
    *"rollout status daemonset/calico-node"*) [[ ${broken:-false} == false ]] ;;
    *) fail "unexpected k0s operation $*" ;;
  esac
}
systemctl() {
  echo "$*" >> calls
  case "$1" in
    cat) return 0 ;;
    start) [[ ${start_error:-false} == false ]] ;;
    show) echo "argv[]=k0s controller --single --config $K0S_CONFIG ;" ;;
    restart) [[ ${restart_error:-false} == false ]] ;;
    *) fail "unexpected service operation $*" ;;
  esac
}
k0s_check_config() { :; }
k0s_wait_api() { echo wait-api >> calls; }
k0s_wait_ready() { :; }
kubeconfig_prepare() { :; }
k0s_prepare_host() { touch reinstalled; fail 'reinstalled k0s'; }
k0s_config_render
cp "$K0S_CONFIG" expected
sed '/^    calico:$/,+1d' expected >old
cp old "$K0S_CONFIG"
if (CNI=cilium Main); then fail 'accepted a different CNI over existing Calico'; fi
cmp old "$K0S_CONFIG"
if (restart_error=true Main); then fail 'ignored failed restart'; fi
cmp old "$K0S_CONFIG"
: > calls
Main
cmp expected "$K0S_CONFIG"
Main
[[ $(grep -c '^restart ' calls) == 1 ]] || fail 'second run restarted k0s'
[[ $(grep -Ec '^ctr .* images import ' calls) == 2 ]] || fail 'missing offline image import on migration or rerun'
awk '/^ctr .* images import / { imports++ } /^wait-api$/ { if (++waits != imports) bad = 1 }
     END { exit (bad || waits != 2) }' calls ||
  fail 'waited for the API before importing offline images'
if (start_error=true Main); then fail 'ignored failed start'; fi
if (import_error=true Main); then fail 'ignored a failed offline import'; fi
OFFLINE=false import_error=true Main
if (broken=true Main); then fail 'ignored failed rollout'; fi
sed 's/kubernetes-internal-ip/interface=ens5/' expected > "$K0S_CONFIG"
if (Main); then fail 'overwrote a site-specific configuration'; fi
grep -q 'interface=ens5' "$K0S_CONFIG"
[[ ! -e reinstalled ]] || fail 'attempted a fresh install during upgrade'
echo 'Calico node address checks passed'
