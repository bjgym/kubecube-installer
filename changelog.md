# v1.4.0

## Feature
- Raise the inotify instance limit to 512 during kubeadm setup on hosts
  with a lower limit. Preserve larger system settings.
- Stage the current installer scripts, chart and member-bootstrap.sh in
  the offline control-plane image for one-time member registration.
- A member-only offline bundle stages the chart and imports the member's
  platform archive during kubeadm setup, without installing a second pivot.
- Add opt-in `K0S_ISOLATE_DNS_SEARCH` for wildcard host search domains and
  `FRONTEND_TEST_TLS` for an isolated test console on HTTPS port 30444. The
  self-signed IP certificate is generated on first install and lasts 30 days.
- Prepare an unbound member ServiceAccount for Helm before issuing its
  token. Install Warden with scoped credentials in a single Helm revision.
  This avoids activating its validation webhook before Warden is ready.
  Propagate Helm errors through the offline entry.
- Support `AGENTENV_LOCAL_TOOL_IMPORT=true` with `AGENTENV_ENABLE=true`
  and `AGENTENV_TOOL_ARCHIVE` on fresh single-node offline installs under
  `/opt/kubecube-offline`. Chart 1.1.49 mounts the verified archive read-only.
  Keep the tools directory in place while the release uses it.
- make the resource MCP component switch explicit through `MCP_ENABLE`
  (default `"false"`): `install_kubecube.sh` renders it as
  `global.componentsEnable.mcp` instead of a hardcoded `"false"`, and
  `build-offline-bundle.sh` carries `BUNDLE_MCP_ENABLE` into the bundle's
  `install.conf` and compares it in repack mode. The `mcp` image remains staged
  while the switch is off; the switch changes no authentication mode and the
  existing `helm upgrade --install --wait` remains the readiness gate.
- carry the AgentEnv companion Cloud IDE through the offline installer:
  `AGENTENV_CLOUD_IDE_ENABLE` (default `"true"`) renders as
  `agentenv.cloudIDE.enabled`, and `install_kubecube.sh` resolves
  `global.images.agentenvIdeVscode` together with the other AgentEnv images.
  `build-offline-bundle.sh` stages `agentenv-ide-vscode` with the AgentEnv image
  set when `AGENTENV_ENABLE="true"` and carries the cloud IDE settings into the
  bundle configuration. `install-plan.sh` preflight requires the
  `agentenv-ide-vscode` entry in `bundle.images` when AgentEnv and the cloud IDE
  are enabled, and rejects a missing, empty, corrupt or incomplete offline
  `ide-presets` payload when present; `AGENTENV_CLOUD_IDE_REQUIRE_PRESETS="true"`
  makes the four-language (`go`, `java`, `python`, `node`) preset payload
  mandatory. `hack/verify-agentenv-cloud-ide-bundle.sh` verifies the preflight
  cases without a cluster.
- allow a new k0s pivot to install metrics-server with the Helm release via
  `K0S_HELM_METRICS_SERVER`, preserving the built-in provider by default.
- render the monitoring Alertmanager secret-hook image for the target
  architecture through `global.images.kubectlTools`: an amd64 install keeps the
  published `docker.io/kubecube/kubectl-tools:1.21.0`, while an arm64 offline
  install defaults to the bundle's registry/project and image tag (for example
  `docker-hub.gitee.work/gitee-test/kubectl-tools:v1.9.2-20261226-arm64`).
  `KUBECUBE_KUBECTL_TOOLS_IMAGE`, or the registry/project/tag settings, override
  any part explicitly; the chart splits the reference into the addon's
  repository and tag.
- carry the AgentEnv exclusive namespace pool in the one-click flow:
  `AGENTENV_LOCAL_NAMESPACE_POOL` (comma-separated, default
  `agentenv-isolated-0,agentenv-isolated-1`) is rendered into
  `agentenv.local.namespacePool`, so an install pre-provisions each namespace
  with its own namespaced RoleBinding, quota, limit range and isolation policy
  and hands the backend the same names as `AGENTENV_LOCAL_NAMESPACE_POOL`. The
  installer validates the list before rendering — a duplicate name, an empty
  entry, the shared `agentenv-workloads` workspace or an illegal DNS name stops
  the install in the first second with a message naming the setting, instead of
  failing at the first environment create after a fifteen-minute install — and
  then checks the rendered output really carries every configured namespace
  (see `check_chart_provisions_agentenv_pool`). `build-offline-bundle.sh`
  writes the pool into the bundle's `install.conf` and `repack` mode refuses to
  repack over a bundle built with a different one, so the value a bundle
  installs with is visible before the target is touched. `hack/verify-agentenv-pool.sh`
  proves the format translation, the refusals, the rendered pool and the
  absence of a pool outside local mode, offline
- resolve the apiserver Pod Proxy source for the pool: a pooled environment's
  per-environment policy admits envd (18080) and noVNC (6080) only from the
  control-plane addresses the kube-apiserver's `hostNetwork` Pod Proxy connects
  from, because no namespace or pod selector can name it. The installer reads
  every control-plane node's `InternalIP` as `/32` from the cluster it just
  built and renders `agentenv.local.pool.proxySourceCIDRs`, which reaches the
  backend as `AGENTENV_POOL_PROXY_SOURCE_CIDRS`;
  `AGENTENV_POOL_PROXY_SOURCE_CIDRS` in `install.conf` overrides it for an
  apiserver reached through another address, and both travel with the offline
  bundle and are compared in repack mode. An unresolved list renders nothing, so
  the chart keeps envd closed instead of opening it to every source: a failed
  seed is visible, a port-only rule is a silent hole. Nothing is hardcoded, the
  worker nodes are never included, and a deployment without the pool renders no
  variable. Detection does not assume the node IP: on a Calico IPIP pivot the
  apiserver is hostNetwork on the master's node IP but reaches Pods on another
  node through `tunl0` with that tunnel's own source address, so a policy naming
  the node IP blocks the Pod Proxy and the environment's seed never runs. The
  installer asks the kernel (`ip route get`) on the control-plane node which
  source it would pick and falls back to the node's `InternalIP` only when no
  tunnel is in play.
- wire the AgentEnv local identity defaults into the pivot values: render the
  full AgentEnv image set (`agentenvPostgres`, `agentenvCoreDNS`,
  `agentenvGit`, `agentenvSocat`, `pipelineScript`, `pipelineBuilder`,
  `mcpSmoke`) and pass `AGENTENV_LOCAL_TENANT`/`AGENTENV_LOCAL_PROJECT` into
  `agentenv.local.workspace` so `agentenv-workloads` can be a real selectable
  project space (both empty keeps it platform-admin-only; no credentials are
  stored in `install.conf`). Install with `helm upgrade --install` so a rerun
  converges and earlier revisions remain available for rollback
- carry the network-management component in the offline bundle and in the
  rendered values: `build-offline-bundle.sh` builds `cmd/netmgmt` from
  `kubecube-netmgmt/backend` into the bundle's `netmgmt` image and stages it in
  `platform.tar`, writes `KUBECUBE_NETMGMT_TAG`, and
  `install_kubecube.sh` renders `global.images.netmgmt` together with
  `global.componentsEnable.netmgmt` from `NETMGMT_ENABLE`. Enabling the
  component after install no longer needs a registry. The pivot overlay also
  selects the ingress controller's internal `NodePort` Service when ingress is
  enabled, so it does not depend on a cloud load balancer
- carry the MCP server in the offline bundle and in the rendered values:
  `build-offline-bundle.sh` builds `cmd/kubecube-mcp` into the bundle's `mcp`
  image and stages it in `platform.tar`, and `install_kubecube.sh` renders
  `global.images.mcp` together with `global.componentsEnable.mcp="false"`. The
  component is therefore off by default, and turning it on after the install
  needs no registry: the image the switch asks for is already on the target
- carry the Ubuntu agent runtime (`agentenv-runtime-ubuntu`) in the agentenv
  image set and offline bundle; it backs the four built-in Multica runtime
  templates seeded by the agentenv control plane
- install the member side of onboarding: `INSTALL_KUBECUBE_MEMBER="true"` renders
  the same chart with the pivot's own components off and the warden pointing at
  `PIVOT_CUBE_HOST`, so a cluster joins a pivot that is already running. The
  installer had no member path at all before — `install.sh` only ever installed a
  pivot — which left the other half of onboarding to hand-written helm values
- install k0s as well as kubeadm. `KUBERNETES_DISTRO` picks the provider; the
  k0s provider installs a single-node control plane from the bundled binary,
  renders `network.provider` for kuberouter, calico or cilium, and leaves a
  kubeconfig where the chart expects it. k0s carries its own containerd, so no
  external container runtime is installed
- install Cilium by default: `CNI="cilium"`, from the chart pulled as an OCI
  artifact. It runs without kube-proxy (`CILIUM_KUBE_PROXY_REPLACEMENT="true"`
  disables k0s' kube-proxy) and with `ipam.mode=kubernetes`, so Cilium uses the
  per-node podCIDR k0s already allocates instead of its own 10.0.0.0/8 pool,
  which would swallow k0s' service CIDR
- offline install: `build-offline-bundle.sh` produces a bundle carrying the
  distribution binary, every image, the charts and the binaries, and `entry.sh`
  installs from it without touching the network. `cleanup-blank.sh` returns a
  build host to "blank machine plus bundle", so the install can be re-run from a
  state that proves it needed nothing else
- the platform install states what it needs instead of inheriting the chart's
  defaults: the hotplugs are off (they pull several gigabytes this installer
  never stages), only the four components it has images for are on, the image
  tag comes from the bundle, and helm is asked to wait so a failed install fails
- the frontend image is built from the console Dockerfile's `node:24-alpine`
  builder and `nginx:1.27` runtime bases, with plain `docker build` and no
  buildx; node-sass is no longer part of the build
- `images/k0s/<version>/images.list` and its CNI companions hold the images k0s  pulls, next to the existing `images/k8s/<version>/images.list`
- `hack/` carries the acceptance scripts: offline install checks for k0s and for
  kubeadm, a bundle smoke test, the pivot/member onboarding acceptance, the
  scoped-credential acceptance, and the egress blocker they use

## BugFix
- count the platform and warden webhook configurations separately in the
  offline k0s acceptance; the old cluster-wide 7/2 total failed a healthy install
  once the chart grew to 13+6 webhooks and the optional ingress subchart added
  its own admission webhook
- pin every fallback image pull to `linux/arm64` or `linux/amd64` and reject a
  source that resolves to another platform, so an ARM64 bundle cannot carry an
  ingress image the target containerd skips; refuse to export non-target
  architectures, and make the bundle verifier check every image config
- find the ARM64 `warden-dependence` image in the project registry under its
  chart tag when the upstream image has no `linux/arm64` manifest; the builder
  otherwise skipped it and a member lost the image for its install-dependence
  bootstrap
- `build-offline-bundle.sh` defaults `BUNDLE_MINIMAL` and can build a full
  kubeadm bundle that installs the platform. The kubeadm bundle selects its
  bundled containerd instead of the docker tarball it never carried,
  `install_k8s.sh` imports `images/platform.tar` for a pivot, and the builder no
  longer builds or archives k0s-only artifacts (the k0s binary, Cilium chart
  and images, k0s component images) for a kubeadm bundle. With `set -u`, an
  unset `BUNDLE_MINIMAL` aborted the documented build before preflight finished
- `install_k8s.sh` only enables kubelet at preparation. Starting it there
  failed the install before `kubeadm init` because `/var/lib/kubelet/config.yaml`
  does not exist until kubeadm writes it, and under `set -e` the failed
  `systemctl enable --now kubelet` aborted the whole install
- `install_k8s.sh` resolves the staged CNI manifest from its version directory
  and applies that YAML file, instead of testing the directory with `-f`. Every
  curated Calico directory uses `calico.yaml` and the kubeadm builder stages
  later versions under the same name; a full kubeadm bundle therefore survives
  the CNI step it previously stopped at
- retrying `entry.sh` on a host whose control plane is already initialized
  skips `kubeadm init` only after checking that the existing admin.conf points
  at this installer's endpoint, the local kube-apiserver manifest exists, the
  node name, InternalIP and kubelet version match this host and
  `KUBERNETES_VERSION`, and kubeadm-config's version, controlPlaneEndpoint and
  pod/service subnets match `install.conf`. A mismatch, or an API that never
  answers, fails instead of initializing over it
- kubeconfig staging writes `~/.kube/config` with mode 0600 only when it is
  absent and leaves an identical existing file untouched. A different regular
  file, a symlink or a non-regular entry is kept unchanged and the install
  stops with an explicit error; this replaces `cp -i` (which blocked and
  failed on retry) and avoids `cp -f` silently replacing the user's file
- `build-offline-bundle.sh` has a `BUNDLE_REPACK_ONLY=true` entry for
  installer-script-only changes: it verifies the existing bundle and rejects a
  different image tag, arch, version, CNI, runtime or a customized bundle
  config, then replaces only the installer scripts and bundle metadata while
  reusing the images, charts, binaries and offline packages. It never builds,
  saves or pushes images, and it refuses `PUSH_IMAGES=true`
- a rebuilt bundle reuses exact upstream Kubernetes, Calico and pause images
  already on the build host only when the target reference is also a source
  and its Docker platform is `linux/${ARCH}`; platform and retagged business
  images are rebuilt or pulled again. `offline/kubectl` is reused only after
  its version, platform and sha256 match the previous `bundle.manifest` or the
  published checksum, and a retry no longer fails on an already-local exact
  image because a registry request was repeated
- offline kubeadm node join has the tools it needs: the offline package carries
  `sshpass`, `entry.sh` no longer demands host-installed sshpass, conntrack or
  unzip before any offline install (the bundle installs the first two), and the
  password-authenticated ssh calls accept a new master host key instead of
  waiting on the interactive prompt. A worker previously stopped at the
  environment check, and then would have stalled at the host-key question
- an offline host that already has `containerd` but lacks `sshpass` or
  `conntrack` gets the missing packages from the bundle before joining; the
  containerd fast path used to return before installing them, so a worker with
  a pre-existing runtime failed at the password-authenticated join
- an existing Docker installation no longer short-circuits containerd
  preparation: Docker is left in place, containerd remains the runtime
  `install.conf` selects, and the missing offline packages are installed before
  the install continues
- the frontend image builder follows the console's `node:24-alpine` base and
  tries several mirrors for both base images; the previous Node 12 base no
  longer matches the frontend Dockerfile. Chart and hotplugs copies drop macOS
  `._*` and `.DS_Store` metadata before Helm sees them, because a `._*.yaml`
  under `templates/` is parsed as YAML and fails the whole chart render
- with `PUSH_IMAGES=true` the build logs in to the image registry before pulling
  the CloudShell base from it, instead of only at the push step
- scripts documented as commands (`build-offline-bundle.sh`, the cleanup and
  install scripts and the acceptance scripts) are executable in the checkout,
  and `prepare-build-host.sh` parses under the current bash
- stage CoreDNS v1.11.1 from `registry.k8s.io/coredns/coredns` for AgentEnv bundles. The Docker Hub repository has no tag with the leading `v`.
- `member-bootstrap.sh` and `install_member.sh` complete the console's
  one-command registration without a hand-edited `install.conf`. The bootstrap
  takes `--console` plus `--image-registry`, `--image-project` and `--image-tag`
  from the command, writes the image settings into `install.conf`, and the
  member values clear `cloudshell.image` so CloudShell pulls from the same
  registry as the other components
- the bootstrap configures containerd for a plain-HTTP registry: it writes
  `certs.d/<host>/hosts.toml`, and when `config_path` is a colon-separated list
  (as on containerd 2.2, which read it as one literal directory and ignored the
  file) it normalizes the path to `/etc/containerd/certs.d` and restarts
  containerd. Without this, the member's image pulls failed with "server gave
  HTTP response to HTTPS client" after the token was spent
- the bootstrap validates the pivot credential with `/version`, discovery of the
  `Cluster` API and `kubectl auth can-i create clusters`, instead of reading the
  pivot's `deploy kubecube` (which the scoped onboarding credential cannot read),
  and checks permission rather than dry-run creating the member's own name, so a
  command can be re-run for an existing member. When the credential was issued
  for one cluster, the installer uses it directly as the warden's pivot
  credential instead of minting a `warden-agent` token with the pivot admin
  kubeconfig, then writes the member's scoped kubeconfig back onto its `Cluster`
  object

- use `docker-hub.gitee.work/gitee-test` by default and record per-image tags in `bundle.env` so pivot and member installs pull the archived images
- `cleanup.sh` uninstalls what it says it uninstalls. Tested with `all` against a
  live kubeadm cluster it reported "kubernetes uninstall success" and exited 0
  while `kubeadm reset` had never run — it asks for a confirmation a script cannot
  answer — and a running, enabled kubelet, thirteen calico interfaces, the
  installer's pod-CIDR firewall rules and its kubelet drop-in all survived. It now
  resets with `-f`, stops on a failed reset instead of continuing, disables the
  kubelet and removes the drop-in, clears the CNI interfaces, routes and rules, and
  on the platform side waits for the namespaces to terminate and deletes the
  platform CRDs a release leaves behind
- the cluster's pod and service networks are install.conf settings now
  (`POD_CIDR`, `SERVICE_CIDR`), read by both distributions: kubeadm hands them to
  `networking.podSubnet`/`serviceSubnet`, Calico's pool is set to the same pod
  CIDR (whichever form the release ships it in), and k0s writes them into its own
  config instead of the values it used to hard-code. The installer validates the
  pair at startup: an address inside the node's own subnet, or a pod network that
  overlaps the service network, stops the install instead of producing a cluster
  that reports Ready while pods hold the node's own addresses
- `install_k8s.sh` states the pod and service networks to kubeadm, and makes
  Calico's IP pool match. Without a `podSubnet` kubeadm leaves
  `Node.spec.podCIDR` empty and Calico falls back to its own `192.168.0.0/16`, so
  on any host whose network lives inside that range pod IPs come out of the
  node's own subnet: the kubelet answers for pod addresses, services land on the
  wrong host, and the failure is silent because the node still reports Ready. The
  host firewall no longer allows that pool as a workaround — it allows the
  configured pod CIDR and the service CIDR, and nothing else
- `entry.sh` checks the host for what the selected distribution actually needs.
  It demanded sshpass and conntrack from every host, and a fresh Ubuntu has
  neither, so a k0s install was refused before it started
- `install_kubecube.sh` reads the image tag from the bundle instead of leaving
  the chart's upstream tags in place, which no arm64 cluster can pull
- `build-offline-bundle.sh` normalises the chart it vendors, and matches `*.tpl`.
  A template that emits a value into a base64 field carries a carriage return
  into that base64 when the file comes from a Windows checkout: YAML tolerates
  CRLF, a webhook's caBundle does not
- `build-offline-bundle.sh` stages the metrics-server image the kubeadm path
  needs, retagged from upstream v0.7.2 under the bundle's tag. The image the
  chart used to name, `rancher-metrics-server:v0.4.1-m`, is amd64-only, so an
  arm64 kubeadm install could never start it — and a minimal bundle carries no
  platform images at all, so nothing staged it either

# v1.3.1

## Feature
- replace image to docker hub

# v1.3.0

## Feature
- remove kubecube chart
- clean up useless scripts
