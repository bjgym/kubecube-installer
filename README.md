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

`AGENTENV_CLOUD_IDE_ENABLE` (default `"true"`) is rendered as
`agentenv.cloudIDE.enabled`, and `install_kubecube.sh` resolves
`global.images.agentenvIdeVscode` from `KUBECUBE_AGENTENV_TAG` (falling back to
`KUBECUBE_IMAGE_TAG`) so offline bundles use the image they staged.
`build-offline-bundle.sh` includes `agentenv-ide-vscode` with the other AgentEnv
component images when `AGENTENV_ENABLE="true"` and records
`AGENTENV_CLOUD_IDE_ENABLE` and `AGENTENV_CLOUD_IDE_REQUIRE_PRESETS` in the
bundle's `install.conf`.

When an offline bundle has `AGENTENV_ENABLE="true"` and the cloud IDE is enabled,
`install-plan.sh` preflight requires an `agentenv-ide-vscode` entry in
`bundle.images`, exiting `2` with `Missing agentenv-ide-vscode image. Rebuild the
bundle with it or set AGENTENV_CLOUD_IDE_ENABLE=false.` when it is absent. With
`OFFLINE="true"` and `AGENTENV_TOOL_SOURCE_MODE="offline"`, the same preflight
checks the bundle's offline `ide-presets` payload: `tools/ide-presets.json`,
`tools/ide-presets/` (non-empty per-language payloads), or an `ide-presets`
entry in `tools/manifest.json` or `bundle.tools`. Setting
`AGENTENV_CLOUD_IDE_REQUIRE_PRESETS="true"` requires the payload and all four
languages (`go`, `java`, `python`, `node`), failing with exit `2` and naming each
missing language. The default `"false"` allows an absent payload but still
validates a present one, so an empty, corrupt or incomplete `ide-presets` entry
blocks the install instead of failing later. Run
`bash hack/verify-agentenv-cloud-ide-bundle.sh` to check these preflight paths
and the rendered cloud IDE switch without a cluster.

The monitoring addon's Alertmanager secret hook uses a kubectl-tools image whose
architecture must match the node. `install_kubecube.sh` renders
`global.images.kubectlTools` from `KUBECUBE_KUBECTL_TOOLS_IMAGE` (a full
reference) or `KUBECUBE_KUBECTL_TOOLS_REGISTRY`, `KUBECUBE_KUBECTL_TOOLS_PROJECT`
and `KUBECUBE_KUBECTL_TOOLS_TAG`. With none set, an amd64 install uses the
published `docker.io/kubecube/kubectl-tools:1.21.0`; an arm64 offline install
uses the bundle's image registry/project and `bundle.env` image tag, so the
bundle's arm64 image is what the hook pulls.

## Quick start

Run from the complete installer checkout as root on the target Linux host.
Review the trusted Bash configuration before running either command. The
existing `/etc/kubecube/manifests/install.conf` takes precedence on a rerun.
The default role installs the pivot. Set both role switches to false for
a Kubernetes-only host. Never enable both switches.

### Check the workspace release

The current installer can take the chart directly from the sibling repository.
From the installer checkout run the read-only release check first. It compares
the exact chart metadata and all 28 component tags in [the release mapping](release-1.1.42.yaml)
with `values.yaml` and the pre-pull inventory `images.list`. A missing mapping
or version mismatch stops before staging. The check prints the export line.
Only a local chart staged through `KUBECUBE_LOCAL_CHART` activates this mapping.
Without its `.workspace-release` marker the installer uses the supplied tags.
Offline bundles always take their tags from `bundle.env`.

```bash
bash ./entry.sh --check-release
export KUBECUBE_LOCAL_CHART="$PWD/../kubecube-chart" KUBECUBE_VERSION=1.1.42 KUBECUBE_IMAGE_TAG=v1.8.3
bash ./entry.sh --check
# After checking reachability of the registry and all enabled images:
bash ./entry.sh
```

| Source | Installer | Chart version | appVersion | Cube | Warden and init |
| --- | --- | --- | --- | --- | --- |
| Workspace | This checkout | 1.1.42 | 1.8.2 | `cube:v1.8.3` | `warden:v1.8.2`, `warden-init:v1.8.2` |
| Offline builder | Same checkout | Copied from the supplied chart | From that chart | `kubecube:$IMAGE_TAG` | `warden:$IMAGE_TAG`, init from `bundle.env` |

The [Cube v1.8.3 release](https://github.com/kubecube-io/KubeCube/releases/tag/v1.8.3)
and [v1.8.2 release](https://github.com/kubecube-io/KubeCube/releases/tag/v1.8.2)
identify upstream revisions. The workspace mapping comes from the checked-out
Chart. It is applied last for both pivot and member Helm commands. The registry
must contain those exact references. The offline check does not test registry
availability. The offline builder's default source label
[v1.9.2](https://github.com/kubecube-io/KubeCube/releases/tag/v1.9.2) does not
identify the chart or an online image. Run `bash hack/test-release.sh` to check
the mapping against the sibling chart with Helm.

For a separate published archive, leave `KUBECUBE_LOCAL_CHART` unset and set
`INSTALLER_VERSION`, `KUBECUBE_VERSION` and `KUBECUBE_IMAGE_TAG` from that
distribution. The historical `v1.3` installer and `v1.8` chart URLs alone do
not establish a compatible image set. Local scripts in this checkout override
the corresponding archive scripts.
The offline builder uses `IMAGE_TAG` (default `KUBECUBE_VERSION-BUILD_DATE-ARCH`)
and writes that value into the bundle. `--check` prints the effective role,
network and paths without staging or downloading. `CUSTOMIZE=true bash
./entry.sh` **writes files** and pauses for editing before `bash install.sh`.

For multi-NIC hosts set `KUBERNETES_BIND_ADDRESS` to the desired node IP.
Use disjoint Pod and Service CIDRs outside the host networks.
For kubeadm joins set `MASTER_IP`, `SSH_USER`, `SSH_PORT` and either
`ACCESS_PASSWORD` or a readable `ACCESS_PRIVATE_KEY_PATH`. With kubeadm,
`PRE_DOWNLOAD=true bash entry.sh` installs the container runtime and
stages Kubernetes binaries and images, then exits before initializing
or joining a cluster. k0s and platform-only runs reject `PRE_DOWNLOAD`.
Use `bash entry.sh --check` to preview without changing the host.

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
bash /opt/kubecube-offline/entry.sh --check
bash /opt/kubecube-offline/entry.sh
```

The bundle records what it carries in `bundle.env` (image tag, k0s version,
Cilium version, CNI) and the checksum of every file in `bundle.manifest`; the
installer verifies the files it installs against that manifest.

The root `install.conf` wins over `manifests/install.conf`. Check
`bundle.images` for included references and unavailable optional images,
especially both ingress images. Rebuild the bundle with missing images
or disable the corresponding feature before installing. Older bundles
without this inventory need a manual image check.

Use `bash prepare-build-host.sh --check` before installing build dependencies.
`DRY_RUN=true sh build.sh audit` previews the default local linux/amd64
build. Set `PUSH=true` explicitly for publication and select `PLATFORMS`.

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

When `NETMGMT_ENABLE="true"`, the pivot installer checks the running cluster
on every install or upgrade. With `NETMGMT_POLICY_PROFILE="auto"` (the default),
the `calico-node` or `cilium` DaemonSet in `kube-system` selects `calico` or
`cilium` respectively, even if the bundle's `CNI` setting differs. Kube-router,
mixed or unrecognized installations, and failed lookups select `readonly`.
An explicit `calico`, `cilium`, `cilium-1.16-standard` or `readonly` bypasses
detection. The installer writes the resolved value to `netmgmt.policyProfile`.
This setting does not change the cluster network plugin. Run
`bash hack/verify-netmgmt-profile.sh` with Helm and the sibling chart to test
the generated Deployment without a cluster.

#### Calico node addresses

The kubeadm installer prepares the staged Calico manifest before applying it,
including on a retry against an existing control plane. Calico 3.22 and later
use `IP_AUTODETECTION_METHOD=kubernetes-internal-ip`. Older images receive
`IP` from the Pod's `status.hostIP` through the Downward API. Both approaches
use the node's address even when another interface such as a container bridge
appears first. Keep any intentional site-specific selector in the source
manifest. A manual edit to the live DaemonSet alone can be lost on reapply.

For k0s with Calico the installer sets `spec.network.calico.ipAutodetectionMethod`
in `/etc/k0s/k0s.yaml`. Rerunning the provider on an existing single-node
installation upgrades the previous installer-generated configuration in place.
This change restarts the controller once and can briefly interrupt the API.
If the configuration differs, the installer stops before replacing it.
Platform-only upgrades (`INSTALL_KUBERNETES=false`) leave the CNI untouched.

Run `bash hack/verify-calico-node-ip.sh` to check manifest rendering and
upgrade handling without a cluster.

### Joining a cluster to a pivot

`INSTALL_KUBECUBE_PIVOT="true"` installs a pivot. A cluster that should be
*managed* by one installs the member side instead:

```bash
INSTALL_KUBECUBE_PIVOT="false"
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

A member exit status of 3 indicates local readiness with unconfirmed
registration or credential handover. Check the named Cluster on the pivot
and its patch permissions, then rerun `install_member.sh` from the staged
manifests directory. Inspect the warden rollout separately on the member.

## Uninstall

Use the `cleanup.sh` from this checkout. Older copies can delete
`/etc/kubecube` even on invalid input. Check the host, the active Kubernetes
context and your backups before choosing a target. Runtime and k8s targets start immediately.
For `kubecube` and `all` leave `CONFIRM_CLUSTER_CLEANUP` unset to inventory
the current context and the scope of cluster-wide deletion (exit 2).
Set `INSTALL_NAMESPACE` and `RELEASE_NAME` for custom releases. Verify the
printed namespaces, CRDs and Cluster count against your backups before
setting `CONFIRM_CLUSTER_CLEANUP` to the reviewed context and repeating
the command. On a k0s node use the k0s stop/reset workflow separately.

```bash
bash ./cleanup.sh --help
```

Pass exactly one target to `bash ./cleanup.sh`.

| Target | Scope |
|---|---|
| `kubecube` | Platform release in `kubecube-system`, platform namespaces, Cluster objects, webhooks and platform CRDs |
| `k8s` | kubeadm reset, Kubernetes data and binaries, kubelet and network cleanup. This does not reset k0s. |
| `docker` | Docker service, data, binaries and cri-dockerd |
| `containerd` | containerd service, tools, configuration and CNI files |
| `all` | All four operations above, then deletion of `/etc/kubecube` |

The four individual targets preserve `/etc/kubecube` for subsequent operations.
`-h` and `--help` alone exit with status 0. Missing, empty, extra or unknown
arguments exit with status 2. Neither help nor invalid input starts an uninstall.

Run `bash hack/test-cleanup.sh` to check argument handling and target selection
with a temporary configuration and command stubs. It requires no cluster or root access.
