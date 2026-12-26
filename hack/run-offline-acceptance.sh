#!/usr/bin/env bash
# Own the temporary firewall chain only for the duration of one acceptance.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
case "$#:${1:-}:${2:-}" in
  2:k0s:--install|2:kubeadm:--install) ;;
  *) echo 'Usage: TUNNEL_HOST=<session IP> bash hack/run-offline-acceptance.sh k0s|kubeadm --install'
     echo 'Reinstalls on a blank host and temporarily blocks egress. Preview with hack/acceptance-offline-<distro>.sh.'
     [[ $# == 1 && ${1:-} == --help ]] && exit 0
     exit 2 ;;
esac
[[ -n ${TUNNEL_HOST:-} ]] || { echo 'Set TUNNEL_HOST to preserve your session.' >&2; exit 2; }
rules=$(iptables -S) || exit 2
[[ $rules != *KUBECUBE-OFFLINE* ]] || { echo 'Existing KUBECUBE-OFFLINE rules. Inspect and resolve before running.' >&2; exit 2; }
echo "Emergency recovery: bash $here/block-egress.sh undo"
restore() {
  local rc=$?
  trap - EXIT INT TERM HUP
  bash "$here/block-egress.sh" undo || exit 1
  exit "$rc"
}
trap restore EXIT
trap 'exit 1' INT TERM HUP
bash "$here/block-egress.sh" apply
bash "$here/block-egress.sh" check
bash "$here/acceptance-offline-$1.sh" --install
