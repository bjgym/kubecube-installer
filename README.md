# KubeCube-Installer

KubeCube installer is here for install kubecube by "all-in-one" way. More details follow [doc](https://www.kubecube.io/docs/installation-guide/).

What the installer ends up running is drawn below:

![architecture](./docs/architecture.png)

The installer prepares the node, installs Kubernetes, pre-pulls the images listed in the chart's `images.list`, and then renders the chart. Which components that install contains is decided by `componentsEnable` in the values it renders, not by the installer itself — so the toggles that matter after an install are `global.componentsEnable.netmgmt`, `global.componentsEnable.agentenv` and `global.componentsEnable.mcp`, all `"false"` unless turned on. When AgentEnv is enabled without explicit legacy AK/SK values it uses the dedicated local `agentenv-orchestrator` identity in `agentenv-workloads`; set `AGENTENV_LOCAL_TENANT` and `AGENTENV_LOCAL_PROJECT` together in `install.conf` to make that workspace a real project space selectable by that tenant/project's users, or leave both empty for an unowned platform workspace selectable only by platform administrators. The installer never writes credentials into `install.conf`.

`MCP_ENABLE` (default `"false"`) is the explicit switch for the resource MCP
component: `install_kubecube.sh` renders it as `global.componentsEnable.mcp`,
and the offline bundle records it in its `install.conf` (set the same value as
`BUNDLE_MCP_ENABLE` on the build host to choose it per bundle). The `mcp` image
is carried even while the switch is off. The switch changes only that component,
leaving `/mcp` session-token authentication and `/mcp/platform` platform
authorization unchanged; the installer still waits with
`helm upgrade --install --wait`.

When AgentEnv is enabled in local mode, `AGENTENV_LOCAL_NAMESPACE_POOL` (comma
separated, default `agentenv-isolated-0,agentenv-isolated-1`) names the
exclusive namespaces a local `dedicated_ns` or AI working environment can land
in. The installer renders that list into `agentenv.local.namespacePool` and
passes the same names to the backend as `AGENTENV_LOCAL_NAMESPACE_POOL`; the
chart pre-provisions each one with its own namespaced RoleBinding, quota, limit
range and isolation policy. Users never choose one of these namespaces, and no
tenant/project membership grants access to them. The list is validated before
anything is applied — a duplicate name, an empty entry, the shared
`agentenv-workloads` workspace and a name the API server would reject all stop
the install with a message naming the setting — and the rendered output is
checked for every configured namespace after the dry-run render.
`hack/verify-agentenv-pool.sh` verifies that path offline.

`AGENTENV_POOL_PROXY_SOURCE_CIDRS` names the control-plane addresses the
kube-apiserver Pod Proxy connects from. It is **not** the node's `InternalIP` on
every cluster: measured on a Calico IPIP pivot, the apiserver is `hostNetwork`
on the master's `172.20.0.37`, but a request to a Pod on another node is routed
through `tunl0` with source `10.244.47.0/32`, so a policy naming the node IP
blocks the proxy and the environment's seed never runs. The installer therefore
asks the kernel (`ip route get`) on the control-plane node which source it would
pick, falling back to the node's `InternalIP` only when no tunnel is in play,
and an explicit `AGENTENV_POOL_PROXY_SOURCE_CIDRS` still overrides both. A pooled environment's per-environment
policy admits envd (18080) and noVNC (6080) only from those addresses, because
the apiserver runs with `hostNetwork` and no namespace or pod selector can name
it. Leave it empty and the installer reads every control-plane node's `InternalIP`
from the cluster it just built and passes `/32` entries on; set it explicitly when
the apiserver is reached through a different address. If neither yields an
address the chart renders no source at all and the envd port stays closed, so a
misconfiguration fails visibly at seed rather than silently opening the tenant
boundary. No cluster network is hardcoded, and a deployment without the pool
renders the variable nowhere. See the [chart README](https://github.com/kubecube-io/kubecube-chart) for what each key adds. The platform is installed with `helm upgrade --install`, so a rerun converges and `helm rollback` has the earlier revisions.

The monitoring addon's Alertmanager secret hook uses a kubectl-tools image whose
architecture must match the node. `install_kubecube.sh` renders
`global.images.kubectlTools` from `KUBECUBE_KUBECTL_TOOLS_IMAGE` (a full
reference) or `KUBECUBE_KUBECTL_TOOLS_REGISTRY`, `KUBECUBE_KUBECTL_TOOLS_PROJECT`
and `KUBECUBE_KUBECTL_TOOLS_TAG`. With none set, an amd64 install uses the
published `docker.io/kubecube/kubectl-tools:1.21.0`; an arm64 offline install
uses the bundle's image registry/project and `bundle.env` image tag, so the
bundle's arm64 image is what the hook pulls.

## Quick start

set version

```bash
export KUBECUBE_VERSION=v1.8
```

### All in one install

```bash
curl -fsSL https://kubecube.nos-eastchina1.126.net/kubecube-installer/release/v1.3/entry.sh | bash
```

### Custom install

```bash
export CUSTOMIZE="true";curl -fsSL https://kubecube.nos-eastchina1.126.net/kubecube-installer/release/v1.3/entry.sh | bash
```

### Metrics on k0s

By default k0s owns metrics-server. For a new pivot with
`METRIC_SERVER_ENABLE="true"`, set `K0S_HELM_METRICS_SERVER="true"` in the
bundle's `install.conf` before running `entry.sh`. The controller then skips
its built-in metrics-server and Helm installs the subchart. Keep the setting
unchanged on existing clusters to avoid conflicting ownership. A cluster-only
installation retains the built-in provider.

### Offline install

The offline path carries everything the install needs, so the target machine
never has to reach a registry or a download host.

Build the bundle on a machine that has network access, docker and Go:

```bash
WORKSPACE=/root/kubecube-src ./build-offline-bundle.sh
```

It writes `/opt/kubecube-offline`, which contains the k0s binary, every image,
the platform and Cilium charts, helm and kubectl, and the installer scripts.
Then, on the target machine, one command:

```bash
bash /opt/kubecube-offline/entry.sh
```

The bundle records what it carries in `bundle.env` (image tag, k0s version,
Cilium version, CNI) and the checksum of every file in `bundle.manifest`; the
installer verifies the files it installs against that manifest.

Ingress is optional and is not shipped: the bundle carries no ingress-controller
image, so an install comes up without one (`INGRESS_CONTROLLER_ENABLE="false"`).
Set it to `true` on a cluster where you have brought the controller and its
certgen images yourself; the installer warns when the bundle cannot supply them.

To return a build host to "blank machine plus bundle" before an acceptance run:

```bash
./cleanup-blank.sh          # dry run
./cleanup-blank.sh --yes    # do it
```

### Verifying an install

`hack/` holds the acceptance scripts that check a finished install (offline k0s
and kubeadm, a staged bundle, pivot/member onboarding and the member
credential), plus the egress blocker the offline checks use. See
[hack/README.md](hack/README.md) for what each one proves and what it needs.

### Choosing the distribution and the CNI

`install.conf` decides both. The defaults are k0s and Cilium.

| `KUBERNETES_DISTRO` | `CNI` | Notes |
|---|---|---|
| `k0s` | `cilium` (default) | k0s installs no CNI (`provider: custom`) and the installer installs the Cilium chart |
| `k0s` | `calico` | k0s installs calico from its own images |
| `k0s` | `kuberouter` | k0s' bundled CNI, the one that needs no extra images |
| `kubeadm` | `calico` | the original path, unchanged |

Two versions move together: Cilium 1.16 is the last Cilium line that supports
Kubernetes 1.28, and k0s 1.28 is the last k0s line whose control-plane taint key
is still `master`. Raise Kubernetes and Cilium together, never alone.

### Joining a cluster to a pivot

`INSTALL_KUBECUBE_PIVOT="true"` installs a pivot. A cluster that should be
*managed* by one installs the member side instead:

```bash
INSTALL_KUBECUBE_MEMBER="true"
PIVOT_CUBE_HOST="<pivotIP>:30443"
PIVOT_KUBECONFIG="/root/.kube/config"          # a kubeconfig for the pivot
MEMBER_KUBECONFIG="/etc/kubernetes/admin.conf" # this cluster's kubeconfig
MEMBER_CLUSTER_NAME=""                         # empty means the hostname
```

It renders the same chart with `componentsEnable.kubecube="false"`, which is what
makes it a member: the warden dials the pivot instead of an in-cluster service,
and registers itself (`wardenRegisterModeEnable` is on by default), so nothing is
pushed into the member from the pivot.

## Clean UP

```bash
curl -o cleanup.sh https://kubecube.nos-eastchina1.126.net/hack/cleanup.sh
```

```bash
# params can be: 'kubecube','k8s','docker','containerd','all'
/bin/bash cleanup.sh all
```