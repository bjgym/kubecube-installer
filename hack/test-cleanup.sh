#!/usr/bin/env bash
# Run the actual cleanup dispatch without privileges or host/cluster commands.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -f -- "$work"/{cleanup.sh,out,err,calls,unexpected,fixture/marker,fixture/manifests/install.conf}
      rmdir -- "$work/fixture/manifests" "$work/fixture" "$work"' EXIT
mkdir -p "$work/fixture/manifests"
printf 'POD_CIDR="10.25.0.0/16"\r\n' > "$work/fixture/manifests/install.conf"

# Redirect the installer's config reads to a private fixture. Never execute a
# command from the host PATH inside the test, even if a new uninstaller is added.
sed -e 's|/etc/kubecube|./fixture|g' -e 's/\r$//' "$here/../cleanup.sh" > "$work/cleanup.sh"

sandbox() (
  cd "$work" || exit 1
  set +e
  readonly PATH="$PWD/no-executables"
  # Inherited shell settings must never turn an uppercase typo into "all".
  shopt -s nocasematch
  command_not_found_handle() { printf '%s\n' "$*" >> unexpected; return 127; }
  record() { printf '%s\n' "$*" >> calls; }
  rm() {
    record rm "$@"
    # Simulate removal by changing only the marker. No real rm is reachable.
    if [[ "$*" == '-rf ./fixture' ]]; then
      printf 'removed\n' > fixture/marker
    fi
  }
  CONFIRM_CLUSTER_CLEANUP=${confirmation-sandbox}
  if [[ ${distribution:-} == k0s ]]; then k0s() { :; }; fi
  kubectl() {
    record kubectl "$@"
    case "$*" in
      'config current-context') echo sandbox ;;
      *'get crd -o name') echo crd/clusters.cluster.kubecube.io ;;
      *'get clusters.cluster.kubecube.io -o name') echo cluster/test ;;
      *'delete ns '*) return "${ns_status:-0}" ;;
    esac
  }
  helm() { record helm "$@"; }
  kubeadm() { record kubeadm "$@"; return "$reset_status"; }
  systemctl() { record systemctl "$@"; }
  ip() { record ip "$@"; }
  iptables() { record iptables "$@"; }
  modprobe() { record modprobe "$@"; }
  umount() { record umount "$@"; }
  grep() { record grep "$@"; }
  date() { record date "$@"; }
  awk() { :; }
  xargs() { :; }
  cut() { :; }
  tr() { :; }
  tail() { :; }
  source ./cleanup.sh "$@"
)

fail() {
  printf 'FAIL %s: %s\n' "$name" "$1" >&2
  cat "$work/err" "$work/calls" "$work/unexpected" >&2
  exit 1
}

reset_status=0
check() {
  local name=$1 expected_status=$2 expected_actions=$3 status=0 actions marker=kept
  shift 3
  printf 'kept\n' > "$work/fixture/marker"
  : > "$work/calls"
  : > "$work/unexpected"
  sandbox "$@" > "$work/out" 2> "$work/err" || status=$?
  [[ ! -s "$work/unexpected" ]] || fail "unexpected external command"
  [[ $status == "$expected_status" ]] || fail "expected exit $expected_status, got $status"
  if [[ $expected_actions == preview ]]; then
    ! grep -Eq '( delete | uninstall |^rm | reset )' "$work/calls" || fail "preview performed writes"
    expected_actions=''
  elif [[ -z "$expected_actions" ]]; then
    [[ ! -s "$work/calls" ]] || fail "help/invalid input performed work"
    if [[ $status == 0 ]]; then
      grep -q 'Usage:' "$work/out" || fail "missing help"
    else
      grep -q 'Usage:' "$work/err" || fail "missing diagnostic"
    fi
  fi
  actions=$(awk '
    /^helm uninstall / {print "kubecube"}
    /^kubeadm reset / {print "k8s"}
    /^systemctl stop docker$/ {print "docker"}
    /^systemctl disable containerd / {print "containerd"}
    /^systemctl stop cri-docker\.service$/ {print "cri"}
    /^rm .*\.\/fixture/ {print "config"}
  ' "$work/calls" | paste -sd ' ' -)
  [[ $actions == "$expected_actions" ]] || fail "expected [$expected_actions], got [$actions]"
  [[ $expected_actions != *config ]] || marker=removed
  [[ $(<"$work/fixture/marker") == "$marker" ]] || fail "wrong configuration state"
  printf 'PASS %s\n' "$name"
}

check typo 2 '' dokcer
check missing 2 ''
check empty 2 '' ''
check unknown-option 2 '' --invalid
check uppercase 2 '' ALL
check extra 2 '' all docker
check extra-empty 2 '' kubecube ''
check extra-help 2 '' --help all
check help-after-target 2 '' all --help
check short-help 0 '' -h
check help 0 '' --help
check platform 0 kubecube kubecube
check cluster 0 k8s k8s
check docker 0 'docker cri' docker
check containerd 0 containerd containerd
check complete 0 'kubecube k8s docker containerd cri config' all
reset_status=1 check reset-failed 1 'kubecube k8s' all

confirmation='' check preview 2 preview all
distribution=k0s check unsupported 2 preview all
INSTALL_NAMESPACE=custom RELEASE_NAME=mine ns_status=1 check denied 1 kubecube all
grep -q '^helm uninstall mine -n custom ' "$work/calls"
grep -q 'Namespaces may remain' "$work/out"
