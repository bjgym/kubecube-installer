#!/usr/bin/env bash

source /etc/kubecube/manifests/utils.sh
source /etc/kubecube/manifests/install.conf
source /etc/kubecube/manifests/install-plan.sh || exit 1
CUSTOMIZE=false
install_plan || exit $?
if [[ -f /etc/kubecube/manifests/release-1.1.42.yaml ]]; then
  source /etc/kubecube/manifests/release.sh || exit 2
  check_release /etc/kubecube/kubecube-chart /etc/kubecube/manifests/release-1.1.42.yaml || exit 2
fi

system_info

# params_process do params check of install.conf
function params_process() {
  # check NODE_MODE
  if [ -z ${NODE_MODE} ]
  then
    clog error "NODE_MODE can not be empty!"
    exit 1
  else
    NODE_MODE_LEGAL="false"
    for v in "control-plane-master" "master" "node-join-control-plane" "node-join-master"
    do
      if [ ${NODE_MODE} = $v ];then
        NODE_MODE_LEGAL="true"
        break
      fi
    done
    if [ ${NODE_MODE_LEGAL} = "false" ]; then
      clog error "NODE_MODE illegal! must be one of:control-plane-master,master,node-join-control-plane,node-join-master"
      exit 1
    fi
  fi

  # check CNI
  if [ -z ${CNI} ]; then
      clog error "CNI can not be empty"
      exit 1
  fi

  # check KUBERNETES_DISTRO. A configuration written before the k0s provider
  # existed has no such key, and that configuration means kubeadm.
  if [ -z ${KUBERNETES_DISTRO} ]; then
    KUBERNETES_DISTRO="kubeadm"
  fi
  case "${KUBERNETES_DISTRO}" in
    kubeadm | k0s) ;;
    *)
      clog error "KUBERNETES_DISTRO illegal! must be one of:kubeadm,k0s"
      exit 1
      ;;
  esac

  # check MASTER_IP
  if [ -z ${MASTER_IP} ]; then
    if [ ${NODE_MODE} = "master" ]; then
      MASTER_IP=$(hostname -I |awk '{print $1}')
    else
      clog error "MASTER_IP can not be empty!"
      exit 1
    fi
  fi

  # check ZONE
  if [ -z ${ZONE} ]; then
    ZONE="ch"
  fi

  if [ ! -z ${KUBERNETES_BIND_ADDRESS} ]; then
    IPADDR=${KUBERNETES_BIND_ADDRESS}
  fi
}

params_process

# install k8s or not
if [[ ${INSTALL_KUBERNETES} = "true" ]]; then
  # the distribution owns everything below the API server: which binaries, which
  # container runtime, and which CNI it can install itself.
  case "${KUBERNETES_DISTRO}" in
    kubeadm) k8s_provider="install_k8s.sh" ;;
    k0s) k8s_provider="install_k0s.sh" ;;
  esac

  clog info "installing kubernetes with ${KUBERNETES_DISTRO}"
  /bin/bash /etc/kubecube/manifests/${k8s_provider}
  if [ "$?" -ne 0 ]; then
    clog error "install kubernetes failed"
      exit 1
  fi

  if [[ ${PRE_DOWNLOAD} = "true" ]]; then
    clog info "Download complete. No platform has been deployed."
    exit 0
  fi
fi

if [[ ${INSTALL_KUBECUBE_PIVOT} = "true" ]]; then
# download helm to install kubecube helm chart
  helm_download || exit 1
  /bin/bash /etc/kubecube/manifests/install_kubecube.sh || exit $?
fi

# A member is the other half of onboarding: the same chart, with the pivot's own
# components off, registering itself with a pivot that is already running.
if [[ ${INSTALL_KUBECUBE_MEMBER} = "true" ]]; then
  helm_download || exit 1
  clog info "installing the member side, registering with ${PIVOT_CUBE_HOST}"
  /bin/bash /etc/kubecube/manifests/install_member.sh || exit $?
fi
