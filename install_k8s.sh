#!/usr/bin/env bash

set -e

DOCKER_VER=19.03.8
BASE="/etc/kubecube"
K8S_REGISTR="k8s.gcr.io"
CN_K8S_REGISTR="registry.cn-hangzhou.aliyuncs.com/google_containers"
CRI_DOCKERD_VERSION=0.3.0

source /etc/kubecube/manifests/install.conf
source /etc/kubecube/manifests/utils.sh

RELEASE=v${KUBERNETES_VERSION}

# The pod and service networks, both stated to kubeadm explicitly.
#
# Without a podSubnet kubeadm leaves Node.spec.podCIDR empty and the CNI decides
# the range: Calico's own default pool is 192.168.0.0/16. On any host whose
# network lives inside that range — 192.168.x is as common as it gets — pod IPs
# then come out of the node's own subnet, the kubelet answers for addresses that
# belong to pods, and services quietly land on the wrong host. It is a silent
# failure: the cluster reports Ready and half of it works, which is how an arm64
# metrics-server spent eleven days in ImagePullBackOff because its readiness
# probe was dialling the node's own address.
POD_CIDR=${POD_CIDR:-10.244.0.0/16}
SERVICE_CIDR=${SERVICE_CIDR:-10.96.0.0/12}

function docker_bin_get() {
  systemctl status docker|grep Active|grep -q running && { clog warn "docker is already running."; return 0; }

  if [[ -f "$BASE/down/docker-${DOCKER_VER}.tgz" ]];then
    clog warn "docker binaries already existed"
  else
    if [[ "$OFFLINE_INSTALL" == "true" ]]; then
      clog info "get docker binary from local"
      /bin/mv -f "${OFFLINE_PKG_PATH}/docker-$DOCKER_VER.tgz" "$BASE/down"
    else
      docker_bin_download
    fi
  fi

  tar zxf "$BASE/down/docker-$DOCKER_VER.tgz" -C "$BASE/down" && \
  /bin/cp -f "$BASE"/down/docker/* "$BASE/bin" && \
  /bin/mv -f "$BASE"/down/docker/* /usr/bin
#  ln -sf /usr/bin/docker /bin/docker
}

function docker_bin_download() {
  if [[ "$ZONE" == cn ]];then
    DOCKER_URL="https://kubecube.nos-eastchina1.126.net/docker-ce/linux/static/stable/$(arch)/docker-${DOCKER_VER}.tgz"
    #DOCKER_URL="https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/static/stable/$(arch)/docker-${DOCKER_VER}.tgz"
  else
    DOCKER_URL="https://download.docker.com/linux/static/stable/$(arch)/docker-${DOCKER_VER}.tgz"
  fi

  clog info "downloading docker binaries, version $DOCKER_VER"
  if [[ -e /usr/bin/curl ]];then
    curl -C- -O --retry 3 "$DOCKER_URL" || { clog error "downloading docker failed"; exit 1; }
  else
    wget -c "$DOCKER_URL" || { clog error "downloading docker failed"; exit 1; }
  fi
  /bin/mv -f "./docker-$DOCKER_VER.tgz" "$BASE/down"
}

function install_docker() {
  # check if a container runtime is already installed
  systemctl status docker|grep Active|grep -q running && { clog warn "docker is already running."; return 0; }

  clog debug "generate docker service file"

  # config docker service for systemd
  if [[ $(arch) == aarch64 ]]; then
  cat > /etc/systemd/system/docker.service << EOF
[Unit]
Description=Docker Application Container Engine
Documentation=http://docs.docker.io
[Service]
Environment="PATH=/usr/bin:/bin:/sbin:/usr/bin:/usr/sbin"
ExecStart=/usr/bin/dockerd
ExecStartPost=/sbin/iptables -I FORWARD -s 0.0.0.0/0 -j ACCEPT
ExecReload=/bin/kill -s HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
Delegate=yes
KillMode=process
[Install]
WantedBy=multi-user.target
EOF
  else
  cat > /etc/systemd/system/docker.service << EOF
[Unit]
Description=Docker Application Container Engine
Documentation=http://docs.docker.io
[Service]
Environment="PATH=/usr/bin:/bin:/sbin:/usr/bin:/usr/sbin"
ExecStartPre=/sbin/iptables -F
ExecStartPre=/sbin/iptables -X
ExecStartPre=/sbin/iptables -F -t nat
ExecStartPre=/sbin/iptables -X -t nat
ExecStartPre=/sbin/iptables -F -t raw
ExecStartPre=/sbin/iptables -X -t raw
ExecStartPre=/sbin/iptables -F -t mangle
ExecStartPre=/sbin/iptables -X -t mangle
ExecStart=/usr/bin/dockerd
ExecStartPost=/sbin/iptables -P INPUT ACCEPT
ExecStartPost=/sbin/iptables -P OUTPUT ACCEPT
ExecStartPost=/sbin/iptables -P FORWARD ACCEPT
ExecReload=/bin/kill -s HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
Delegate=yes
KillMode=process
[Install]
WantedBy=multi-user.target
EOF
  fi

  cat > /etc/systemd/system/docker.service << EOF
[Unit]
Description=Docker Application Container Engine
Documentation=http://docs.docker.io
[Service]
Environment="PATH=/usr/bin:/bin:/sbin:/usr/bin:/usr/sbin"
ExecStartPre=/sbin/iptables -F
ExecStartPre=/sbin/iptables -X
ExecStartPre=/sbin/iptables -F -t nat
ExecStartPre=/sbin/iptables -X -t nat
ExecStartPre=/sbin/iptables -F -t raw
ExecStartPre=/sbin/iptables -X -t raw
ExecStartPre=/sbin/iptables -F -t mangle
ExecStartPre=/sbin/iptables -X -t mangle
ExecStart=/usr/bin/dockerd
ExecStartPost=/sbin/iptables -P INPUT ACCEPT
ExecStartPost=/sbin/iptables -P OUTPUT ACCEPT
ExecStartPost=/sbin/iptables -P FORWARD ACCEPT
ExecReload=/bin/kill -s HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
Delegate=yes
KillMode=process
[Install]
WantedBy=multi-user.target
EOF

  # configuration for dockerd
  mkdir -p /etc/docker

  CGROUP_DRIVER="systemd"

  if [[ $(arch) == x86_64 ]]; then
  clog debug "generate docker config: /etc/docker/daemon.json"
  if [[ "$ZONE" == cn ]];then
    clog debug "prepare register mirror for $ZONE"
    cat > /etc/docker/daemon.json << EOF
{
  "exec-opts": ["native.cgroupdriver=$CGROUP_DRIVER"],
  "registry-mirrors": [
    "https://docker.mirrors.ustc.edu.cn",
    "http://hub-mirror.c.163.com"
  ],
  "max-concurrent-downloads": 10,
  "log-driver": "json-file",
  "log-level": "warn",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
    },
  "data-root": "/var/lib/docker"
}
EOF
  else
    clog debug "standard config without registry mirrors"
    cat > /etc/docker/daemon.json << EOF
{
  "exec-opts": ["native.cgroupdriver=$CGROUP_DRIVER"],
  "max-concurrent-downloads": 10,
  "log-driver": "json-file",
  "log-level": "warn",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
    },
  "data-root": "/var/lib/docker"
}
EOF
  fi
  else
  if [[ "$ZONE" == cn ]];then
    clog debug "prepare register mirror for $ZONE"
    cat > /etc/docker/daemon.json << EOF
{
  "exec-opts": ["native.cgroupdriver=$CGROUP_DRIVER"],
  "registry-mirrors": [
    "https://docker.mirrors.ustc.edu.cn",
    "http://hub-mirror.c.163.com"
  ],
  "max-concurrent-downloads": 10,
  "log-driver": "json-file",
  "log-level": "warn",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
    },
  "data-root": "/var/lib/docker"
}
EOF
  else
    clog debug "standard config without registry mirrors"
    cat > /etc/docker/daemon.json << EOF
{
  "exec-opts": ["native.cgroupdriver=$CGROUP_DRIVER"],
  "max-concurrent-downloads": 10,
  "log-driver": "json-file",
  "log-level": "warn",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
    },
  "data-root": "/var/lib/docker"
}
EOF
  fi
  fi

  # start docker service
  if [[ -e /etc/centos-release || -e /etc/redhat-release ]]; then
    clog debug "turn off selinux in CentOS/Redhat"
    getenforce|grep Disabled || setenforce 0
    sed -i 's/^SELINUX=.*$/SELINUX=disabled/g' /etc/selinux/config
  fi

  clog debug "enable and start docker"
  systemctl enable docker
  systemctl daemon-reload && systemctl restart docker && sleep 4
}

# install_missing_offline_packages installs bundle packages that are not yet
# installed. The same set carries containerd/runc, conntrack (kubeadm and
# kube-proxy need it) and sshpass (password-authenticated node join). A host
# that already had containerd — for example from an earlier Docker install —
# still needs the join tools; the ctr early return used to skip the whole set.
function install_missing_offline_packages() {
  local missing=()
  local deb
  local pkg

  for deb in "${OFFLINE_PKG_PATH}"/*.deb; do
    [ -f "${deb}" ] || continue
    pkg=$(dpkg-deb -f "${deb}" Package 2> /dev/null) || continue
    if ! dpkg -s "${pkg}" 2> /dev/null | grep -q '^Status: install ok installed$'; then
      missing+=("${deb}")
    fi
  done

  if [ "${#missing[@]}" -eq 0 ]; then
    return 0
  fi

  clog info "installing packages from the offline set that were not installed yet"
  if ! dpkg -i "${missing[@]}"; then
    clog error "installing the missing offline packages failed"
    exit 1
  fi
}

function containerd_installed(){
  CONTAINERD_VERSION=1.5.5
  if command -v docker >/dev/null 2>&1; then
    clog warn 'docker is installed; leaving it in place and continuing with containerd as the runtime selected by install.conf'
  else
    systemctl disable docker --now || true
  fi

  if command -v ctr >/dev/null 2>&1; then
    clog info 'exists containerd'
    if [[ "$OFFLINE_INSTALL" == "true" ]]; then
      install_missing_offline_packages
    fi
    return
  fi

  if [[ "$OFFLINE_INSTALL" == "true" ]]; then
    # The online path untars a containerd release tarball from the distribution
    # host. Offline the bundle carries packages instead, which is also the only
    # way to get runc and the rest of containerd's dependencies with it: the
    # release tarball has no runc in it.
    clog info "installing containerd from the bundle's packages"
    if ! dpkg -i "${OFFLINE_PKG_PATH}"/*.deb; then
      clog error "installing the bundled container runtime packages failed"
      exit 1
    fi
    if ! command -v ctr >/dev/null 2>&1; then
      clog error "ctr is still missing after installing the bundled packages"
      exit 1
    fi
    clog info "install containerd success"
    return
  fi

  os_arch="amd64"
  if [[ $(arch) == aarch64 ]]; then
    os_arch="arm64"
  fi

  wget https://kubecube.nos-eastchina1.126.net/containerd/"$CONTAINERD_VERSION"/containerd-"$CONTAINERD_VERSION"-linux-$os_arch.tar.gz -O containerd.tar.gz

  tar -C / -xzf containerd.tar.gz
  rm -rf containerd.tar.gz
  if command -v ctr >/dev/null 2>&1; then
    clog info "install containerd success"
  else
    clog error "install containerd fail"
    exit 1
  fi
}

function containerd_configuration() {
  #configuration net
  cat <<EOF | tee /etc/modules-load.d/containerd.conf
overlay
br_netfilter
EOF
  modprobe overlay
  modprobe br_netfilter

  cat <<EOF | tee /etc/sysctl.d/99-kubernetes-cri.conf
net.bridge.bridge-nf-call-iptables  = 1
net.ipv4.ip_forward                 = 1
net.bridge.bridge-nf-call-ip6tables = 1
EOF
  sysctl --system

  #configuration containerd
  mkdir /etc/containerd || true
  containerd config default > /etc/containerd/config.toml
  sed -i '/SystemdCgroup = false/d' /etc/containerd/config.toml
  sed -i '/containerd.runtimes.runc.options/a\ \ \ \ \ \ \ \ \ \ \ \ SystemdCgroup = true' /etc/containerd/config.toml
  systemctl daemon-reload
  systemctl enable containerd --now || true

  #configuration pause
  #
  # Offline the pause image is already in the bundle, under the name images.list
  # gives it, so the config has to name that same image: a sandbox_image the
  # bundle does not carry is a cluster whose pods never start, and containerd 2.x
  # defaults to registry.k8s.io/pause:3.10.1 — newer than the pause a 1.28 cluster
  # ships with — which an offline machine cannot pull.
  #
  # Added rather than rewritten: containerd 2.x's default config carries no
  # sandbox_image line at all. And kubelet's --pod-infra-container-image no longer
  # decides this, which is what its deprecation warning says: kubelet asks CRI.
  if [[ "$OFFLINE_INSTALL" == "true" ]]; then
    # Computed here rather than read from REGISTRY and PAUSE_VERSION, which are
    # set later in the run — this function is called before both, and the empty
    # values silently produced sandbox_image = "/pause:", which containerd
    # accepts and the kubelet then fails to resolve.
    local pause_registry="${K8S_REGISTR}"
    if [[ "$ZONE" == cn ]]; then
      pause_registry="${CN_K8S_REGISTR}"
    fi
    local pause_version="${PAUSE_VERSION:-3.9}"
    local sandbox="${pause_registry}/pause:${pause_version}"

    # Which table the key belongs to changed: containerd 2.x split the CRI plugin
    # and sandbox_image moved to io.containerd.cri.v1.images, while 1.x keeps it
    # in io.containerd.grpc.v1.cri. Writing it in the wrong table is accepted in
    # silence and ignored, which leaves the kubelet looking for the pause image
    # containerd defaults to — registry.k8s.io/pause:3.10.1 on 2.2, which an
    # offline machine cannot pull. The section headers are indented, so the match
    # allows leading space and the inserted line copies it.
    local cri_table=""
    local candidate
    for candidate in 'io\.containerd\.cri\.v1\.images' 'io\.containerd\.grpc\.v1\.cri'; do
      if grep -qE "^[[:space:]]*\[plugins\.[^]]*${candidate}" /etc/containerd/config.toml; then
        cri_table="${candidate}"
        break
      fi
    done

    if [ -n "${cri_table}" ]; then
      awk -v img="${sandbox}" -v table="${cri_table}" '
        { print }
        !done && $0 ~ "^[[:space:]]*\\[plugins\\.[^]]*" table {
          match($0, /^[[:space:]]*/)
          print substr($0, 1, RLENGTH) "sandbox_image = \"" img "\""
          done = 1
        }
      ' /etc/containerd/config.toml > /etc/containerd/config.toml.new
      mv /etc/containerd/config.toml.new /etc/containerd/config.toml
    else
      # No CRI section at all: write the table the modern layout expects.
      cat >> /etc/containerd/config.toml <<EOF

[plugins.'io.containerd.cri.v1.images']
  sandbox_image = "${sandbox}"
EOF
    fi

    # containerd 2.x reads the sandbox image from
    # [plugins.'io.containerd.cri.v1.images'.pinned_images] sandbox = ... and
    # ignores sandbox_image, which is the key 1.x uses. Writing only
    # sandbox_image looked right in the file and changed nothing: the kubelet kept
    # asking for registry.k8s.io/pause:3.10.1, containerd's own default, which an
    # offline machine cannot pull, and every pod failed with CreatePodSandbox.
    # Both keys are written, because containerd accepts and ignores the one it
    # does not use.
    if grep -qE "^[[:space:]]*\[plugins\.[^]]*pinned_images\]" /etc/containerd/config.toml; then
      if grep -qE "^[[:space:]]*sandbox[[:space:]]*=" /etc/containerd/config.toml; then
        sed -i -E "s|^[[:space:]]*sandbox[[:space:]]*=.*|      sandbox = \"${sandbox}\"|" /etc/containerd/config.toml
      else
        awk -v img="${sandbox}" '
          { print }
          !done && /^[[:space:]]*\[plugins\.[^]]*pinned_images\]/ {
            match($0, /^[[:space:]]*/)
            print substr($0, 1, RLENGTH) "  sandbox = \"" img "\""
            done = 1
          }
        ' /etc/containerd/config.toml > /etc/containerd/config.toml.new
        mv /etc/containerd/config.toml.new /etc/containerd/config.toml
      fi
    fi

    if grep -qE "sandbox_image = \"${pause_registry}/pause:" /etc/containerd/config.toml; then
      clog debug "containerd sandbox_image: $(grep sandbox_image /etc/containerd/config.toml | head -1 | tr -s ' ')"
      clog debug "containerd cri table: ${cri_table:-appended io.containerd.cri.v1.images}"
    else
      clog error "the containerd sandbox_image is missing or malformed; the kubelet would look for the pause image containerd defaults to and never find it offline"
      exit 1
    fi

    # The daemon was started earlier in this same function, before this edit, so
    # it is running the config from before the edit: containerd only reads
    # /etc/containerd/config.toml at startup, and "enable --now" on a running
    # unit does nothing. Without this restart everything above is written,
    # verified and then ignored.
    systemctl restart containerd
    systemctl is-active --quiet containerd \
      || { clog error "containerd did not come back after the sandbox image change"; exit 1; }

    # What the file says is not the evidence: "containerd config dump" prints the
    # value in force, and on 2.x that is pinned_images.sandbox. Reading the file is
    # what let a correct-looking sandbox_image sit there while the kubelet kept
    # asking for a different image.
    local in_force
    in_force=$(containerd config dump 2> /dev/null | grep -E "^[[:space:]]*sandbox(_image)?[[:space:]]*=" | tr -s ' ' | tr '\n' ' ')
    if echo "${in_force}" | grep -qE "${pause_registry}/pause:"; then
      clog debug "containerd sandbox image in force: ${in_force}"
    else
      clog error "containerd is not using the sandbox image this bundle carries; in force: ${in_force:-none}"
      exit 1
    fi
  elif [[ "$ZONE" == cn ]];then
    sed -i 's|k8s.gcr.io/pause|registry.cn-hangzhou.aliyuncs.com/k8sxio/pause|' /etc/containerd/config.toml
    ctr -n k8s.io i pull registry.cn-hangzhou.aliyuncs.com/k8sxio/pause:3.5 || true
    ctr -n k8s.io i tag registry.cn-hangzhou.aliyuncs.com/k8sxio/pause:3.5 k8s.gcr.io/pause:3.5 || true
  fi
}


function k8s_bin_get() {
  [[ (-f "/usr/local/bin/kubelet") && (-f "/usr/local/bin/kubeadm") && (-f "/usr/local/bin/kubectl") && (-f "/usr/local/bin/crictl") ]] && { clog warn "kubernetes binaries existed"; return 0; }

  os_arch="amd64"
  if [[ $(arch) == aarch64 ]]; then
      os_arch="arm64"
  fi

  CNI_VERSION="v0.8.2"
  RELEASE_VERSION="v0.4.0"
  DOWNLOAD_DIR=/usr/local/bin
  # The pause image the bundle carries; images/k8s/<version>/images.list names the
  # same one, and containerd's sandbox_image has to agree with it or pods never
  # get a sandbox.
  PAUSE_VERSION="3.9"

  # crictl tracks the Kubernetes minor version, and that matters more than it
  # looks: crictl up to 1.25 speaks CRI v1alpha2, containerd 2.x serves only v1,
  # and kubeadm's preflight asks crictl for the runtime status. A v1.22.0 crictl
  # against containerd 2.2 fails with "unknown service
  # runtime.v1alpha2.RuntimeService", which reads like a broken container runtime
  # and is really a client that is too old. The bundle carries the file this name
  # resolves to, so the builder derives it the same way.
  CRICTL_VERSION="v1.17.0"
  K8S_VERSION_MAIN=$(echo "$KUBERNETES_VERSION"|cut -d. -f2)
  if [ $K8S_VERSION_MAIN -gt 21 ]; then
    CRICTL_VERSION="v1.${K8S_VERSION_MAIN}.0"
  fi

  mkdir -p /opt/cni/bin
  mkdir -p $DOWNLOAD_DIR
  mkdir -p /etc/systemd/system/kubelet.service.d

  if [[ "$OFFLINE_INSTALL" == "true" ]]; then
    k8s_bin_local
  else
    k8s_bin_download
  fi

  # The kubelet needs to be told which CRI endpoint to use. With containerd that
  # has to be explicit: the dockershim it would otherwise fall back to was
  # removed in 1.24, so a kubelet without this line never registers a node. It
  # used to be written only on the download path, which left the offline path
  # with a kubelet that could not start at all.
  if [[ ${CONTAINER_RUNTIME} = "containerd" ]]; then
    # --container-runtime is deliberately absent: kubelet removed it in 1.27 when
    # dockershim went away, and a kubelet that is handed it refuses to start at
    # all — "failed to parse kubelet flag: unknown flag: --container-runtime" —
    # which reads as a broken node rather than a stale flag. The endpoint is what
    # selects the runtime now.
    sed -i '2a\Environment="KUBELET_EXTRA_ARGS=--runtime-cgroups=/system.slice/containerd.service --runtime-request-timeout=15m --container-runtime-endpoint=unix:///run/containerd/containerd.sock"' /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
  fi
}

function k8s_bin_local() {
  clog info "get k8s bin from local"

  clog debug "get cni plugin"
  tar -zxvf ${OFFLINE_PKG_PATH}/cni-plugins-linux-${os_arch}-${CNI_VERSION}.tgz -C /opt/cni/bin > /dev/null

  # crictl is what the *online* path pulls images with. Offline the images come
  # from the bundle, so it is optional here: it is not in the Ubuntu archive and
  # its only other source is GitHub, which is exactly what an offline machine
  # cannot reach.
  if [ -f "${OFFLINE_PKG_PATH}/crictl-${CRICTL_VERSION}-linux-${os_arch}.tar.gz" ]; then
    clog debug "get crictl"
    tar -zxvf ${OFFLINE_PKG_PATH}/crictl-${CRICTL_VERSION}-linux-${os_arch}.tar.gz -C $DOWNLOAD_DIR > /dev/null
  else
    clog warn "no crictl in the offline package; it is only used to pull images, which offline comes from the bundle"
  fi

  clog debug "get kubeadm,kubelet,kubectl"
  # Copied, not moved. The offline package is the only source of these three
  # binaries, and moving them out of it leaves a bundle that installs a cluster
  # exactly once: a second run — after a failure, or on a second machine that
  # shares the package — fails on a kubeadm that is no longer there.
  cp -a ${OFFLINE_PKG_PATH}/kubeadm $DOWNLOAD_DIR
  cp -a ${OFFLINE_PKG_PATH}/kubelet $DOWNLOAD_DIR
  cp -a ${OFFLINE_PKG_PATH}/kubectl $DOWNLOAD_DIR
  # One path per argument. The brace form "{a,b,c}" is not expansion, it is a
  # single word with braces in it, so the old chmod matched nothing and left the
  # three binaries without the execute bit.
  chmod +x "${DOWNLOAD_DIR}/kubeadm" "${DOWNLOAD_DIR}/kubelet" "${DOWNLOAD_DIR}/kubectl"

  clog debug "config for kubelet service"
  cat ${OFFLINE_PKG_PATH}/kubelet.service | sed "s:/usr/bin:${DOWNLOAD_DIR}:g" | tee /etc/systemd/system/kubelet.service
  cat ${OFFLINE_PKG_PATH}/10-kubeadm.conf | sed "s:/usr/bin:${DOWNLOAD_DIR}:g" | tee /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
}

function k8s_bin_download() {
  clog info "downloading kubernetes: ${KUBERNETES_VERSION} binaries"

  clog debug "downloading cni plugin"

  if [[ "$ZONE" == cn ]];then
    curl -L "https://kubecube.nos-eastchina1.126.net/containernetworking/${CNI_VERSION}/cni-plugins-linux-${os_arch}-${CNI_VERSION}.tgz" | tar -C /opt/cni/bin -xz

    clog debug "downloading crictl"
    curl -L "https://kubecube.nos-eastchina1.126.net/cri-tools/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${os_arch}.tar.gz" | tar -C $DOWNLOAD_DIR -xz

    clog debug "downloading kubeadm,kubelet,kubectl"
#    RELEASE=v${KUBERNETES_VERSION}
    cd $DOWNLOAD_DIR
    curl -L --remote-name-all https://kubecube.nos-eastchina1.126.net/kubernetes/${RELEASE}/bin/linux/${os_arch}/{kubeadm,kubelet,kubectl}
    chmod +x {kubeadm,kubelet,kubectl}

    clog debug "config for kubelet service"
#    RELEASE_VERSION="v0.4.0"
    curl -sSL "https://kubecube.nos-eastchina1.126.net/githubusercontent/kubernetes/${RELEASE_VERSION}/cmd/kubepkg/templates/latest/deb/kubelet/lib/systemd/system/kubelet.service" | sed "s:/usr/bin:${DOWNLOAD_DIR}:g" | tee /etc/systemd/system/kubelet.service
    curl -sSL "https://kubecube.nos-eastchina1.126.net/githubusercontent/kubernetes/${RELEASE_VERSION}/cmd/kubepkg/templates/latest/deb/kubeadm/10-kubeadm.conf" | sed "s:/usr/bin:${DOWNLOAD_DIR}:g" | tee /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
  else
    curl -L "https://github.com/containernetworking/plugins/releases/download/${CNI_VERSION}/cni-plugins-linux-${os_arch}-${CNI_VERSION}.tgz" | tar -C /opt/cni/bin -xz

    clog debug "downloading crictl"
    curl -L "https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${os_arch}.tar.gz" | tar -C $DOWNLOAD_DIR -xz

    clog debug "downloading kubeadm,kubelet,kubectl"
#    RELEASE=v${KUBERNETES_VERSION}
    cd $DOWNLOAD_DIR
    curl -L --remote-name-all https://storage.googleapis.com/kubernetes-release/release/${RELEASE}/bin/linux/${os_arch}/{kubeadm,kubelet,kubectl}
    chmod +x {kubeadm,kubelet,kubectl}

    clog debug "config for kubelet service"
#    RELEASE_VERSION="v0.4.0"
    curl -sSL "https://raw.githubusercontent.com/kubernetes/release/${RELEASE_VERSION}/cmd/kubepkg/templates/latest/deb/kubelet/lib/systemd/system/kubelet.service" | sed "s:/usr/bin:${DOWNLOAD_DIR}:g" | tee /etc/systemd/system/kubelet.service
    curl -sSL "https://raw.githubusercontent.com/kubernetes/release/${RELEASE_VERSION}/cmd/kubepkg/templates/latest/deb/kubeadm/10-kubeadm.conf" | sed "s:/usr/bin:${DOWNLOAD_DIR}:g" | tee /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
  fi

  if [[ "$CONTAINER_RUNTIME" == "docker" ]] ;then
    firstVersion=$(echo "$KUBERNETES_VERSION" | awk -F '.' '{{print $1}}')
    secondVersion=$(echo "$KUBERNETES_VERSION" | awk -F '.' '{{print $2}}')
    if [[ "$firstVersion" -eq 1 && "$secondVersion" -gt 23 ]];then
        cri_dockerd_install
    fi
  fi
}

function cri_dockerd_install() {
    systemctl status cri-docker|grep Active|grep -q running && { clog warn "cri-docker is already running."; return 0; }
    clog info "start install cri docker"
    cd $DOWNLOAD_DIR
    curl -L --remote-name-all https://kubecube.nos-eastchina1.126.net/cri-dockerd/${CRI_DOCKERD_VERSION}/${os_arch}/{cri-docker.service,cri-docker.socket,cri-dockerd}
    clog info "get cri docker end"
    chmod +x cri-dockerd
    mv cri-dockerd /usr/local/bin/cri-dockerd || true
    mv cri-docker.service /etc/systemd/system/cri-docker.service
    mv cri-docker.socket /etc/systemd/system/cri-docker.socket
    clog info "move cri docker service end"
    sed -i -e 's,/usr/bin/cri-dockerd,/usr/local/bin/cri-dockerd,' /etc/systemd/system/cri-docker.service
    systemctl daemon-reload
    systemctl enable cri-docker.service
    systemctl enable --now cri-docker.socket
    clog info "start cri docker service end"
}

function images_download() {
  if [[ "$OFFLINE_INSTALL" == "true" ]]; then
      clog info "loading image form local"
      if [[ ${CONTAINER_RUNTIME} = "containerd" ]]; then
        # Same archive, same importer as the k0s path. The bundle normalises it
        # first: docker save writes an archive whose OCI index names platforms
        # the archive does not carry, and containerd follows that index and
        # fails with "content digest ...: not found".
        ctr -n k8s.io images import "${OFFLINE_PKG_PATH}/offline_images.tar" \
          || { clog error "importing the kubeadm image archive failed"; exit 1; }
        # A full bundle carries the platform images in images/platform.tar.
        # k0s imports every archive under images/; this path used to import only
        # the cluster archive, so a full kubeadm install started its pods against
        # a registry a blank target cannot reach. A member needs its agent
        # images too. A cluster-only target does not need the platform.
        if [[ ( "${INSTALL_KUBECUBE_PIVOT}" == "true" || "${INSTALL_KUBECUBE_MEMBER:-false}" == "true" ) && -f "${OFFLINE_BUNDLE_DIR}/images/platform.tar" ]]; then
          ctr -n k8s.io images import "${OFFLINE_BUNDLE_DIR}/images/platform.tar" \
            || { clog error "importing the platform image archive failed"; exit 1; }
        fi
        if [[ -f "${OFFLINE_BUNDLE_DIR}/images/agentenv.tar" ]]; then
          ctr -n k8s.io images import "${OFFLINE_BUNDLE_DIR}/images/agentenv.tar" \
            || { clog error "importing the agentenv image archive failed"; exit 1; }
        fi
      else
        docker load < "${OFFLINE_PKG_PATH}/offline_images.tar" \
          || { clog error "loading the kubeadm image archive failed"; exit 1; }
        if [[ ( "${INSTALL_KUBECUBE_PIVOT}" == "true" || "${INSTALL_KUBECUBE_MEMBER:-false}" == "true" ) && -f "${OFFLINE_BUNDLE_DIR}/images/platform.tar" ]]; then
          docker load < "${OFFLINE_BUNDLE_DIR}/images/platform.tar" \
            || { clog error "loading the platform image archive failed"; exit 1; }
        fi
        if [[ -f "${OFFLINE_BUNDLE_DIR}/images/agentenv.tar" ]]; then
          docker load < "${OFFLINE_BUNDLE_DIR}/images/agentenv.tar" \
            || { clog error "loading the agentenv image archive failed"; exit 1; }
        fi
      fi
  else
      clog info "downloading images"

      # download k8s images
      if [[ "$INSTALL_KUBERNETES" == "true" ]]; then
        for image in $(cat /etc/kubecube/manifests/images/k8s/v${KUBERNETES_VERSION}/images.list)
        do
            if [[ ${CONTAINER_RUNTIME} = "containerd" ]]; then
                 clog debug "pulling image ${image}"
                 crictl pull "${image}"
            elif [[ ${CONTAINER_RUNTIME} = "docker" ]]; then
                 /usr/bin/docker pull "${image}"
            else
              clog error "container_runtime error, only support docker and containerd now!"
              exit 1
            fi
        done
      fi

      # todo: downloads image need by cube pivot cluster
      if [[ "$INSTALL_KUBECUBE_PIVOT" == "true" ]]; then
        for image in $(cat /etc/kubecube/kubecube-chart/images.list)
        do
            if [[ ${CONTAINER_RUNTIME} = "containerd" ]]; then
                 clog debug "pulling image ${image}"
                 crictl pull "${image}"
            elif [[ ${CONTAINER_RUNTIME} = "docker" ]]; then
                 /usr/bin/docker pull "${image}"
            else
              clog error "container_runtime error, only support docker and containerd now!"
              exit 1
            fi
        done
      fi
  fi
}

# k8s_prepare_host_network lets pod traffic through a host firewall.
#
# Ubuntu with ufw enabled — which is the default on a fresh 24.04 — sets the INPUT
# and FORWARD policies to DROP ("deny (incoming), deny (routed)"), and Kubernetes
# needs both paths: pod to a service on this node is INPUT, pod to anywhere else
# is FORWARD. The cluster then looks healthy — control plane up, node registered —
# and every pod fails with "connect: operation not permitted". The first thing to
# notice here was calico's own install-cni, whose token request to the API server
# goes through the service ClusterIP.
#
# The k0s path learned this already; these are the same rules for kubeadm, with
# the service CIDR added because a pod reaches the API server through its
# ClusterIP rather than the node address.
function k8s_prepare_host_network() {
  local pod_cidr="${POD_CIDR}"
  local service_cidr="${SERVICE_CIDR}"
  local forward_policy
  forward_policy=$(iptables -S FORWARD | head -1)

  if [ "${forward_policy}" != "-P ACCEPT" ] \
    || iptables -S FORWARD | grep -q "ufw-before-forward"; then
    clog warn "a host firewall is dropping pod traffic (FORWARD: ${forward_policy#-P }); allowing pod and service traffic through"
    iptables -P FORWARD ACCEPT
    iptables -I FORWARD 1 -s "${service_cidr}" -j ACCEPT
    iptables -I INPUT 1 -s "${pod_cidr}" -j ACCEPT
    iptables -I FORWARD 1 -s "${pod_cidr}" -j ACCEPT

    # The rules are lost when the firewall reloads, so they are re-applied every
    # time the kubelet starts — the one service every node runs.
    mkdir -p /etc/systemd/system/kubelet.service.d
    {
      echo '[Service]'
      echo '# Pod traffic has to reach services on this node (INPUT) and leave it'
      echo '# (FORWARD). ufw drops both, and these rules do not survive a reload.'
      echo 'ExecStartPost=/sbin/iptables -P FORWARD ACCEPT'
      echo "ExecStartPost=/sbin/iptables -I FORWARD 1 -s ${service_cidr} -j ACCEPT"
      echo "ExecStartPost=/sbin/iptables -I INPUT 1 -s ${pod_cidr} -j ACCEPT"
      echo "ExecStartPost=/sbin/iptables -I FORWARD 1 -s ${pod_cidr} -j ACCEPT"
    } > /etc/systemd/system/kubelet.service.d/forward.conf
    systemctl daemon-reload
    clog info "pod traffic allowed; rules re-applied when the kubelet starts"
  fi
}

# kube-proxy and the runtime use inotify. Exhausting the per-user instance
# limit reports "too many open files" even with ample file descriptors.
function ensure_inotify_capacity() {
  local count
  count=$(sysctl -n fs.inotify.max_user_instances) || return 1
  if [ "${count}" -lt 512 ]; then
    clog info "raising the inotify instance limit from ${count} to 512"
    echo 'fs.inotify.max_user_instances = 512' > /etc/sysctl.d/99-kubecube-inotify.conf
    sysctl -p /etc/sysctl.d/99-kubecube-inotify.conf
  fi
}

function preparation() {
  clog info "doing previous preparation"

  check_cluster_cidrs

  k8s_prepare_host_network
  ensure_inotify_capacity

  clog debug "closing swap"
  swapoff -a
  sed -i '/swap/s/^/#/g' /etc/fstab

  clog debug "config kernel params, passing bridge flow of IPv4 to iptables chain"
cat >/etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-ip6tables = 1
net.bridge.bridge-nf-call-iptables = 1
EOF
  modprobe br_netfilter
  sysctl -p /etc/sysctl.d/k8s.conf
  echo "1" > /proc/sys/net/ipv4/ip_forward

  clog info "enable kubelet service"
  # Only enable here. kubeadm init/join writes /var/lib/kubelet/config.yaml,
  # and a kubelet started before that exists exits with "failed to load kubelet
  # config file" and, under set -e, aborts the install before kubeadm runs.
  systemctl enable kubelet
}

function make_cluster_configuration (){
  clog info "make configuration for kubeadm"

  mkdir -p /etc/cube/kubeadm

  REGISTRY=${K8S_REGISTR}
  if [[ "$ZONE" == cn ]];then
    REGISTRY=${CN_K8S_REGISTR}
  fi

  if [ ! -z ${KUBERNETES_BIND_ADDRESS} ]; then
    clog info "use customize k8s bind address ${KUBERNETES_BIND_ADDRESS}"
    IPADDR=${KUBERNETES_BIND_ADDRESS}
  fi

API_SERVER_CONF=$(cat <<- EOF
# set control plane components listen on IPADDR
controllerManager:
  extraArgs:
    bind-address: ${IPADDR}
scheduler:
  extraArgs:
    bind-address: ${IPADDR}
imageRepository: ${REGISTRY}
EOF
)
# enable metrics endpoint on all interfaces
KUBE_PROXY_CONF=$(cat <<- EOF
apiVersion: kubeproxy.config.k8s.io/v1alpha1
kind: KubeProxyConfiguration
metricsBindAddress: 0.0.0.0:10249
EOF
)

if [ -z ${CONTROL_PLANE_ENDPOINT} ]; then
  clog debug "vip not be set, use node ip"
  CONTROL_PLANE_ENDPOINT=${IPADDR}
fi

# Which kubeadm config API to write. v1beta2 is what 1.15 through 1.21 read;
# 1.22 moved to v1beta3, and kubeadm 1.28 refuses to migrate v1beta2 at all —
# "your configuration file uses an old API spec ... Please use kubeadm v1.22
# instead" — which is where installing 1.28 from this path stopped. v1beta3 is
# accepted from 1.22 through 1.29 and migrates cleanly to the v1beta4 that 1.27+
# writes, so one spec covers everything the installer supports and the migrate
# step below still runs.
local minor
minor=$(echo "${KUBERNETES_VERSION}" | cut -d. -f2)
KUBEADM_API="kubeadm.k8s.io/v1beta2"
if [ "${minor}" -ge 22 ]; then
  KUBEADM_API="kubeadm.k8s.io/v1beta3"
fi
clog debug "kubeadm config api ${KUBEADM_API} for kubernetes ${KUBERNETES_VERSION}"

cat >/etc/cube/kubeadm/init.config <<EOF
apiVersion: ${KUBEADM_API}
kind: ClusterConfiguration
kubernetesVersion: ${KUBERNETES_VERSION}
controlPlaneEndpoint: ${CONTROL_PLANE_ENDPOINT}
networking:
  podSubnet: ${POD_CIDR}
  serviceSubnet: ${SERVICE_CIDR}
${API_SERVER_CONF}
---
${KUBE_PROXY_CONF}
EOF
}

# cni_manifest_path resolves the staged CNI manifest. Every curated Calico
# directory in this repository names it calico.yaml, and the kubeadm builder
# stages later versions under the same name. Looking for a YAML file in the
# directory keeps a curated release that names it differently installable,
# instead of assuming calico.yaml.
function cni_manifest_path() {
  local dir="/etc/kubecube/manifests/cni/${CNI}/${RELEASE}"
  local manifest

  [ -d "${dir}" ] || return 1
  manifest=$(find "${dir}" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) -print \
    | sort | head -n 1)
  [ -n "${manifest}" ] || return 1
  printf '%s\n' "${manifest}"
}

# Transform only the calico-node container in the shipped multi-document YAML.
# Look up the image and env entries first so a custom IP or selector survives a
# rerun. Calico before 3.22 cannot parse kubernetes-internal-ip, but accepts
# the kubelet's host IP directly via the Downward API.
function k8s_calico_node_ip() {
  local manifest=$1 tmp
  tmp=$(mktemp "${manifest}.XXXXXX") || return 1
  if ! awk '
    NR == FNR {
      if (/^---/) ds = node = inSystem = container = 0
      if (/^kind: DaemonSet[[:space:]]*$/) ds = 1
      if (/^  name: calico-node[[:space:]]*$/) node = 1
      if (/^  namespace: kube-system[[:space:]]*$/) inSystem = 1
      if (/^        - name:/) container = ds && node && inSystem && $3 == "calico-node"
      if (!container) next
      if (/^          image:/) {
        images++
        split($2, tag, /:v/)
        split(tag[2], version, /[.]/)
        modern = version[1] + 0 > 3 || (version[1] == 3 && version[2] + 0 >= 22)
      }
      if (/^            - name: IP[[:space:]]*$/) { ips++; ip = FNR + 1 }
      if (/^            - name: IP_AUTODETECTION_METHOD[[:space:]]*$/) { methods++; method = FNR + 1 }
      if (FNR == ip) autoIP = ($1 == "value:" && $2 ~ /^"?autodetect"?$/)
      if (FNR == method) defaultMethod = ($1 == "value:" && $2 ~ /^"?first-found"?$/)
      # Match the order used by kubectl set env on a previously repaired node.
      if (ip && !endEnv && /^          [a-zA-Z]/) endEnv = FNR
      next
    }
    FNR == 1 {
      if (images != 1 || ips != 1 || methods > 1) exit 1
      change = autoIP && (!methods || defaultMethod)
      if (change && modern && !methods && !endEnv) exit 1
    }
    change && !modern && methods && (FNR == method - 1 || FNR == method) { next }
    change && FNR == ip && !modern {
      print "              valueFrom:"
      print "                fieldRef:"
      print "                  fieldPath: status.hostIP"
      next
    }
    change && modern && FNR == endEnv && !methods {
      print "            - name: IP_AUTODETECTION_METHOD"
      print "              value: \"kubernetes-internal-ip\""
    }
    change && modern && FNR == method {
      print "              value: \"kubernetes-internal-ip\""
      next
    }
    { print }
  ' "$manifest" "$manifest" > "$tmp" || [[ ! -s $tmp ]]; then
    rm -f "$tmp"
    clog error "Cannot identify the calico-node image and IPv4 settings in $manifest"
    return 1
  fi
  if cmp -s "$manifest" "$tmp"; then
    rm -f "$tmp"
  else
    chmod --reference="$manifest" "$tmp" && mv -f "$tmp" "$manifest"
  fi
}

# Prepare the exact file passed to kubectl on initial installs and reruns.
# Calico ships its pool commented out and falls back to 192.168.0.0/16, so on a
# host whose own network is inside that range the pool overlaps it. The two lines
# are uncommented and set in the staged manifest, and the result is checked rather
# than assumed: a calico release that renames them fails the install instead of
# silently picking a pool that collides with the node's addresses.
function k8s_calico_prepare_manifest() {
  local manifest=$1
  [ "${CNI}" = "calico" ] || return 0
  k8s_calico_node_ip "$manifest" || return 1

  sed -i -E \
    -e "s|^([[:space:]]*)# - name: CALICO_IPV4POOL_CIDR|\1- name: CALICO_IPV4POOL_CIDR|" \
    -e "s|^([[:space:]]*)#   value: \"192.168.0.0/16\"|\1  value: \"${POD_CIDR}\"|" \
    "${manifest}"

  # A manifest that ships the value already uncommented: make it ours as well, so
  # a custom POD_CIDR applies whichever form the calico release uses.
  sed -i -E \
    -e "/- name: CALICO_IPV4POOL_CIDR/{n;s|^([[:space:]]*)value: .*|\1value: \"${POD_CIDR}\"|}" \
    "${manifest}"

  if ! grep -A1 -- "- name: CALICO_IPV4POOL_CIDR" "${manifest}" | grep -q "value: \"${POD_CIDR}\""; then
    clog error "could not set CALICO_IPV4POOL_CIDR to ${POD_CIDR} in ${manifest}: this calico manifest no longer matches the pattern"
    exit 1
  fi
  clog info "calico pod pool set to ${POD_CIDR}"
}

# stage_kubeconfig installs a kubeconfig at DEST without clobbering an existing
# one: create it 0600 when absent; leave an identical regular file untouched;
# refuse a different file, a symlink or a non-regular entry and keep it intact.
function stage_kubeconfig() {
  local source=$1
  local dest=$2

  if [ ! -f "${source}" ]; then
    clog error "kubeconfig source ${source} does not exist"
    return 1
  fi

  if [ -L "${dest}" ]; then
    clog error "${dest} is a symlink; keeping it unchanged and refusing to replace it with ${source}. Move it aside before retrying"
    return 1
  fi

  if [ ! -e "${dest}" ]; then
    install -m 0600 "${source}" "${dest}"
    return 0
  fi

  if [ ! -f "${dest}" ]; then
    clog error "${dest} exists but is not a regular file; keeping it unchanged and refusing to replace it with ${source}"
    return 1
  fi

  if cmp -s "${source}" "${dest}"; then
    clog info "keeping existing ${dest}; it already matches ${source}"
    return 0
  fi

  clog error "${dest} differs from ${source}; keeping the existing file unchanged. Move it aside before retrying so the installer can stage its own kubeconfig"
  return 1
}

# check_existing_control_plane verifies that an existing admin.conf belongs to
# this host and matches this installer's configuration before a retry skips
# kubeadm init. It takes the kubeconfig and manifests directory as arguments so
# the checks can be exercised with temporary files.
function check_existing_control_plane() {
  local admin_conf=$1
  local manifests_dir=$2
  local host_name
  local expected_endpoint
  local expected_server
  local expected_version
  local admin_server
  local node_name
  local node_ip
  local node_version
  local cm_config
  local cm_version
  local cm_endpoint
  local cm_pod_cidr
  local cm_service_cidr

  host_name=$(hostname | tr '[:upper:]' '[:lower:]')
  expected_endpoint="${CONTROL_PLANE_ENDPOINT:-${IPADDR}}"
  case "${expected_endpoint}" in
    *:*) ;;
    *) expected_endpoint="${expected_endpoint}:6443" ;;
  esac
  expected_server="https://${expected_endpoint}"
  expected_version="v${KUBERNETES_VERSION}"

  admin_server=$(awk '/^[[:space:]]*server:/ {print $2; exit}' "${admin_conf}")
  if [ "${admin_server}" != "${expected_server}" ]; then
    clog error "existing admin.conf points at ${admin_server:-unknown}, expected ${expected_server}; refusing to take over another cluster's control plane"
    return 1
  fi

  if [ ! -f "${manifests_dir}/kube-apiserver.yaml" ]; then
    clog error "admin.conf exists but ${manifests_dir}/kube-apiserver.yaml does not; refusing to treat a remote or partial cluster as this host's control plane"
    return 1
  fi

  node_name=$(kubectl --kubeconfig="${admin_conf}" get node "${host_name}" -o jsonpath='{.metadata.name}' 2> /dev/null)
  if [ "${node_name}" != "${host_name}" ]; then
    clog error "the existing API has no node named ${host_name}; refusing to reuse another cluster"
    return 1
  fi

  node_ip=$(kubectl --kubeconfig="${admin_conf}" get node "${host_name}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2> /dev/null)
  if [ "${node_ip}" != "${IPADDR}" ]; then
    clog error "node ${host_name} reports InternalIP ${node_ip:-unknown}, expected ${IPADDR}; refusing to reuse a control plane for another address"
    return 1
  fi

  node_version=$(kubectl --kubeconfig="${admin_conf}" get node "${host_name}" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2> /dev/null)
  if [ "${node_version}" != "${expected_version}" ]; then
    clog error "node ${host_name} reports kubelet ${node_version:-unknown}, expected ${expected_version}; refusing to mix Kubernetes versions"
    return 1
  fi

  cm_config=$(kubectl --kubeconfig="${admin_conf}" -n kube-system get configmap kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' 2> /dev/null)
  if [ -z "${cm_config}" ]; then
    clog error "the existing cluster has no kubeadm-config ClusterConfiguration; refusing to guess the configuration"
    return 1
  fi

  cm_version=$(printf '%s\n' "${cm_config}" | awk '$1 == "kubernetesVersion:" {print $2; exit}')
  if [ "${cm_version}" != "${expected_version}" ] && [ "${cm_version}" != "${KUBERNETES_VERSION}" ]; then
    clog error "kubeadm-config kubernetesVersion is ${cm_version:-unknown}, expected ${expected_version}; refusing to mix cluster installations"
    return 1
  fi

  cm_endpoint=$(printf '%s\n' "${cm_config}" | awk '$1 == "controlPlaneEndpoint:" {print $2; exit}')
  if [ "${cm_endpoint}" != "${expected_endpoint}" ]; then
    clog error "kubeadm-config controlPlaneEndpoint is ${cm_endpoint:-unknown}, expected ${expected_endpoint}; refusing to reuse a different control plane"
    return 1
  fi

  cm_pod_cidr=$(printf '%s\n' "${cm_config}" | awk '$1 == "podSubnet:" {print $2; exit}')
  cm_service_cidr=$(printf '%s\n' "${cm_config}" | awk '$1 == "serviceSubnet:" {print $2; exit}')
  if [ "${cm_pod_cidr}" != "${POD_CIDR}" ] || [ "${cm_service_cidr}" != "${SERVICE_CIDR}" ]; then
    clog error "kubeadm-config networks are pod ${cm_pod_cidr:-unknown}/service ${cm_service_cidr:-unknown}, expected ${POD_CIDR}/${SERVICE_CIDR}; refusing to reuse a cluster with different networks"
    return 1
  fi

  clog info "existing control plane matches host ${host_name}, address ${IPADDR}, endpoint ${expected_endpoint}, version ${expected_version} and cluster networks"
  return 0
}

function Install_Kubernetes_Master (){
  clog info "init kubernetes, version: ${KUBERNETES_VERSION}"

  # Retrying an entry after a failure must not run kubeadm init again: kubeadm
  # refuses an existing control plane. admin.conf alone is not evidence that the
  # API is this host's control plane; wait for it to answer, then verify node
  # identity, address, version and the kubeadm configuration. Any mismatch or an
  # API that never answers stops the install instead of initializing over it.
  local existing=false
  local reachable=false
  local tries=0
  if [ -f /etc/kubernetes/admin.conf ]; then
    while [ "${tries}" -lt 30 ]; do
      if kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes > /dev/null 2>&1; then
        reachable=true
        break
      fi
      sleep 2
      tries=$((tries + 1))
    done
    if [ "${reachable}" != "true" ]; then
      clog error "admin.conf exists but the API server at $(awk '/^[[:space:]]*server:/ {print $2; exit}' /etc/kubernetes/admin.conf) is not answering after 60 seconds; refusing to run kubeadm init again"
      exit 1
    fi
    if ! check_existing_control_plane /etc/kubernetes/admin.conf /etc/kubernetes/manifests; then
      exit 1
    fi
    existing=true
  elif [ -f /etc/kubernetes/manifests/kube-apiserver.yaml ]; then
    clog error "control plane manifests exist under /etc/kubernetes/manifests but there is no admin.conf; refusing to initialize over a partial or foreign installation"
    exit 1
  fi

  if [ "${existing}" = "true" ]; then
    clog warn "this host's control plane is already initialized and matches; skipping kubeadm init"
  else
    mv /etc/cube/kubeadm/init.config /etc/cube/kubeadm/old.config
    kubeadm config migrate --old-config /etc/cube/kubeadm/old.config --new-config /etc/cube/kubeadm/init.config
    if [ ${NODE_MODE} = "master" ];then
      kubeadm init --config=/etc/cube/kubeadm/init.config
    elif [ ${NODE_MODE} = "control-plane-master" ];then
      kubeadm init --config=/etc/cube/kubeadm/init.config --upload-certs
    fi
  fi

  mkdir -p ${HOME}/.kube
  stage_kubeconfig /etc/kubernetes/admin.conf "${HOME}/.kube/config"

  clog debug "installing cni ${CNI}"
  # Two sources feed this path. The repository curates calico manifests up to 1.26
  # (`cni/calico/v<version>/`); 1.27 and later take the upstream manifest at build
  # time, from the version `images/k8s/v<version>/images.list` names. Whichever built
  # this bundle, the manifest has to be here — and saying so is better than letting
  # kubectl report a path it cannot open.
  local manifest
  if ! manifest=$(cni_manifest_path); then
    clog error "no ${CNI} manifest for ${RELEASE} under /etc/kubecube/manifests/cni/${CNI}/${RELEASE}: the repository curates them up to 1.26 and later versions come from the upstream manifest the builder fetches, so this bundle was built without one"
    exit 1
  fi
  k8s_calico_prepare_manifest "$manifest"
  kubectl apply -f "${manifest}" > /dev/null
  if [[ $CNI == calico ]]; then
    kubectl -n kube-system rollout status daemonset/calico-node --timeout=10m
  fi

  sleep 7 >/dev/null
  clog debug "inspect node"
  kubectl get node

  sleep 7 >/dev/null
  clog debug "inspect pod"
  kubectl get pod --all-namespaces

  sleep 7 >/dev/null
  clog debug "inspect service"
  kubectl get svc --all-namespaces

  clog info "kubernetes ${KUBERNETES_VERSION} deploy completed"
}

function Install_Kubernetes_Node (){
  clog info "init kubernetes, version：${KUBERNETES_VERSION}"

  if [ ! -z ${ACCESS_PASSWORD} ]; then
    clog info "access master node use password"
    # A blank worker has no known_hosts entry for the master, so every one of
    # these calls needs an explicit host-key policy: without it ssh asks
    # "Are you sure you want to continue connecting?" on stdin, and sshpass
    # hands that prompt the password, leaving the node join waiting forever.
    TOKEN=$(sshpass -p "${ACCESS_PASSWORD}" ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -p ${SSH_PORT} ${SSH_USER}@${MASTER_IP} "kubeadm token create --ttl=10m")
    Hash=$(sshpass -p "${ACCESS_PASSWORD}" ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -p ${SSH_PORT} ${SSH_USER}@${MASTER_IP} "openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl rsa -pubin -outform der 2>/dev/null | openssl dgst -sha256 -hex | sed 's/^.* //'")
    if [ ! -z ${CONTROL_PLANE_ENDPOINT} ]; then
        CertificateKey=$(sshpass -p "${ACCESS_PASSWORD}" ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -p ${SSH_PORT} ${SSH_USER}@${MASTER_IP} "kubeadm init phase upload-certs --upload-certs | awk 'END {print}'")
    fi
  elif [ ! -z ${ACCESS_PRIVATE_KEY_PATH} ]; then
    clog info "access master node use private key"
    TOKEN=$(ssh -i ${ACCESS_PRIVATE_KEY_PATH} -o "StrictHostKeyChecking no" ${SSH_USER}@${MASTER_IP} -p ${SSH_PORT} "kubeadm token create --ttl=10m")
    Hash=$(ssh -i ${ACCESS_PRIVATE_KEY_PATH} -o "StrictHostKeyChecking no" ${SSH_USER}@${MASTER_IP} -p ${SSH_PORT} "openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl rsa -pubin -outform der 2>/dev/null | openssl dgst -sha256 -hex | sed 's/^.* //'")
    if [ ! -z ${CONTROL_PLANE_ENDPOINT} ]; then
        CertificateKey=$(ssh -i ${ACCESS_PRIVATE_KEY_PATH} ${SSH_USER}@${MASTER_IP} -p ${SSH_PORT} "kubeadm init phase upload-certs --upload-certs | awk 'END {print}'")
    fi
  else
    clog error "ACCESS_PASSWORD or ACCESS_PRIVATE_KEY_PATH must be specified"
  fi

  nodename=$(hostname | tr 'A-Z' 'a-z')

  if [ ${NODE_MODE} = "node-join-control-plane" ]; then
    clog info "node join control plane as master"
    kubeadm join ${MASTER_IP}:6443 --token ${TOKEN} --discovery-token-ca-cert-hash sha256:${Hash} --control-plane --certificate-key ${CertificateKey}
    mkdir -p ${HOME}/.kube
    stage_kubeconfig /etc/kubernetes/admin.conf "${HOME}/.kube/config"
  elif [ ${NODE_MODE} = "node-join-master" ]; then
    clog info "node join cluster as worker"
    kubeadm join ${MASTER_IP}:6443 --token ${TOKEN} --discovery-token-ca-cert-hash sha256:${Hash}
    if [ ! -z ${ACCESS_PASSWORD} ]; then
      sshpass -p "${ACCESS_PASSWORD}" ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -p ${SSH_PORT} ${SSH_USER}@${MASTER_IP} "kubectl label nodes $nodename node-role.kubernetes.io/node="
    else
      ssh -i ${ACCESS_PRIVATE_KEY_PATH} -o "StrictHostKeyChecking no" ${SSH_USER}@${MASTER_IP} -p ${SSH_PORT} "kubectl label nodes $nodename node-role.kubernetes.io/node="
    fi
      mkdir -p ${HOME}/.kube
      stage_kubeconfig /etc/kubernetes/kubelet.conf "${HOME}/.kube/config"
  fi
}

function Main() {
  mkdir -p /etc/kubecube/down
  mkdir -p /etc/kubecube/bin

  if [[ ${CONTAINER_RUNTIME} = "containerd" ]]; then
    containerd_installed
    containerd_configuration
  elif [[ ${CONTAINER_RUNTIME} = "docker" ]]; then
    docker_bin_get
    install_docker
  else
    clog error "container_runtime error, only support docker and containerd now!"
    exit 1
  fi

  k8s_bin_get
  images_download

  if [[ ${PRE_DOWNLOAD} = "true" ]]; then
    exit 0
  fi

  preparation
  make_cluster_configuration

  clog info "installing node MODE: ${NODE_MODE}"

  if [ "${NODE_MODE}" = "master" ] || [ "${NODE_MODE}" = "control-plane-master" ];then
    Install_Kubernetes_Master
  elif [ "${NODE_MODE}" = "node-join-control-plane" ] || [ "${NODE_MODE}" = "node-join-master" ]; then
    Install_Kubernetes_Node
  fi
}

Main
