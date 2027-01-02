# Operator Guide

Audience: target device / target host operator only.

This page is the canonical target-host runbook for a published Zon release.
It combines install, upgrade, backup, recovery, verification, troubleshooting,
and host-baseline guidance in one place.

All lifecycle commands below should be run with `sudo`, because the appliance
state directory is `/var/lib/zon/state` and the installer owns K3s on the host.

Standalone Zonapps such as Water Can and Bills run in `ace-apps-mini`.
Their deployments are named `water-can` and `bills`.
Zonapps declare stateless or managed PostgreSQL storage. The singleton
profile runs one replica, and the HA profile runs two on distinct servers.
Managed app databases are included in PostgreSQL recovery sets.

The `ace-apps` namespace contains co-packaged UI, host-agent, and Automation
Runtime components. Shared application prerequisites are isolated in
`ace-core` and are installed before `ace-apps`.

## Qualified Host Baseline

| Requirement | Value | Enforced by |
| --- | --- | --- |
| Operating system | Ubuntu Server 22.04 LTS or 24.04 LTS | `os-arch-supported` preflight check |
| Architecture | `amd64` | `os-arch-supported` preflight check |
| CPU | 1 core minimum | `cpu-count-min` preflight check |
| Memory | Nominal 2 GiB RAM class, at least 1792 MiB reported by Linux | `memory-min` preflight check |
| Appliance data filesystem | Local `ext4` | `data-dir-filesystem-ext4` preflight check |
| Appliance data free space | 20 GiB minimum | `data-dir-free-space` preflight check |
| Appliance data free inodes | 200,000 minimum | `data-dir-free-inodes` preflight check |
| cgroups | v2 (unified hierarchy) | `cgroup-v2-enabled` preflight check |
| Kernel user namespaces | Enabled | `kernel-user-namespaces-enabled` preflight check |
| IPv4 forwarding | Enabled (auto-fixed if not) | `ipv4-forwarding-enabled` preflight check |
| Time synchronization | Active | `time-sync-active` preflight check |
| Hostname | Internally resolvable, valid TLS SAN | `internal-dns-resolvable`, `hostname-valid-tls-san` |
| Ports | `6443`, `10250`, `8472` free on a fresh host | `required-ports-available` preflight check |
| Conflicting services | None (`docker`, `microk8s`, unrelated `kubelet`) | `no-conflicting-services` preflight check |

Run `zonctl preflight --output json` for the authoritative report against the
exact host being installed on.

## Name-Based Access

Prefer host names over raw appliance IPs for day-to-day access.

- Profiles with the `lan-discovery` capability enable host mDNS at
  installation and advertise `<appliance-name>.local`, for example
  `https://appliance.local` or `ssh <user>@appliance.local`.
- This mDNS name is not a static `/etc/hosts` entry. `manage.ap` is likewise
  absent from the appliance LAN hosts file; it exists only when Wi-Fi AP mode
  serves its private management network.
- When a DNS-bearing profile is in use and its A record has been published,
  use the derived appliance name `<appliance_name>.<dns_zone>`, for example
  `https://appliance.appliance.internal`.

## Production installation

New releases have one supported installation path: the signed release runner
coordinates exactly one or three hosts. Do **not** download a helper and run
`zonctl install` or `zonctl upgrade` on one host; those local-host commands
cannot complete an `embedded-etcd-v1` release and must not be used as a
fallback.

The release runner consumes three operator-owned inputs: a dev-host target
configuration with exactly one or three aliases, build/publish configuration,
and installation identity/profile configuration. It verifies the signed
foundation bundle on each host, then performs the staged server flow described
below. The runner and its exact configuration examples are maintained with the
release tooling in
[`references/script-usage.md`](../.agents/skills/release/references/script-usage.md).

The process remains air-gapped at the target: the bundle, K3s payload, charts,
and images are all verified before use; there is no public fallback or
unverified substitution. First-admin creation and offline-license acceptance
remain post-install control-plane actions and are not part of K3s bootstrap.

The supported profiles remain `core`, `storage`, `landns`, and
`storage-landns`. Profile selection changes enabled product capability, not the
embedded-etcd topology.

## Supported topology: one or three active K3s servers

A new signed release supports exactly one or three servers. Every server runs
`k3s server`, participates in embedded etcd, exposes a Kubernetes API, and is
schedulable for workloads. There are no agent, dedicated worker, or
one-server-plus-two-agent deployment modes.

The operator supplies an install-time inventory containing the one or three host
names and their directly reachable IPv4 addresses. It is copied to each target
with the signed bundle but is not embedded in that portable bundle. There is no
extra reserved VIP or required load balancer. From a laptop, any live server
works:

```bash
curl -k https://192.168.1.155:6443/readyz
curl -k https://192.168.1.153:6443/readyz
curl -k https://192.168.1.152:6443/readyz
```

The certificate contains every direct inventory address. In a three-server
installation, a client needing N-1 availability must retry another address
when a connection fails; a normal single URL in a kubeconfig does not supply
automatic failover. Peers initially join the bootstrap server, then every
direct API address is checked.

The release runner performs the signed, resumable sequence:

1. Stage the bootstrap server using `zonctl cluster-server-stage`.
2. For a three-server inventory, create a protected, short-lived server
   enrollment for each peer. A one-server inventory has no peer enrollment.
   Transfer each only through the release runner or a protected offline channel;
   never paste one into a terminal, ticket, or log.
3. Stage every peer with `cluster-server-stage`. They are K3s servers, never
   agents.
4. Run `zonctl cluster-finalize` on the bootstrap server. It deploys charts
only after every planned server is Ready, schedulable, accepting its
   direct API URLs, and is a voting embedded-etcd member.

Use `zonctl cluster-ha-check` from any running server to repeat the
Kubernetes/etcd checks. A passing result means Kubernetes control-plane HA,
not application HTTPS HA: the current application placement and durable
storage are intentionally qualified in a later milestone.

Legacy prime/member and worker commands remain readable only for supported
migration and recovery of older releases. They are not a deployment option
for a release signed with `embedded-etcd-v1`.

## Upgrade, backup, and recovery

The signed release runner supports a coordinated workload upgrade when the
incoming release changes and the pinned K3s version and inventory remain the
same. It validates every planned server and direct API endpoint, creates a
verified PostgreSQL logical checkpoint when needed, and applies Helm releases
with atomic wait/rollback semantics. Ordinary upgrades preserve namespaces,
PVCs and application data. A matching release resumes idempotently; explicit
`--force-application-refresh` selects application refresh for that same release.
When no `PRODUCT_VERSION` or `release.version` is supplied, the devhost runner
reads the installed receipt before building and uses its version for packaging
and installation. An explicitly different version is rejected before building.
Use a normal signed upgrade with the supported upgrade source for a version
change.

K3s-version changes, topology conversion, full embedded-etcd snapshot/restore,
member replacement and cluster-wide uninstall remain outside this workload
upgrade path. Unsupported legacy mutations fail closed on embedded-etcd
receipts. Factory reset is local to the host where it is run.
On a finalized one-server receipt that host is the only etcd member, so the
reset removes the whole cluster. On a three-server receipt, and on a staged
peer, the same command removes that host and leaves the other servers in
place. Run it on every server before installing again.

The following describes legacy single-node behavior only; do not use it as an
embedded-etcd operating procedure.

### Legacy `zonctl upgrade` behavior

1. Loads current installed state.
2. Resolves and verifies the target bundle.
3. Checks upgrade compatibility and refuses unsupported jumps.
4. Takes and verifies a mandatory pre-upgrade backup.
5. Stages new images.
6. Swaps the K3s binary only if the pinned K3s version changed.
7. Applies the new chart.
8. Persists updated installed state.

Any failure after mutation starts triggers restore-based rollback.

### Legacy backup and restore

Backup:

```bash
sudo zonctl backup --state-dir "${STATE_DIR}" --output text
```

Restore:

```bash
sudo zonctl restore --backup-id <backup-id> --state-dir "${STATE_DIR}" --output text
```

Behavior:

- backup stops K3s, copies the K3s data directory into
  `<state-dir>/backups/<backup-id>/data`, writes a manifest, and restarts K3s
- restore verifies the backup first, then stops K3s, replaces the data
  directory, and restarts K3s

`zonctl upgrade` takes and verifies a backup automatically before changing
anything.

## Portable Appliance Recovery

For current single-server and three-server profiles, make an encrypted recovery
set on the bootstrap host while every enrolled node is healthy:

```bash
umask 077
openssl rand -out /secure/recovery.key 32
sudo zonctl backup --cluster-inventory /secure/source-inventory.json \
  --recovery-set /secure/recovery-set \
  --portable-recovery --configuration-archive-key-file /secure/recovery.key
```

Keep the enrolled source inventory JSON from the original deployment.
Store the set, original signed release packs, build/publish receipt and matching
mini-app/metadata inputs independently of the cluster, and retain the key separately. To recover,
copy the set and protected key to the fresh bootstrap host, select the original
signed release and the desired node inventory, then set the following in the
normal install YAML:

```yaml
install:
  recovery_set_path: /secure/recovery-set
  recovery_key_file: /secure/recovery.key
```

Set `release.version` to the original signed version in the build/publish YAML.
Set `install.recovery_bundle_export_dir` to the archived export on the devhost
when available. It is required for `devhost_scp`. Keep its `build-publish.json`
receipt alongside the packs so verification uses the original platform revision
even after the source pins change. Run the ordinary release workflow without refresh or
reset flags; it uses the original signed release directly. Recovery
restores the appliance identity and declared persistent data before starting the
applications and skips new administrator provisioning. Retry using the same set.
Native etcd snapshots are retained with their original token inside the encrypted
set. Fresh inventory recovery builds new etcd membership from the signed release.
Unsupported persistent storage and external Geo snapshot destinations fail backup
rather than silently omit that data. The backup recovers the fenced recovery
point, and subsequent writes require a newer backup.

## Recovery And Day-2 Operations

Repair a failed or interrupted operation:

```bash
sudo zonctl repair --state-dir "${STATE_DIR}" --output text
```

Uninstall while preserving platform data:

```bash
sudo zonctl uninstall \
  --state-dir "${STATE_DIR}" \
  --confirm <token> \
  --output text
```

Factory reset. On a finalized one-server embedded-etcd appliance this is the reset of the only etcd member. On a three-server cluster, run it once on the bootstrap and once on each peer. Each invocation resets that host only.

```bash
sudo zonctl factory-reset \
  --state-dir "${STATE_DIR}" \
  --confirm <token> \
  --acknowledge-data-loss \
  --backup-id <backup-id> \
  --output text
```

Use `--force-data-loss` instead of `--backup-id` when intentionally proceeding
without a verified backup. This removes the local control-plane PostgreSQL
data directory, including the platform and Geo-Zone databases:

```bash
sudo zonctl factory-reset \
  --state-dir "${STATE_DIR}" \
  --confirm yes \
  --acknowledge-data-loss \
  --force-data-loss \
  --output text
```

For a clean reinstall that preserves declared appliance data, use the release
runner's explicit recovery-backed option instead of invoking `factory-reset`
manually:

```bash
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config ~/ec2-devhost.yaml \
  --build-publish-config ~/ec2-build-publish.yaml \
  --install-config ~/ec2-install.yaml \
  --clean-reinstall-preserve-data
```

No additional install settings are required. The same flag is available on
`run-release-loop.sh`. The runner selects the installed release version when
no version is configured, builds the latest signed source inputs (or uses
explicitly pinned sources), and uses the normal coordinated upgrade if the
installed release ID differs. This ensures the portable checkpoint and its
restore bundle have the same authenticated release identity. If the upgrade
cannot complete, the reset cannot begin.

The runner collects the complete signed export on the devhost, creates an
encrypted portable recovery set with application writers fenced, verifies the
independent copy and key, verifies restore compatibility against the actual
signed bundle, and runs a reset dry run on every enrolled server.
Only after all checks pass does it reset the peers and bootstrap, stage the
same signed release and restore all declared data before application startup.
Existing accounts and licenses are recovered from the checkpoint. Both bundle
transports use the collected export during the cutover, including when the
appliance itself is the artifact distributor.

The encrypted recovery set, protected key in a separate directory, signed
export and cutover journal are retained in the run directory. Keep the key
separately for long-term recovery. Rerun the same three-config command after
an interruption to resume the recorded release and recovery set. The normal
release loop reuses the verified build during install retries. Recovery
involves a maintenance window while application writers are fenced. The
portable backup scope and limitations are documented in `appliance-ctl/docs/backup-restore.md`.

For a fully destructive clean reinstall, use the release runner's explicit
discard-data option:

```bash
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config ~/ec2-devhost.yaml \
  --build-publish-config ~/ec2-build-publish.yaml \
  --install-config ~/ec2-install.yaml \
  --clean-reinstall-discard-data
```

This option is mutually exclusive with `--clean-reinstall-preserve-data` and
the application-refresh option. After the signed bundle is built and
published, the runner invokes the supported `zonctl factory-reset` path with
its data-loss confirmations internally, removes control-plane PostgreSQL,
blob/application data, Geo-Zone data, K3s state, metadata, and models, then
performs a fresh signed installation. On a completed single-server embedded-etcd
deployment with standalone retained providers, the signed reset tool validates
the receipt and ownership of the retained directories, empties their contents,
and preserves their mount roots for the fresh install. Replicated and
multi-server retained infrastructure continues to require coordinated recovery.
The discard workflow does not create a recovery set, so
the discarded data cannot be restored by this workflow. Legacy
`/data/zon/workspaces` data remains subject to its separate lifecycle policy.

The retired `--wipe-workspaces` option is no longer accepted by the new
`zonctl`; legacy `/data/zon/workspaces` data is left in place.

## Verification

Independent bundle verification before install:

1. Verify `release-manifest.sig` against `release-signing.pub`
2. Verify every bundle artifact digest against `release-manifest.json`
3. Confirm install still succeeds with public egress blocked

The install and upgrade commands already perform those checks automatically.

Installed host verification:

- `zonctl status` reports installed version and K3s health
- `zonctl verify` checks installed-state integrity and current K3s health

Current limitation: `zonctl verify` does not yet re-verify every installed
artifact against the original release manifest after install time.

Support bundle verification:

```bash
sha256sum <bundle-path>
```

Compare against `data.digest` from `zonctl support-bundle`.

## Troubleshooting

Runtime service logs live under:

```text
/data/zon/logs
```

Common service log directories:

```text
/data/zon/logs/api-server/
/data/zon/logs/ui/
/data/zon/logs/artifactserver/
/data/zon/logs/dns/
```

Kubernetes-native access remains important:

```bash
sudo kubectl -n ace-control logs deploy/controlplane
sudo kubectl -n ace-control logs deploy/ui-server
sudo journalctl -u k3s -f
```

Common cases:

- interrupted embedded-etcd stage or finalization:
  rerun the same signed release-runner flow after inspecting `zonctl status
  --output json` on the affected server; do not run local `repair`
- `requires-force-adopt`:
  this is not a supported path for a new embedded-etcd release; preserve the
  existing cluster for the explicit migration/recovery workflow
- unhealthy status:
  inspect `zonctl status --output json` and component logs

## Capability Notes

Artifact registry usage from another machine:
see [artifact-registry.md](artifact-registry.md).

LAN DNS setup and record management:
see [lan-dns.md](lan-dns.md).

Notes for DNS-bearing profiles:

- `landns` and `storage-landns`
  install the appliance-owned CoreDNS release
- the local zone is `appliance.internal` by default, or `install.dns_zone`
  when set
- install does not seed or publish product A records
- add names later through the DNS API/UI or peer publish API

## When To Use Which Path

- One or three fresh, inventory-matched hosts:
  use the signed embedded-etcd release runner.
- A staged embedded-etcd flow was interrupted:
  preserve the configured hosts and rerun that same release-runner flow; it resumes
  only against matching signed inventory and stage receipts.
- A finalized embedded-etcd appliance needs diagnosis:
  use `cluster-ha-check`, `status`, `verify`, and `support-bundle`. For a new
  release with unchanged K3s and inventory, use the coordinated workload upgrade
  through the signed release runner. Full substrate upgrade, restore,
  replacement and cluster-wide uninstall remain separately qualified workflows.
  Explicit clean-reinstall options use the documented recovery/reset policy;
  post-install verification failure never triggers an automatic reset.
- An older one-server/prime-member receipt:
  use the separately documented legacy export/migration or recovery procedure;
  it is not an alternate new-install path.

## Reboot Guidance

Embedded-etcd staging and verification do not require a full host reboot.
Do not reboot multiple embedded-etcd servers at once: two available servers
are required to retain quorum. Cluster-wide maintenance guidance will replace
this interim restriction once its recovery and rolling-upgrade drills pass.
