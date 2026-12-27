# Verification scripts

For existing installations use `bash hack/check-installed.sh`. This reads
API readiness, node conditions and deployment availability. Offline
acceptance **installs** the cluster on a disposable host. Run its script
without flags to see the write list. The k0s run also applies a tenant and
project. Exit 0 means pass, 1 means one or more failures, 2 means incorrect
invocation or missing prerequisites for these offline checks.

Onboarding and credential tests mutate a live pivot/member pair. Preview
the credential test with no flags. Use `--write` to allow namespace creation
and deletion. If a write is uncertain, inspect the reported residue on the
specified member. Use `CLEANUP=0` only to keep that namespace for inspection.
Record the two-cluster result separately from offline tests.

| Script | What it proves | What it needs |
|---|---|---|
| `acceptance-offline-k0s.sh` | A blank host installs k0s and the platform from one offline bundle: node Ready, Cilium and CoreDNS up, the four platform pods Running, login and `clusters/info` answering, a Tenant and Project getting their namespaces, and no outbound traffic. | Root; `BUNDLE` (default `/opt/kubecube-offline`); `ADMIN_PASS`; the host reset by `cleanup-blank.sh`; `block-egress.sh` applied. |
| `acceptance-offline-kubeadm.sh` | A blank host installs a kubeadm cluster from the minimal bundle: node Ready on containerd, Calico, kube-proxy and CoreDNS Running, no Cilium, the bundled versions, and no outbound traffic. | Root; `BUNDLE` (default `/opt/kubecube-offline-kubeadm`); the host reset by `cleanup-blank.sh`; `block-egress.sh` applied. |
| `verify-k0s-bundle.sh` | A staged k0s bundle is complete and installable before the build host is wiped: checksums, layout, the bundle's `install.conf`, Cilium digest switches, LF line endings, `bash -n`, chart rendering, image archives and image-tag agreement. | A built bundle; `bash`, `tar`, `sha256sum`; `helm` (from the bundle's `bin/` when present); docker only with `--load-images`. |
| `verify-onboarding.sh` | A kubeadm member is managed by a KubeCube pivot: registered as `normal`, warden Running, admin reads it through the proxy, a non-admin user gets its scoped namespace (200) and is refused elsewhere (403), and is not a platform administrator. | Root on the member (or a readable member kubeconfig); `MEMBER_NAME`, `ADMIN_PASS`, `VERIFY_PASS`; a pivot API; `MEMBER_KUBECONFIG` (default `/etc/kubernetes/admin.conf`). |
| `credflow-acceptance.sh` | The member credential in the Cluster CR holds what the platform's own flows need: the flows are driven through the pivot API, and every refusal naming the credential is reported as a gap, alongside a direct `auth can-i` inventory of the operations that were missed. | Root (or passwordless sudo) on the member; `PIVOT_API`, `PIVOT_KUBECONFIG`, `ADMIN_PASS`, `CLUSTER`, and an existing `TENANT`/`PROJECT`. |
| `verify-agentenv-pool.sh` | The installer half of the AgentEnv namespace pool: `AGENTENV_LOCAL_NAMESPACE_POOL` becomes `agentenv.local.namespacePool`, a duplicate / empty / shared-workspace / illegal name is refused before an install starts, the render carrying every configured namespace with its binding and guardrails, and no pool outside local mode. | `helm`; the chart next to the installer (`CHART` defaults to `../kubecube-chart`); nothing else — no cluster, no bundle. |
| `verify-mcp-enable.sh` | The installer's explicit `MCP_ENABLE` switch: off by default and rendered as `global.componentsEnable.mcp`; the bundle carries it through its build/repack path; enabling reaches the chart with the hub/tag image name and the existing session-token and platform authentication routes; the `--wait` install path is intact. | `helm`; the chart next to the installer (`CHART` defaults to `../kubecube-chart`); nothing else — no cluster, no bundle. |
| `block-egress.sh` | Not an assertion: it installs or removes the `KUBECUBE-OFFLINE` chain that makes an offline claim provable, and logs every rejected destination under that prefix. | Root; `iptables`; `TUNNEL_HOST`, the address your session arrives from. |

## Running them

The offline acceptance runs come first: they need a host that has been rolled
back, a built bundle, and the firewall.

```bash
sudo TUNNEL_HOST=<your-session-host> ADMIN_PASS='<password>' \
  bash hack/run-offline-acceptance.sh k0s --install
# Alternatively use kubeadm --install for the minimal kubeadm bundle.
# Automatic undo covers normal exit, INT, TERM and HUP.
# After loss of power or SIGKILL inspect iptables -S and recover with
# sudo bash hack/block-egress.sh undo
```

The onboarding and credential acceptances run against a live pivot/member pair:

```bash
sudo MEMBER_NAME=<member> ADMIN_PASS='<admin password>' VERIFY_PASS='<test password>' \
  ./hack/verify-onboarding.sh

PIVOT_API=https://<pivot>:30443/api/v1/cube PIVOT_KUBECONFIG=/root/.kube/config \
ADMIN_PASS='<admin password>' CLUSTER=<member> TENANT=<tenant> PROJECT=<project> \
  bash hack/credflow-acceptance.sh --write
```

Variables that carry a credential or name a real cluster are not defaulted: a
missing one stops the run with exit code 2 rather than falling back to a value
that would make the check pass for the wrong reason. The full parameter list is
in each script's header comment; `verify-k0s-bundle.sh`, `verify-onboarding.sh`
and `block-egress.sh` also answer `-h`.

## Joining a member: the runbook V9 still needs

The onboarding pair is the one part never run against a real pivot and member, because
it needs two machines at once: the pivot on one, a cluster to join on the other. When
both exist, this is the whole sequence.

On the member, with an offline bundle that matches its architecture:

```bash
# 1. a cluster to join, then the member side of the platform on it
sudo bash /opt/kubecube-offline/entry.sh
sudo INSTALL_KUBECUBE_MEMBER=true \
     PIVOT_CUBE_HOST=<pivot-ip>:30443 \
     PIVOT_KUBECONFIG=/root/.kube/config \
     MEMBER_KUBECONFIG=/etc/kubernetes/admin.conf \
     bash <bundle>/manifests/install_member.sh
```

On either host, against the pivot's API:

```bash
# 2. the member is registered, warden runs, an admin reads through the proxy,
#    a non-admin gets its own namespace and is refused elsewhere
sudo MEMBER_NAME=<member> ADMIN_PASS='<admin password>' VERIFY_PASS='<test password>' \
  ./hack/verify-onboarding.sh

# 3. the credential the platform uses carries the flows it performs — including the
#    delete of the space it just created
PIVOT_API=https://<pivot>:30443/api/v1/cube PIVOT_KUBECONFIG=/root/.kube/config \
ADMIN_PASS='<admin password>' CLUSTER=<member> TENANT=<tenant> PROJECT=<project> \
  bash hack/credflow-acceptance.sh --write
```

What each run has to end with: step 2 prints `PASSED` with the non-admin's 200/403 pair
in its evidence directory, and step 3 exits 0 with no `GAP` lines — a `GAP` there names
a verb the credential is missing, which is the defect the script exists to find.

## Status

The two offline acceptances have been run on this VM and pass: k0s on 2026-10-13 and
again on 2026-10-29 for the kubeadm path and the k0s regression, each from a bundle the
builder produced, with the host reset by `cleanup-blank.sh` first.

`verify-k0s-bundle.sh` runs as part of the k0s bundle check.

`verify-onboarding.sh` and `credflow-acceptance.sh` have now been run against a real
pivot/member pair, on 2026-10-29: a pivot on ARM64 running the k0s platform
(`10.211.55.5`) and a member on ARM64 running kubeadm (`10.211.55.6`).

- `verify-onboarding.sh`: **16 of 16 checks passed** — the member is managed, warden is
  Running, the admin reads through the proxy, the non-admin gets 200 in its own namespace
  and 403 in `default` and `kube-system`, and is not a platform administrator.
- `credflow-acceptance.sh`: **15 flows succeeded, none refused** — including the create
  and the delete of the space it created.

One precondition the run exposed: the space create is refused by
`vresourcequota.kb.io` until `cuberesourcequota.quota.kubecube.io/<cluster>.<tenant>`
exists **on the pivot**. Creating it on the member does not help — the sync manager
treats pivot as the source of truth and collects local orphans — and a tenant created
before its members joined has no such CR, so a space on those members cannot be created.
