#!/usr/bin/env bash
#
# Strips a build host back to "blank machine plus bundle".
#
# build-offline-bundle.sh needs docker, Go and a source tree. The acceptance run
# needs none of them, and leaving them behind would quietly answer the question
# the acceptance is asking: a bundle install must not depend on a runtime, a
# compiler, or a pre-warmed image store that the machine happens to have.
#
# After this runs, the only thing on the machine that the install did not put
# there is /opt/kubecube-offline.
#
#   ./cleanup-blank.sh            # print what it would do, change nothing
#   ./cleanup-blank.sh --yes      # do it
#
# It is deliberately not idempotent-hostile: running it twice is fine.

set -uo pipefail

OUT=${OUT:-/opt/kubecube-offline}
WORKSPACE=${WORKSPACE:-/root/kubecube-src}
POD_CIDR=${POD_CIDR:-10.244.0.0/16}
DO_IT=false
case "$#:${1:-}" in
  0:) ;;
  1:--yes) DO_IT=true ;;
  1:--help|1:-h) echo 'Usage: cleanup-blank.sh [--yes]. Erases cluster, toolchain, containers, network settings and WORKSPACE. Verify and preserve OUT.'; exit ;;
  *) echo 'Usage: cleanup-blank.sh [--yes]' >&2; exit 2 ;;
esac

function log() { echo -e "\033[32m[cleanup]\033[0m $*"; }
function warn() { echo -e "\033[33m[cleanup]\033[0m $*"; }

# remove deletes a path if it exists, saying so either way.
function remove() {
  local path=$1
  if [ ! -e "${path}" ]; then
    return 0
  fi
  if [ "${DO_IT}" = "true" ]; then
    rm -rf "${path}"
    log "removed ${path}"
  else
    warn "would remove ${path}"
  fi
}

# remove_pkgs purges packages the build needed and the install does not.
function remove_pkgs() {
  local pkgs=("$@")
  local installed=()
  local pkg
  for pkg in "${pkgs[@]}"; do
    if dpkg -s "${pkg}" > /dev/null 2>&1; then
      installed+=("${pkg}")
    fi
  done
  if [ ${#installed[@]} -eq 0 ]; then
    return 0
  fi

  if [ "${DO_IT}" = "true" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y "${installed[@]}" > /dev/null 2>&1 || \
      warn "purging ${installed[*]} reported an error, continuing"
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y > /dev/null 2>&1 || true
    log "purged packages: ${installed[*]}"
  else
    warn "would purge packages: ${installed[*]}"
  fi
}

function stop_k0s() {
  if command -v k0s > /dev/null 2>&1; then
    if [ "${DO_IT}" = "true" ]; then
      k0s stop > /dev/null 2>&1 || true
      systemctl stop k0scontroller > /dev/null 2>&1 || true
      k0s reset > /dev/null 2>&1 || true
    else
      warn "would stop and reset k0s"
    fi
  fi
  remove /etc/systemd/system/k0scontroller.service
  remove /etc/systemd/system/k0scontroller.service.d
  remove /etc/k0s
  remove /var/lib/k0s
  remove /run/k0s
  remove /usr/local/bin/k0s
  if [ "${DO_IT}" = "true" ]; then
    systemctl daemon-reload > /dev/null 2>&1 || true
  fi
}

function stop_docker() {
  if [ "${DO_IT}" = "true" ]; then
    systemctl stop docker docker.socket containerd > /dev/null 2>&1 || true
  else
    warn "would stop docker and containerd"
  fi

  # a local registry, if the build started one
  if command -v docker > /dev/null 2>&1; then
    local running
    running=$(docker ps -a --format '{{.Names}}' 2> /dev/null | grep -E '^(registry|k0s-member|k0s-stock)' || true)
    if [ -n "${running}" ]; then
      if [ "${DO_IT}" = "true" ]; then
        echo "${running}" | xargs -r docker rm -f > /dev/null 2>&1 || true
        log "removed containers: $(echo "${running}" | tr '\n' ' ')"
      else
        warn "would remove containers: $(echo "${running}" | tr '\n' ' ')"
      fi
    fi
  fi

  remove /etc/docker/daemon.json
  remove /etc/docker
  remove /var/lib/docker
  remove /var/lib/containerd
  remove /etc/containerd
  remove /run/docker.sock

  remove_pkgs docker.io docker-ce docker-ce-cli containerd.io containerd runc
}

# stop_kubeadm removes a cluster the kubeadm path installed.
#
# kubeadm reset is the canonical way to take its iptables rules away: kube-proxy
# and the CNI leave chains and jump rules in INPUT, FORWARD and the nat table,
# and deleting the files alone leaves a host that still routes like a cluster.
# The rest are the paths that survive the reset.
function stop_kubeadm() {
  if command -v kubeadm > /dev/null 2>&1; then
    if [ "${DO_IT}" = "true" ]; then
      kubeadm reset -f > /dev/null 2>&1 || true
      log "ran kubeadm reset"
    else
      warn "would run kubeadm reset"
    fi
  fi

  if [ "${DO_IT}" = "true" ]; then
    systemctl stop kubelet > /dev/null 2>&1 || true
  else
    warn "would stop kubelet"
  fi

  # Static pods are held by containerd's shims, and purging containerd does not
  # stop the processes those shims are running: the API server from the previous
  # run stays on 6443 and the next "kubeadm init" refuses with "Port 6443 is in
  # use". So the control plane is stopped and anything left over is killed.
  if [ "${DO_IT}" = "true" ]; then
    systemctl stop containerd > /dev/null 2>&1 || true
    local proc
    for proc in kube-apiserver kube-controller-manager kube-scheduler etcd; do
      if pkill -f "${proc}" > /dev/null 2>&1; then
        log "stopped leftover ${proc}"
      fi
    done
  else
    warn "would stop containerd and any leftover control plane process"
  fi

  remove /etc/kubernetes
  remove /var/lib/kubelet
  remove /var/lib/etcd
  remove /etc/containerd
  remove /var/lib/cni
  remove /usr/libexec/kubernetes
  remove /etc/systemd/system/kubelet.service
  remove /etc/systemd/system/kubelet.service.d
  remove /usr/local/bin/kubeadm
  remove /usr/local/bin/kubelet
  remove /usr/local/bin/kubectl

  if [ "${DO_IT}" = "true" ]; then
    systemctl daemon-reload > /dev/null 2>&1 || true
  fi
}

function remove_toolchain() {
  remove /usr/local/go
  remove /usr/lib/go-1.22
  remove /usr/lib/go
  remove /root/go
  remove /root/.cache/go-build
  remove /root/.cache/go
  # the apt packages prepare-build-host.sh installed
  remove_pkgs golang-go golang-1.22-go golang-1.22-src golang-src
  # the helm repository cache the bundle build adds
  remove /root/.config/helm
  remove /root/.cache/helm
}

function remove_install_leftovers() {
  # anything a rehearsal install produced
  remove /etc/kubecube
  remove /root/.kube
  remove /usr/local/bin/helm
  remove /usr/local/bin/kubectl
  remove /tmp/cilium-chart
  remove /tmp/k0s-member-ctx
  remove /tmp/kctl
  remove /tmp/cfsslimg
  # empty directories the container runtime packages leave behind: purging the
  # package does not take them, and an empty /etc/cni still looks like a machine
  # that has run a cluster before. /opt/cni is worse than empty — the docker.io
  # package installs the CNI plugin binaries there, and a CNI plugin on the
  # machine is something the install could pick up instead of the bundle's.
  remove /opt/containerd
  remove /opt/cni
  remove /etc/cni

}

function remove_sources() {
  remove "${WORKSPACE}"
}

# verify_bundle re-checks the bundle, because it is the only thing that survives
# and a corrupted one wastes the whole acceptance run.
function verify_bundle() {
  if [ ! -d "${OUT}" ]; then
    warn "${OUT} does not exist. Cannot verify the preserved bundle."
    return 1
  fi
  if [ ! -f "${OUT}/bundle.manifest" ]; then
    warn "${OUT}/bundle.manifest is missing"
    return 1
  fi

  log "verifying the bundle checksums"
  if (cd "${OUT}" && sha256sum -c bundle.manifest --quiet); then
    log "bundle checksums ok"
  else
    warn "bundle checksums FAILED"
    return 1
  fi
}

# assert_blank prints what the machine looks like now. The point is evidence: a
# reviewer should be able to read this and see that nothing the install needs is
# already lying around.
function assert_blank() {
  # bash caches where it found a command, and it does not re-check that the file
  # still exists. stop_k0s runs k0s before deleting it, so without this the
  # check below reports k0s on PATH after it has already been removed.
  hash -r

  echo
  log "blank-state assertions"
  local ok=true
  local path
  for path in /usr/local/bin/k0s /etc/k0s /var/lib/k0s /etc/docker /var/lib/docker \
    /var/lib/containerd /opt/containerd /opt/cni /etc/cni \
    /etc/kubernetes /var/lib/kubelet /var/lib/etcd /etc/containerd /var/lib/cni \
    /usr/local/bin/kubeadm /usr/local/bin/kubelet \
    /usr/local/go /root/go /etc/kubecube /root/.kube /usr/local/bin/helm; do
    if [ -e "${path}" ]; then
      warn "still present: ${path}"
      ok=false
    else
      log "absent: ${path}"
    fi
  done

  local cmd
  for cmd in docker k0s helm kubectl go containerd ctr runc dockerd kubeadm kubelet; do
    if command -v "${cmd}" > /dev/null 2>&1; then
      warn "still on PATH: ${cmd} ($(command -v "${cmd}"))"
      ok=false
    else
      log "not on PATH: ${cmd}"
    fi
  done

  local link
  for link in cilium_host cilium_net; do
    if ip link show "${link}" > /dev/null 2>&1; then
      warn "still present: interface ${link}"
      ok=false
    else
      log "no interface ${link}"
    fi
  done

  echo
  log "what remains under /opt:"
  ls -la /opt || true
  echo
  log "bundle size: $(du -sh "${OUT}" 2> /dev/null | awk '{print $1}')"
  echo
  if [ "${ok}" = "true" ]; then
    log "the machine is blank apart from the bundle"
  else
    warn "something above is still present"
  fi
}

# remove_cni_leftovers removes what the CNI put on the *host*.
#
# k0s reset takes the cluster away but not the things the CNI created outside it:
# the cilium_host/cilium_net veth pair stays in the host network namespace with
# its routes, and its iptables chains stay wired into INPUT and FORWARD. A
# machine that keeps them is not blank — the next cluster can inherit stale
# routes for the pod CIDR — and the forwarding rules the installer inserts have
# to go with them, or the next run starts from a state the previous one created.
function remove_cni_leftovers() {
  local link
  for link in cilium_host cilium_net lxc0; do
    if ip link show "${link}" > /dev/null 2>&1; then
      if [ "${DO_IT}" = "true" ]; then
        ip link del "${link}" > /dev/null 2>&1 || true
        log "removed interface ${link}"
      else
        warn "would remove interface ${link}"
      fi
    fi
  done

  # Every Cilium chain in every table, removed by pattern rather than by name.
  #
  # Naming them individually does not work: cilium creates CILIUM_PRE_nat,
  # CILIUM_OUTPUT_nat, CILIUM_PRE_raw, CILIUM_POST_mangle and more across four
  # tables, and the names move between versions. An earlier version of this
  # function listed names that never matched, so the chains survived and stayed
  # wired into OUTPUT, PREROUTING and POSTROUTING — and a leftover chain is not
  # inert. It rewrites and drops traffic for whatever is installed next, which is
  # how a kubeadm cluster on an "already cleaned" host ends up unable to reach
  # its own service VIP: calico's install-cni cannot fetch a token, the node never
  # gets a CNI, and it stays NotReady with every pod behind it Pending.
  #
  # Filtering the table dump and restoring it takes the chain declarations out
  # together with every jump into them, which is the only way to leave the table
  # consistent.
  local table
  for table in filter nat mangle raw; do
    if ! iptables -t "${table}" -S > /dev/null 2>&1; then
      continue
    fi
    if ! iptables -t "${table}" -S 2> /dev/null | grep -q CILIUM; then
      continue
    fi

    if [ "${DO_IT}" = "true" ]; then
      # -T, capital: iptables-restore's table flag is not the -t that every other
      # iptables command uses, and with the wrong one it fails without touching
      # the table. The dump carries its own "*nat"-style header, so the failure
      # mode of forgetting the flag entirely is a restore that works anyway.
      #
      # Retried and then checked rather than trusted: the restore has been
      # observed to succeed and leave the chains behind, and a silent failure
      # here is the difference between a blank host and one whose packet path is
      # still rewriting traffic.
      local attempt=0
      while [ "${attempt}" -lt 3 ] && iptables -t "${table}" -S 2> /dev/null | grep -q CILIUM; do
        attempt=$((attempt + 1))
        iptables-save -t "${table}" | grep -v CILIUM | iptables-restore -T "${table}" \
          || warn "could not rewrite the ${table} table (attempt ${attempt})"
      done

      if iptables -t "${table}" -S 2> /dev/null | grep -q CILIUM; then
        warn "Cilium's chains are still in the ${table} table: the next cluster's packet path is not clean"
      else
        log "removed Cilium's chains from the ${table} table"
      fi
    else
      warn "would remove Cilium's chains from the ${table} table"
    fi
  done

  # The agent's runtime state outlives its iptables chains and confuses the next
  # CNI on the machine. Cilium also mounts filesystems *under* these directories
  # — /run/cilium/cgroupv2 is the usual one — so the unmount has to be
  # recursive: rm -rf under a mount takes the contents and leaves the mount,
  # which is why /run/cilium survived an earlier version of this.
  local mp
  for mp in /run/cilium /sys/fs/bpf/cilium; do
    if mount | grep -q " ${mp}"; then
      if [ "${DO_IT}" = "true" ]; then
        umount -R "${mp}" > /dev/null 2>&1 || umount -lR "${mp}" > /dev/null 2>&1 || true
        log "unmounted everything under ${mp}"
      else
        warn "would unmount everything under ${mp}"
      fi
    fi
  done
  remove /run/cilium
  remove /var/run/cilium
  remove /sys/fs/bpf/cilium

  # the pod-network rules the provider inserts, and the unit drop-in that
  # reapplies them
  if [ "${DO_IT}" = "true" ]; then
    while iptables -D INPUT -s "${POD_CIDR}" -j ACCEPT > /dev/null 2>&1; do :; done
    while iptables -D FORWARD -s "${POD_CIDR}" -j ACCEPT > /dev/null 2>&1; do :; done
    ip route del "${POD_CIDR}" > /dev/null 2>&1 || true
  fi
  remove /etc/systemd/system/k0scontroller.service.d/forward.conf
  rmdir /etc/systemd/system/k0scontroller.service.d > /dev/null 2>&1 || true

  # back to the policy the machine had: UFW's default is DROP, and leaving it at
  # ACCEPT for the next run would change the condition being tested
  if [ "${DO_IT}" = "true" ]; then
    if command -v ufw > /dev/null 2>&1 && ufw status 2> /dev/null | grep -q "^Status: active"; then
      iptables -P FORWARD DROP
      log "restored the FORWARD policy to DROP (UFW's default)"
    fi
    systemctl daemon-reload > /dev/null 2>&1 || true
  fi
}

function Main() {
  if [ "${DO_IT}" != "true" ]; then
    warn "dry run: nothing will be changed. Re-run with --yes to do it."
    echo
  fi

  OUT=$(realpath -e -- "$OUT") || { warn 'Set OUT to an existing offline bundle.'; exit 2; }
  WORKSPACE=$(realpath -m -- "$WORKSPACE") || exit 2
  log "Preserve $OUT. Remove sources in $WORKSPACE."
  case "$OUT/" in
    /opt/cni/*|/opt/containerd/*|/etc/*|/var/*|/root/go/*|/root/.cache/*|/root/.kube/*|/usr/*|/tmp/*|"$WORKSPACE/"*)
      warn 'Move OUT outside the cleanup paths first.'; exit 2 ;;
  esac
  [[ $WORKSPACE == /*/* && $WORKSPACE != "$OUT/"* && $OUT != / ]] || { warn 'Check WORKSPACE and OUT before cleanup.'; exit 2; }
  verify_bundle || exit 1
  stop_k0s
  stop_kubeadm
  stop_docker
  remove_cni_leftovers
  remove_toolchain
  remove_install_leftovers
  remove_sources

  if [ "${DO_IT}" = "true" ]; then
    sync
  fi

  verify_bundle || exit 1
  assert_blank
}

Main
