# Production multi-node deployment and PostgreSQL HA

Status: repository assessment and proposed implementation sequence. The existing
one-/three-server installer is implemented. The initial qualification target
is three nodes; the future deployment contract is inventory-driven, including
five-node deployments. PostgreSQL and application HA remain to be qualified.
This extends [the embedded-etcd transition plan](../three-server-etcd-transition-plan.md)
and [the PostgreSQL deployment-profile plan](postgresql-deployment-profile-plan.md).
For the next topology contract, the inventory-driven design below supersedes
the earlier fixed one-/three-server design; existing signed v1 releases retain
their original contract.

> Current architecture and default release selection are recorded in [One
> inventory-based deployment architecture](#one-inventory-based-deployment-architecture).
> Earlier candidate and singleton references below record the preceding phases.

## Initial implementation status

The first compatibility-preserving slice introduces an optional `install.deployment`
configuration with `single-node-postgres-v1` (implicit default) and `lan`/`aws`
environment descriptors. It supports complete CPU/memory request and limit
adjustments for enabled application Deployments using the canonical chart's
`workloads` values schema. The installer validates the workload and signed
chart support, records supplied settings in the installed receipt, carries them
forward on ordinary refresh/upgrade, and reports the deployment policy in
`zonctl status`. The chart retains existing one-replica defaults and rejects
unqualified replica counts. Deployment readiness checks the requested count of
available replicas. Omitted settings retain the previous behavior. The shared
peer iteration is count-driven; `embedded-etcd-v1` retains the qualified one/
three server limit pending the generalized signed topology qualification.

The remaining sections describe the future qualification stages. The
`multi-node-ha-v1` profile and multi-replica application settings are rejected
by the initial implementation until the CNPG/JetStream and service-specific
contracts are qualified. The soaked K3s pin is retained for the existing
application refresh regression.

### CloudNativePG product-chart implementation

The product chart now contains an explicit candidate CNPG implementation of
the shared database contract. It requires the CNPG APIs already installed and
Kubernetes 1.35 through 1.37, renders one, three or five database instances
from the supplied odd count, uses one provisioned PVC per instance, requires
distinct hosts, and configures strict synchronous durability and failover
quorum for multi-instance deployments. Connection Secret names and the
controlplane, geodata, provider and offering database contract are shared with
the legacy provider. The chart rejects mixed providers and attempts to change
an existing provider without a data migration. The signed installer continues
to select the old implementation until the operator and operand packaging,
readiness, recovery and provider-selection contracts are integrated.

The local 155 target reports PostgreSQL 16.16 on Debian trixie with PostGIS
3.7.0. The following published candidate artifacts match the chosen CNPG
version and database versions (manifest metadata checked 29 December 2026;
no runtime import or deployment was performed).

| Input | Candidate source | Published digest |
| --- | --- | --- |
| Operator Helm chart | `cloudnative-pg-0.30.0.tgz` (appVersion 1.31.0) | sha256:993da831f6ef8dd38b8d22da88a4c21fc4d5a520c02a1ceee4cde4f593e77c3c |
| Operator OCI index | `ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0` | sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e |
| Operator linux/amd64 | Same index | sha256:4bdeaa816d16a2f762505ed08420ce4d91c63cf1f8713c487661d7be58c757b6 |
| Operator linux/arm64 | Same index | sha256:483c599484a450ea8a57e61e22caca90e9beff603c5d944c15c3358192b57e60 |
| Operand OCI index | `ghcr.io/cloudnative-pg/postgis:16.16-3.7.0-202612211009-standard-trixie` | sha256:48b2b0dff5ff14e258facaa672862702cb910abcbc4890a0c8f60816dcb2f238 |
| Operand linux/amd64 | Same index | sha256:af6e2a5c8174b24bb48af3d2fdfb51fa48623cdd10fc281ae2783f8f623018a1 |
| Operand linux/arm64 | Same index | sha256:cef256b0ec6f5708385887f361b9e11674e4da1c6584651ec419207df1149e8c |

The operand image configuration declares user 26 for both architectures. The
matching extension and PostgreSQL versions are a candidate starting point for
migration, not a substitute for logical restore, extensions, ownership and
failover tests. See the [CNPG chart index](https://raw.githubusercontent.com/cloudnative-pg/charts/gh-pages/index.yaml),
[operator container registry](https://github.com/cloudnative-pg/cloudnative-pg/pkgs/container/cloudnative-pg)
and [PostGIS image source](https://github.com/cloudnative-pg/postgis-containers).

## 1. Intended deployment contract

Use the same signed, architecture-specific product release, application charts,
capability metadata and `zonctl` install lifecycle for one-node appliances,
multi-node LAN installations, and multi-AZ AWS installations. Select independent
infrastructure settings at installation time. The first AWS qualification uses
three nodes across three AZs. Five-node deployments use the same architecture
and workflow after their topology is qualified. Publishing a complete set of packs
must remain possible irrespective of the target topology.

The first production target is `application-core`, including auth, identity,
channel integrations, offering/commerce, provider management, Geo and enabled
mini-apps. Its delivery requires `foundation,app-stack,provider-stack,geo-stack`.
The current profile catalog has no literal `full` profile. Full appliance support
means preserving the current capability profiles and their pack selections,
including registry, LAN DNS, automation, training/video and inference where
licensed or enabled. Qualify each of those profiles separately for node failure;
a successful `application-core` test cannot establish registry or inference HA.

| Selection | Existing single node | Three-node LAN | Three-AZ AWS |
| --- | --- | --- | --- |
| Product profile | Current selected profile | Same | Same |
| K3s | One active embedded-etcd server | Three active embedded-etcd servers | Three active embedded-etcd servers |
| PostgreSQL | Existing single PostGIS primary | CNPG, one primary and two standbys | Same CNPG topology |
| Database volumes | Existing static local volume | Three separate local volumes with node affinity | Three independent encrypted gp3 volumes |
| Object storage | Existing local S3-compatible server | Existing server for functional tests; independent HA S3-compatible service for availability qualification | External S3 |
| JetStream | One server, single-copy streams | Three servers, three-copy critical streams | Same |
| Ingress | Existing direct appliance endpoint | Three ingress replicas/targets with a lab front end | Three ingress targets behind an AWS load balancer |
| Backups | Existing recovery contract | Independent LAN storage/bucket | Dedicated S3 backup bucket |

Allow external PostgreSQL as another explicit database mode. The operator
supplies compatible databases, roles, TLS and protected credentials, and the
installer validates their availability before starting the services. External
mode deploys no embedded PostgreSQL cluster or CNPG operator. Database provider,
product capabilities, node count, and object store are independent selections.

### Inventory-driven topology and availability policy

The configured node list is the source of truth for desired K3s server count.
Every listed host is an active schedulable K3s server and embedded-etcd member.
The topology implementation must iterate the inventory for staging, enrollment,
artifact preload, TLS SANs, membership checks, receipts, ingress endpoints,
verification and coordinated lifecycle. Derive the etcd majority as
`floor(serverCount/2) + 1`. The initial product qualification remains one and
three nodes; include five-node fixtures and qualify five physical/virtual nodes
before advertising production support for that size.

| Inventory size | etcd voting majority | etcd member failures tolerated | CNPG instances / synchronous standbys for equivalent durability | Critical NATS stream copies for equivalent durability |
| --- | --- | --- | --- | --- |
| 1 | 1 | 0 | Existing singleton / 0 | 1 |
| 3 | 2 | 1 | 3 / 1 | 3 |
| 5 | 3 | 2 | 5 / 2 | 5 |

These are desired durability defaults where the corresponding mode is enabled,
not automatic guarantees of product availability. Five K3s servers may run a
three-instance database or RF=3 streams if selected policy only requires one
failure to be tolerated. Independent workload replica counts allow resource
sizing without changing topology. Enforce compatible placement and capacity;
critical streams and their durable consumers need RF=5 to tolerate two broker
losses. Add a signed, versioned topology policy declaring allowed odd server
counts (or an equivalent qualified upper bound) and defaults based on count,
with one shared validation rule. Keep `embedded-etcd-v1` one/three semantics and
old receipts; an additive signed successor carries the generalized policy.
Unqualified sizes remain rejected by release policy. Even counts can occur
transiently during staged installation or deliberate membership change, but
are unsuitable as the completed all-voting HA topology. No separate installer
for each cluster size is required.

Keep desired and observed membership separate. A fresh five-host inventory is
a different operation from expanding a running three-host cluster. Existing
inventory fingerprints, signed enrollment, node identities and TLS SANs must
change only through an explicit, qualified membership-reconfiguration workflow
that preserves quorum, checks each member after adding or removing it, and
recovers from interrupted operations. Ordinary install reruns/refresh retain
the existing desired inventory. See the [K3s HA topology requirements](https://docs.k3s.io/datastore/ha-embedded),
[etcd membership reconfiguration](https://etcd.io/docs/v3.6/op-guide/runtime-configuration/),
[CNPG failover quorum](https://cloudnative-pg.io/docs/1.31/failover/) and
[JetStream stream replication](https://docs.nats.io/learn/clustering/replication-and-r3).

## 2. Current code and operational gaps

Assessment of the local `appliance-release`, `appliance-ctl`, and `appliance-code`
checkouts, using the current tracked implementation as the source of truth.

| Area | Present implementation and required change |
| --- | --- |
| Topology | `appliance-ctl/internal/clustertopology/inventory.go` accepts exactly one or three named IPv4 servers; `internal/install/three_server.go` matches signed enrollments to inventory fingerprints. `cluster-finalize` waits for the planned servers and deploys the product once, but `cmd/zonctl/cluster_stage_commands.go` uses `len(endpoints) == 3` to report HA. `internal/cluster/three_server.go` already validates the planned count and iterates endpoints. Generalize the signed policy and evidence, extend inventory with failure-domain/private-address information, preserve old inventory and enrollment identity. |
| Release orchestration | `appliance-release/.agents/skills/release/scripts/common.sh` derives the inventory from `target_host.alias` and remote address discovery; it rejects other counts, slices fixed peer indices and checks exactly one or three node/address pairs. `join-cluster-nodes-from-devhost.sh` checks exactly two peers, then loops over them; `verify-target.sh` gates on the fixed topology name. Replace these checks with inventory/policy-derived count and a generic peer loop. Existing config supports EC2 SCP transport, public origins, direct TLS or Cloudflare, local OTP and Geo snapshot destinations. There is no unified runtime infrastructure provider selection. Retain these existing options. |
| Versions | `deps/platform-inputs/pins.env` and product bundle sample/CI configs pin `v1.30.4+k3s1`. A CNPG version with stable failover quorum needs a currently supported Kubernetes version. This is a substrate qualification dependency. |
| PostgreSQL | `appliance-code/deploy/charts/appliance-control-plane/templates/postgres.yaml` renders one `platform-postgres` StatefulSet and a static `controlplane-database-data` hostPath PV on `/data/zon/controlplane-database`; the pinned `postgis/postgis:16-3.7` image runs as UID/GID 999. The chart builds DSNs with `sslmode=disable`. `appliance-ctl/internal/productconfig/values.go` sets `database.postgres.local.enabled=true` whenever the signed PostGIS image is present. Separate available artifact from selected implementation. |
| Databases | Control plane, application identity and auth use the existing `controlplane-database-connection` contract; geodata, provider and offering use distinct credentials/databases. `files/postgres-geodata-bootstrap.sh` creates roles, sets access restrictions and installs PostGIS/pgcrypto. All four logical databases must migrate together. The Geo init container waits for both extensions before applying the schema. |
| Install and recovery | `appliance-ctl/internal/install/install.go`, `readiness.go`, `internal/upgrade/upgrade.go`, and `internal/recoveryset/postgres_kubernetes.go` assume local paths, `platform-postgres` StatefulSet readiness or `platform-postgres-0`, local credential environment and logical dump/restore. CNPG and external PostgreSQL need provider-specific readiness/recovery above the same DB connection contract. Existing coordinated workload upgrade preserves PVCs but requires unchanged K3s and inventory. |
| Packaging | `deps/postgis`, `scripts/build-full-bundle.sh`, product `scripts/package/archive-release-input.sh`, ctl `internal/releaseinput` and `internal/releasebundle` already pin/export/preload the local database image. CNPG operator, operand, CRDs/chart, backup plugin and cloud storage driver are new signed inputs. Both build-host source policies must cover them. |
| Messaging | `appliance-code/deploy/charts/appliance-message-broker` has a single-server JetStream configuration and PVC. `sdk/golang/messaging/messaging.go` creates streams without a replica setting and checks existing stream subjects only. Broker clustering, per-stream replication and verification are required. The OTP consumer (`services/channel-integration/internal/otpdelivery/consumer.go`) explicitly uses process-local duplicate suppression. |
| Blob storage | `templates/blob-storage.yaml` renders a singleton with an anchored hostPath PV; the installer sets its internal endpoint. `services/controlplane/internal/blobstore/s3.go` already implements S3 operations but requires static credentials and defaults to path-style access. Extend the existing provider seam for external endpoints, temporary credentials, TLS, bucket policy and appropriate egress rules. Geo snapshot integration already accepts a protected endpoint descriptor. |
| Application placement | Many chart Deployments hardcode one replica and use `placement.nodeName`; host logs, control-plane state, workspaces, Geo snapshots and other volumes impose node-specific constraints. `appliance-ctl/internal/k3s/config.go` and `internal/helm/traefik_timeouts.go` anchor ServiceLB/Traefik to the appliance host. Durable state and host-bound functions need explicit ownership before enabling relocation. |
| Evidence | `zonctl cluster-ha-check` and `cluster-finalize` deliberately report application HA as false. Existing runner checks substrate, application readiness/API and client access; it does not establish N-1 persistence or stable public HTTPS. There is no existing Terraform tree in these repositories. |

## 3. Compatibility gate before component selection

### Read-only version research (29 December 2026)

**Recommended first qualification candidate: K3s `v1.36.8+k3s1` + CloudNativePG
`1.31.0`**, with CNPG `1.30.3` also compatible as a short-lived comparison
candidate. Both releases support PostgreSQL major 16. This is a published
compatibility and lifecycle assessment, not a tested appliance pairing.
The current soaked K3s pin remains `v1.30.4+k3s1`.

| K3s release | CNPG 1.30.3 (Kubernetes 1.34–1.36) | CNPG 1.31.0 (Kubernetes 1.35–1.37) | Existing Helm 3.21.1 (Kubernetes 1.33–1.36) | Upstream Kubernetes EOL | Decision |
| --- | --- | --- | --- | --- | --- |
| `v1.30.4+k3s1` | Outside support | Outside support | Outside current documented range | EOL | Retain soaked product baseline until candidate qualification |
| `v1.35.12+k3s1` | Supported | Supported | Supported | 2027-02-28 | Short support runway |
| `v1.36.8+k3s1` | Supported | Supported | Supported | 2027-06-28 | Recommended candidate |
| `v1.37.4+k3s1` | Tested but outside support | Supported | Outside range | 2027-10-28 | Later candidate, also needs Helm compatibility change |

K3s 1.36.8 is the latest non-RC patch of the 1.36 line as of the research date
(released 16 December 2026; the minor line began 6 May 2026). K3s stable channel currently points to 1.37.4;
1.36 provides a more mature minor line, avoids the further embedded-etcd 3.7
transition, and supports the existing standalone Helm pin. There is no upstream
CNPG guarantee for K3s specifically; CNPG states its official Kubernetes
support is for standard Kubernetes. CNPG 1.30 support ends 10 March 2027;
1.31 is expected to be supported until approximately June 2027 and improves
quorum failover and switchover. Re-check patch levels and support windows
before final version freeze. The current Barman Cloud plugin documentation
(version 0.16.0) requires CNPG 1.30 or later and recommends cert-manager or
explicit TLS certificate bundles; this is a candidate dependency, not a selected
pin. Stable `spec.postgresql.synchronous.failoverQuorum` exists since CNPG 1.28;
old CNPG versions supporting Kubernetes 1.30 are now out of support.

Sources: [CNPG stable quorum API release notes](https://cloudnative-pg.io/docs/1.28/release_notes/v1.28/),
[CNPG supported releases](https://cloudnative-pg.io/docs/1.31/supported_releases/),
[CNPG 1.31.0 and 1.30.3 release announcement](https://cloudnative-pg.io/releases/cloudnative-pg-1-31.0-released/),
[Helm v3 compatibility](https://helm.sh/docs/v3/topics/version_skew/),
[Kubernetes release lifecycle](https://kubernetes.io/releases/),
[K3s channel definitions](https://github.com/k3s-io/k3s/blob/main/channel.yaml),
[Barman Cloud plugin compatibility](https://cloudnative-pg.io/plugin-barman-cloud/docs/installation/).

### Packaged component changes to qualify

K3s is a bundled platform upgrade. Keep the application stack and current
single-instance PostgreSQL in the first candidate qualification so that
substrate regressions can be diagnosed independently of CNPG.

| Component | Soaked `v1.30.4+k3s1` | Candidate `v1.36.8+k3s1` | Product compatibility review |
| --- | --- | --- | --- |
| Kubernetes | 1.30.4 | 1.36.8 | API/CRD/RBAC, K3s flags, lifecycle and application clients, including inference-manager client-go 0.31.6 |
| etcd | 3.5.13-k3s1 | 3.6.17-k3s1 | Membership, quorum, snapshots/restore, rolling upgrade |
| containerd | 1.7.20-k3s1 | 2.3.8-k3s1.36 | OCI preload/import/tag, registry configuration and GPU runtime; `internal/nvidia/k3s.go` explicitly seeds config version 2 |
| Traefik | 2.10.7 | 3.8.1 (chart 40.1.10) | Product IngressRoute/ForwardAuth middleware, TLS, entrypoint values, large transfers, webhook/public routes, registry routes and ServiceLB |
| Flannel | 0.25.4 | 0.28.11 | Inter-node and cross-AZ networking and policy |
| CoreDNS | 1.10.1 | 1.15.0 | Service DNS and offline name resolution |
| Local path provisioner | 0.0.28 | 0.0.38 | Existing PVCs, volume affinity, ownership, provisioning, retained state |
| Helm controller | 0.16.1 | 0.17.11 | Bundled chart reconciliation independently of `HELM_VERSION=v3.21.1` |

The product routes already use `traefik.io/v1alpha1`. Re-render/check the
installer's existing `HelmChartConfig` against chart 40 values. K3s 1.32
introduced Traefik v3; chart 40 moved the Service type to `service.spec.type`.
Containerd 2 prefers config version 3; the legacy version-2 template is supported
as documented for 2.0, but runtime/NVIDIA integration needs qualification against
2.3. These are review items, not confirmed regressions.
Sources: [current K3s component versions](https://github.com/k3s-io/k3s/releases/tag/v1.30.4%2Bk3s1),
[candidate K3s component versions](https://docs.k3s.io/release-notes/v1.36.X),
[K3s Traefik upgrade caveats](https://docs.k3s.io/upgrades),
[K3s networking services](https://docs.k3s.io/networking/networking-services),
[K3s containerd configuration](https://docs.k3s.io/advanced#configuring-containerd).

The candidate's public release metadata lists all required assets in the same
layout used by `deps/platform-inputs/scripts/build.sh` and
`scripts/build-full-bundle.sh`:

| Architecture | Binary | Air-gap archive |
| --- | --- | --- |
| amd64 | `k3s` | `k3s-airgap-images-amd64.tar.zst` |
| arm64 | `k3s-arm64` | `k3s-airgap-images-arm64.tar.zst` |

Architecture-specific SHA-256 checksum files are published as well. See the
[exact candidate release asset list](https://github.com/k3s-io/k3s/releases/expanded_assets/v1.36.8%2Bk3s1).
No binaries or images were downloaded, imported or tested during this research.

When qualification is authorized, use the existing release-candidate assembly
path (`K3S_VERSION_OVERRIDE`), preserving the current default pin, and match
candidate binary and air-gap archive from the same version/architecture in
both online and LAN-seeded build modes. Verify upstream checksums, signed
manifest and preload on every node. The permanent version change must update
`deps/platform-inputs/pins.env`, `configs/product-bundle.ci.env`,
`configs/product-bundle.sample.env`, release/config examples and dependent
compatibility checks in the same change after evidence. Keep the existing
Helm pin for candidate qualification, subject to verification.

The K3s manual upgrade policy requires sequential intermediate minor upgrades.
A fresh candidate install may start at 1.36.8. Existing clusters require a
separate coordinated, signed lifecycle workflow through 1.31, 1.32, 1.33, 1.34,
1.35 and 1.36, with exact intermediate patches and recovery steps qualified.
Alternatively evaluate an explicit data-preserving export and fresh install
migration. Existing `appliance-ctl/internal/upgrade/upgrade.go` rejects a K3s
version change in the coordinated workload upgrade. Rollback across Kubernetes
minor versions needs the prior-version etcd snapshot/token and restoration;
replacing a binary alone cannot establish rollback. Keep normal one-node and
three-node installations on the soaked pin until isolated candidate regression,
soak, upgrade and restore acceptance. After acceptance publish one release pin
for the supported appliance profiles. [K3s upgrade policy](https://docs.k3s.io/upgrades/manual),
[K3s rollback](https://docs.k3s.io/upgrades/roll-back).

Stay on PostgreSQL major 16 for the first HA implementation and qualify the
required PostGIS and pgcrypto extension versions. The current upstream image
was selected for a Docker entrypoint/bootstrap contract. CNPG replaces the
entrypoint with its instance manager and requires compatible PostgreSQL tools
and image layout. Evaluate a CNPG-compatible PostGIS operand or a purpose-built
product derivative, both architectures, explicit major version, UID/GID,
locale, extension versions, probes and read-only root filesystem. The project
maintains the `ghcr.io/cloudnative-pg/postgis` operand image family for supported
PostgreSQL majors, including 16, as a candidate to review. Its exact PostGIS
version, manifests and architecture digests must be checked before selection.
[CNPG PostGIS operand source](https://github.com/cloudnative-pg/postgis-containers). Keep the
existing local-singleton image contract unless selected compatibility evidence
requires a change. [CNPG image requirements](https://cloudnative-pg.io/docs/devel/container_images/).

## 4. Proposed install-time configuration

Extend the existing three release-runner config files. Build/publish retains
its architecture and pack selection. The devhost file describes SSH targets and
inventory; install config describes the desired infrastructure. The examples
below specify the proposed contract for implementation, not currently supported
YAML or native CNPG manifests. They are fragments to merge with the existing
install settings, including required public/audience origins, protected channel
integration descriptor, TLS and profile-specific verification settings. LAN
zone labels simulate placement failure domains; they cannot establish AWS AZ
failure behavior.

Three-node LAN devhost example:

```yaml
target_host:
  nodes:
    - {alias: 'zonsys@192.168.1.151', name: zon-1, address: 192.168.1.151, zone: lab-1}
    - {alias: 'zonsys@192.168.1.152', name: zon-2, address: 192.168.1.152, zone: lab-2}
    - {alias: 'zonsys@192.168.1.153', name: zon-3, address: 192.168.1.153, zone: lab-3}
```

Three-node LAN install example:

```yaml
install:
  appliance_profile: application-core
  auth_service_otp_delivery_mode: local
  deployment:
    environment: lan
    profile: multi-node-ha-v1
    database:
      mode: embedded
      implementation: cloudnativepg
      storage_class: zon-local-ha
    messaging:
      storage_class: zon-local-ha
    object_storage:
      mode: embedded
    backup:
      endpoint: https://backup.lab.example.test
      bucket: zon-lab-recovery
      credentials_file: /absolute/protected/backup.json
```

AWS install example (use provisioned private addresses and actual region/zone
labels in the devhost inventory):

```yaml
install:
  appliance_profile: application-core
  public_origin: https://app.example.com
  channel_integration_origin: https://channels.example.com
  auth_service_otp_delivery_mode: event
  bundle_transport: devhost_scp
  deployment:
    environment: aws
    profile: multi-node-ha-v1
    database:
      mode: embedded
      implementation: cloudnativepg
      storage_class: zon-ebs-gp3
    messaging:
      storage_class: zon-ebs-gp3
    object_storage:
      mode: external
      provider: s3
      region: ap-south-1
      bucket: zon-prod-objects
      authentication: workload-identity
    backup:
      region: ap-south-1
      bucket: zon-prod-recovery
      authentication: workload-identity
```

Endpoint/credential/TLS fields for external PostgreSQL and external LAN object
storage belong in this same install-time contract, with secret material passed
by protected descriptor or target workload identity. Exact field names and
allowed combinations must be finalized before adding the schema. The signed
release declares selectable deployment profiles, shared infrastructure and
workload policies, and required artifacts; `zonctl` resolves and validates the
selected configuration with canonical chart defaults for enabled workloads. Multi-node HA derives its default PostgreSQL instance and sync
standby counts, broker membership and critical stream replication from the
validated inventory and signed durability policy. The same profile can select
three or five nodes. Qualified per-component overrides may specify a lower
failure tolerance, which must be reflected in health evidence. Operators need
not configure the correlated counts independently. A production
installation in either environment must use event OTP and the qualified
durability policy. LAN and AWS test installations may explicitly
select local OTP. The environment describes infrastructure choices; the
qualification evidence determines readiness for production.

Backwards compatibility and validation:

- Continue accepting `target_host.alias` as shorthand for the validated
  inventory. Preserve its existing one-/three-server fingerprints. Extract
  all peers from the list; structured nodes supply explicit failure domains
  and private IPs. A five-address LAN shorthand selects five planned servers
  under a release policy that supports five; the same `multi-node-ha-v1`
  profile applies. Use explicit or verified failure domains where required.
  Reject mixed forms, duplicate node names/addresses, empty,
  even-sized or unqualified inventories, and missing required failure domains.
  In AWS verify actual labels against inventory/storage topology. Five nodes
  across three AZs may use 2/2/1 placement; verify that a single lost AZ leaves
  a voting majority and meets each selected stateful service policy.
- Omitted deployment profile retains the existing local PostGIS selection for
  currently supported inventories. Reject `multi-node-ha-v1` on one server.
  Preserve existing installed values/schema for same-release reruns;
  reject backend/topology/storage changes during ordinary refresh/upgrade until
  a migration workflow has passed its acceptance tests.
- Persist selected/resolved deployment profile, non-secret values and
  fingerprint, storage class and provider identity in versioned installed
  state and staged enrollment/recovery evidence. Do not expose credentials.
- Maintain profile capabilities and package selection independently. Target
  addresses, domains, zones, buckets, credentials and cloud infrastructure
  identifiers remain outside portable signed bundle contents.

### Workload replica, resource and placement policy

Cluster size defines the set of schedulable hosts. Individual workloads have
independent availability, scaling and storage requirements. A three-node
installation may run one replica of a background service, two replicas of a
critical stateless API, and three PostgreSQL instances. A five-node installation
can use the same application replica settings while increasing the capacity or
failure tolerance of selected infrastructure. Two replicas in distinct failure
domains can maintain one available copy after one node fails; three replicas
on three distinct hosts can maintain one after two node failures, subject to
service and dependency capacity. Zone availability claims require distinct or
appropriately balanced failure domains as well.

Use the proposed signed deployment policy within the existing install config,
with a shared fallback for all appliance profiles. The appliance profile (`application-core`,
`core`, `storage-landns`, etc.) resolves the enabled product capabilities,
modules, charts and workloads. The deployment profile selects infrastructure
implementations, durability and a shared placement/availability policy for the
resolved workload set. The installer composes these two inputs. There is no
matrix of deployment settings for every pairing of profiles.

Resolve workload settings in this order:

1. Start with the enabled workload's canonical Helm values. Ordinary
   application Deployments default to one replica and existing resource,
   storage and placement settings. Infrastructure controllers, host-bound
   functions and DaemonSets retain their respective ownership models.
2. If a multi-node HA deployment policy is selected, apply its shared HA
   default (initially two replicas and qualified cross-node/zone spread) to
   workloads explicitly qualified and opted into that policy by the product.
   An absent opt-in inherits the chart defaults. Stateful infrastructure uses
   its own provider and quorum policy as specified in the deployment profile.
3. Apply only explicit, validated site overrides for enabled workloads. For
   finer sizing, override replica count, resources or applicable placement
   fields within the workload's supported contract.

The opt-in is a workload-level product declaration made once when it is safe
and useful to replicate that service; it applies to any appliance profile that
includes the workload. Reuse the canonical chart and existing module/mini-app
metadata where possible. Add only the metadata or chart setting needed to
express an exception to the shared defaults. A new capability profile needs
only its capability definition, and a newly added ordinary workload defaults
to one replica automatically. The product can qualify a new workload for the
HA default separately. A required workload that is still singleton or unsafe
to relocate must be visible in availability evidence and prevents an
unsupported end-to-end HA claim.

Use `zonctl`'s existing values resolver and Helm lifecycle to apply the policy,
with explicit validation of unknown IDs, disabled capabilities, replica bounds,
resource requests/limits, placement and storage constraints. Keep the resolved
values, profile and digest in installed receipts and verification evidence so
subsequent refresh/upgrade consistently consumes the same settings. A day-two
change uses this same validated configuration/reconciliation path and retains
PVC identity. Capacity tiers can be introduced later when recurring measured
sizing patterns justify them. The initial schema needs only the existing default
behavior, a multi-node HA policy and optional workload overrides.

An existing installation can continue to use just its appliance profile:

```yaml
install:
  appliance_profile: storage-landns
```

Omitting `deployment` preserves the current operational defaults for the
selected capabilities and a single-server installation continues as before.
On a supported multi-server inventory, omission also preserves the current
singleton infrastructure and application defaults.

For the proposed multi-node HA profile, the installer resolves each enabled
workload using the shared policy. A site-specific resource/scale adjustment can
be added sparsely, for example after the UI service has been qualified:

```yaml
install:
  appliance_profile: application-core
  deployment:
    profile: multi-node-ha-v1
    workloads:
      ui-server:
        replicas: 3
        resources:
          requests: {cpu: 50m, memory: 64Mi}
          limits: {cpu: 250m, memory: 128Mi}
```

The override map is optional. This example adjusts one workload; every other
enabled service receives its chart default or shared HA default as applicable.
The same deployment profile can be used with `core`, `training` or another
appliance profile without generating a new settings file. All example fields
remain proposed, subject to the signed schema and qualification.

### Initial application replica policy

The existing `cnpg-postgres-v1` deployment accepts explicit replica counts of
one, two or three for `ui-server`, `auth-service`, `application-identity`,
`provider-svc` and `offering-svc` on the validated three-server inventory.
The default is one so existing deployments and local OTP testing retain their
behavior. To opt in, extend the existing `install.deployment` mapping:

```yaml
install:
  auth_service_otp_delivery_mode: event
  deployment:
    profile: cnpg-postgres-v1
    environment: lan
    database:
      storage_class: zon-local-ha
      storage_size: 24Gi
    workloads:
      ui-server:
        replicas: 2
      auth-service:
        replicas: 2
      application-identity:
        replicas: 2
      provider-svc:
        replicas: 2
      offering-svc:
        replicas: 2
```

The installer validates the inventory before Helm apply. Replicated Deployments
use required hostname anti-affinity within the enrolled server inventory,
rolling updates with `maxSurge: 0` and `maxUnavailable: 1`, and a disruption
budget of one unavailable replica. Startup DDL uses PostgreSQL advisory
transaction locks. Auth event delivery uses the shared durable challenge and
session records; local OTP delivery remains a singleton development mode.
Fresh staging and peer application preloading during coordinated upgrades
prepare service-owned log directories and verified application images on each
server. The installed receipt retains the explicit policy. Current singleton
control plane, embedded blob storage and message broker remain dependencies of
these services, so the replica configuration alone does not establish
end-to-end appliance availability.

### Agreed clustered infrastructure and control-plane sequence

The next HA increment targets loss of any one server in the three-server
embedded-etcd inventory. Each enabled infrastructure provider owns its quorum,
retained per-node storage and readiness. Site configuration remains in the
existing `install.deployment` mapping:

```yaml
install:
  deployment:
    profile: cnpg-postgres-v1
    messaging:
      mode: clustered
    blob_storage:
      mode: distributed
      storage_size: 100Gi
    workloads:
      controlplane:
        replicas: 2
```

These settings describe the intended qualification sequence. Enable them only
when the corresponding signed chart, installer, recovery and tests support the
mode. Omission retains the existing singleton implementation. Derive NATS
member count, JetStream replica factor and blob member count from the validated
three-server inventory instead of exposing independent quorum knobs.

1. **NATS:** three stable StatefulSet members with retained local volumes,
   required hostname anti-affinity, private peer routes, ready client endpoints,
   and three-copy JetStream streams and durable consumer state. Verify quorum,
   reconnect, publish acknowledgements, redelivery and catch-up. Retain existing
   streams on supported conversions; use an explicit migration for incompatible
   singleton storage layouts. Channel integration's externally visible sends
   require durable idempotency before its replicas can be enabled.
2. **Blob storage:** three MinIO members with separate equal-capacity local
   filesystem volumes and one erasure-coded set, EC:1 on the pinned release.
   A single failed member leaves two data/write participants. The dedicated
   `/data/zon/blob-storage-ha` mount on each server must have a qualified
   filesystem; start with XFS, preserve the existing ext4 appliance data root,
   and never format a host disk implicitly. Retain the stable internal S3
   endpoint and scoped credentials. Validate reads, writes, lists, multipart
   uploads, deletion, healing and restoration while a member is unavailable.
   Existing standalone data must be transferred via verified S3 object-level
   migration to a new distributed set. Never mount a standalone raw MinIO
   directory as an erasure member or call a bootstrap-local tar a distributed
   backup. Qualify logical backup and restore before claiming retained-data
   conversion or complete recovery support. External S3 remains an independent
   deployment-provider option for cloud installations.
3. **Control plane:** two ready API replicas with shared PostgreSQL sessions,
   identities, revisions and audit state, and durable S3 objects for archives
   and metadata payloads. Keys remain shared Kubernetes Secrets. Cache and
   temporary state is pod-local, with per-node service logs. Audit every
   current RWO/hostPath dependency; serialize initialization and reconciliation
   and fence scheduled maintenance with shared leadership or durable locks.
   Only expose the multi-replica option after safe concurrency, migration,
   restore and host-bound operation semantics are demonstrated.
4. **End-to-end node loss:** independently remove each server in a disposable
   three-server installation, including the database and NATS leaders. Keep
   the stable endpoint reachable, exercise existing sessions and new login,
   unit/commerce operations and committed object writes during the failure,
   then return the server and verify convergence and data integrity. Record
   outage durations and any surviving singleton dependency. Qualify ingress,
   channel integration and any enabled host-bound or mini-app workloads before
   declaring complete application or appliance HA.

### Implementation status and qualification boundary

The opt-in three-server candidate now renders three NATS and MinIO StatefulSet
members on retained, separately classified local PVs. The installer requires
the signed chart support, checks the inventory, prepares host storage during
server enrollment and verifies the configured replica placement. NATS uses
the existing pinned server and three-copy identity streams; the shared SDK
preserves durable consumers and reconnects after broker loss. MinIO uses the
existing pinned image with EC:1, an XFS mount check and write-quorum readiness.

The control plane uses two or three replicas when both infrastructure modes
are selected. Shared PostgreSQL locks serialize schema initialization,
bootstrap identity and configuration work, metadata changes and audit-chain
writes. Uploaded metadata and completed audit exports use the internal S3
bucket, configuration archives use the same protected internal bucket by
default, and unfinished audit exports are resumed by surviving workers.
Each node receives the signed base metadata tree, with a read-only mount
in the API pod; extracted updates and temporary files are ephemeral caches.
Existing shared signing keys and service endpoints remain in use.

Local process-level qualification uses the pinned NATS 2.10.26 and MinIO
RELEASE.2025-05-24T17-08-30Z binaries. The broker test kills the stream
leader, publishes and acknowledges messages and verifies catch-up. The object
test kills one member, reads existing objects, writes new objects and
verifies the returning member. The control-plane test uses independent
replica data directories, disposable PostgreSQL, and MinIO to verify
concurrent audit writes, shared metadata, durable exports and survival of
the remaining API listener. Helm render tests enforce placement, PVC,
disruption-budget and replica contracts.

### Retained-data transition and recovery

An existing, qualified CNPG three-server installation can enable either
clustered messaging or distributed blob storage through the same
`install.deployment` YAML. The normal release coordinator selects the
coordinated upgrade even on an unchanged signed release when the deployment
policy changes. Enabling a storage mode promotes an application-only
refresh to the coordinated infrastructure upgrade. No K3s reset or database
provider replacement is involved. The dedicated XFS mount must already be
available on all three servers before a blob migration can start.

The migration stages signed images and validates the new local volumes on
each enrolled server. The bootstrap coordinator records an independent
migration journal and pauses the application Deployments. A non-serving
control-plane recovery pod mounts the original PVC read-only and uploads
local audit exports, configuration archives, and active/previous uploaded
metadata into the internal S3 bucket. It verifies their bytes without
modifying SQL records or signing keys. The original source storage remains
retained. Native JetStream snapshots include durable consumer state; S3 backup
captures object contents, keys, metadata, object and bucket tags, and bucket
policies. Versioned buckets and buckets with lifecycle rules are refused
until their recovery is qualified.

A logical recovery set contains the verified PostgreSQL dump, S3 objects,
JetStream snapshots, and original installation receipt. The installer
creates the clustered providers, restores the snapshot into the new
volumes, verifies the objects and stream/consumer state, and commits the
cutover journal before allowing application writers to resume. An interrupted
operation resumes the same journal and verified backup; after cutover it
reconciles the new providers without overwriting any new payments, messages or
objects. Previous singleton volumes and the control-plane PVC remain
retained. Existing volume resizing and downgrade remain separate operations.

The PostgreSQL backup command uses the same writer fence and portable S3 and
JetStream formats for singleton and replicated providers. Older pre-broker
backups retain their raw singleton blob archive reader. A confirmed in-place
restore records the exact application replica counts and first creates a
separate verified safety checkpoint. The recovery journal preserves the
source selection and replica counts across retries. An interrupted export
before provider mutation resumes the original applications. After the
checkpoint has been committed, writers stay paused until the requested
restore or its safety checkpoint is successfully applied. Runtime keys stay
on the appliance. Singleton development clean reinstall remains supported
with both verified raw and logical provider artifacts; fresh-appliance
recovery of runtime secrets and other host-local state still needs separate
qualification. Clustered infrastructure is fenced against factory reset.

Inventory-derived placement, DNS distribution, replica verification and
retained-volume preparation are shared by the supported one-server and
three-server topologies. The signed capability catalog determines enabled
application workloads. The deployment policy determines qualified providers
and requested replica counts. Storage preparation receipts record allocated
volumes independently of the installed provider policy, so a failed
preflight on one server cannot require a provider cutover on retry. The three
server limit remains an explicit qualification boundary for clustered
providers and embedded etcd; no node names or addresses enter the bundle.

The three-host physical node-loss drill, ingress failover, remaining singleton
dependencies and complete fresh-cluster disaster recovery remain separate
qualification gates.


### Remaining availability work and ingress delivery sequence

Use the same signed product capability catalog, deployment configuration and
verified server inventory for the remaining HA work. The optional
`deployment.availability: ha` preset requires the already qualified three-node
CNPG, clustered messaging and distributed blob provider modes. It defaults the
qualified application workloads to two replicas and Traefik to an inventory-
sized placement. Explicit per-workload resource and replica overrides remain
supported; workloads absent from the selected appliance profile are not added.
The preset selects qualified defaults while remaining singleton capabilities
continue to be visible as qualification gaps. A one-node install and an
omitted availability policy retain the existing defaults.

Ingress can also be selected independently using `deployment.ingress.replicas`
(one to the verified server count), including on an existing three-node
singleton-database installation. Preserve the existing TLS termination knob
(`install.tls_termination`) and protected Cloudflare tunnel token configuration.
The normal release loop reconciles the same policy on the bootstrap and all
peers, with no database or application data reset.

Phase 1 uses the bundled K3s Traefik chart configuration. Replicate Traefik
across distinct enrolled servers with rolling updates, a disruption budget
and ServiceLB on every inventory member. Preserve the singleton bootstrap
placement, cross-namespace routing and transfer timeouts. Each requested
Cloudflare replica uses the same signed connector binary and securely
transferred tunnel token. Keep the existing remotely managed localhost origin
contract. The physical failover drill on release 0.1.15 confirmed that both
surviving connectors could withdraw during the loss of a standby node even
while PostgreSQL remained writable. The previous ServiceLB path could select
an unavailable remote Traefik endpoint and the probe of the application root
could stall on an unavailable backend.

The connector now resolves the local Ready, non-terminating Traefik HTTP
endpoint and target port from the Service EndpointSlices. The existing
UID-scoped loopback NAT bridge forwards directly to that endpoint. It replaces
its NAT rules atomically, retains the last reachable endpoint across temporary
API errors, checks TCP ingress transport independently of application health,
and withdraws the connector after three consecutive failures. The installed
host service starts the connector again when the local endpoint is reachable.
The normal release verifier checks direct HTTPS on enrolled servers and the
connected connector count against the resolved ingress replica count. When an
explicit replica override leaves a server without Traefik, its installed
connector waits for local placement. This policy applies to every inventory,
including a single-server install. The public hostname, shared tunnel token
and Cloudflare dashboard origin stay the same.

When Traefik placement covers the inventory, the bundled ingress Service uses
local internal/external traffic policy; sparse placement preserves cluster
routing for direct node address access. Bound backend connection establishment
to three seconds, preserving response and transfer timeouts. Leave application
write retry semantics intact. Review method-scoped read retries after measuring
backend behavior under physical failover. The target is surviving connectors
remaining connected during a healthy standby-node loss, with public recovery
within seconds. Measure PostgreSQL primary recovery separately and confirm
acknowledged writes, session behavior and both Zonapps. Run single-node and
multi-node install/refresh verification through the same release entrypoint;
physical node-loss and optional VIP-holder loss require separate live drills.

Direct LAN/EC2 ingress exposes the verified server address targets for an
existing health-checked frontend. Optional `deployment.ingress.lan_vip`
selects a reserved IPv4 address for the LAN floating frontend. Omitting the
field uses each enrolled server address directly and requires no VIP or router
changes. When selected, the installer uses the
signed, architecture-pinned kube-vip image from foundation. The installer
validates the local subnet on each enrolled server and accepts
`deployment.ingress.lan_interface` when the default route is unsuitable.
A dedicated class-scoped Service forwards HTTP/HTTPS to local Traefik and
a controller on each enrolled server uses per-service election among local
endpoint holders. This
infrastructure DaemonSet in kube-system needs host networking and NET_ADMIN/
NET_RAW capabilities to manage the floating address and ARP advertisements.
The normal verification gate checks controller placement, the configured
Service address, exactly one address holder and HTTPS against the reserved
address. The dedicated Service explicitly configures the external IP so
forwarding is independent of ServiceLB status reconciliation. Physical L2 failover qualification remains a separate drill. In cloud environments an external health-checked load balancer may
use the same Traefik targets. Frontend selection belongs at installation time;
neither a provider endpoint nor a site-specific address may enter the
signed bundle.

#### Geo data API and channel integration delivery

The HA availability preset now selects two replicas of Geo and channel
integration when the appliance profile enables them. Both use the same
workload override and verified inventory placement policy, including
controlled rolling updates and disruption budgets. Explicit replica counts
remain supported. A standard one-node install keeps one replica.

Geo uses the existing PostgreSQL provider and serializes schema application
using the same transaction-scoped advisory lock in the chart initialization
and the API process. Snapshot list, export, load and deletion coordinate via
a shared PostgreSQL lock. A singleton with no shared target keeps its
private bootstrap-local snapshot directory. On the distributed blob profile,
Geo uses the appliance S3 service and the reserved `geo/zones` object prefix.
An existing explicitly configured external S3 target is retained. Multiple Geo
replicas require shared snapshot storage; the API never silently falls back to
node-local snapshots. Operators can independently configure an external target
even when the appliance-local blob provider remains a singleton.

On an upgrade from local snapshots to shared storage, the installer quiesces
the Geo deployment and copies every verified completed snapshot from enrolled
servers in sequence using the signed Geo API image. Snapshot IDs, account
ownership, timestamps and content digests are preserved, and the latest
verified current pointer is retained. A retry validates previously copied
objects and refuses conflicts. Local files are retained. The release loop
resumes forward after shared-storage cutover begins rather than rolling back
to node-local snapshot writers. The foundation bucket uses its configured
credentials in the Geo namespace; operator-supplied external credentials
remain separately scoped to their configured destination.

Channel integration shares a file-backed JetStream delivery journal. The
journal contains only hashed event identifiers, revisions, preparation leases
and delivery states, with seven-day retention. It uses the same broker replica
factor as the existing event transport and participates in the existing
JetStream logical recovery set. An exclusive existing OTP durable consumer
retains its acknowledgement position. Other replicas can serve signed
webhooks and stand by to acquire the durable when its active subscriber exits.
Readiness checks the journal and active subscriber. Preparation leases can
be reclaimed before sending; compare-and-set ownership prevents an old
worker from sending after takeover. An accepted or uncertain external send
is suppressed on redelivery, including after a broker or pod restart.
Explicit rate-limit/too-early responses may retry; a missing or uncertain
provider response, a crash after initiating a send, or a partially submitted
multi-message reply is recorded as uncertain or partial so the provider
is not called again automatically. The user may request a new OTP when needed.
Operator outreach remains a synchronous, deliberate send action; ambiguous
outcomes are identified in the service response and logs. The upgrade pauses
pre-journal channel pods before introducing the durable journal contract,
and does not roll back to a sender that cannot read existing delivery claims.

Local verification includes singleton and replicated chart renders,
transactional schema creation and snapshot lock contention against disposable
PostGIS, snapshot migration/retry/conflict checks, and the pinned one-node
and three-node NATS broker workflows. Physical three-node pod/node failure,
external provider reachability and full release-loop installation drills
remain necessary to qualify production availability.

Subsequent implementation order:

1. Qualify actual ingress failover and stable LAN/remote frontends (including
   the optional managed VIP path).
2. Qualify Geo data API with shared snapshot storage and serialized schema
   setup, and channel integration with durable cross-replica delivery
   deduplication/explicit ambiguous-send handling.
3. Qualify automation's scheduler, API and worker ownership/leases, and run
   host-specific agents on each applicable inventory node.
4. Qualify optional LAN DNS, artifact registry, model serving and individual
   Zonapps with the capabilities and storage requirements of their own profiles.
5. Perform physical one-node-loss/rejoin and recovery drills for each
   advertised HA profile, including active sessions and acknowledged writes.

No additional product profile is required for each combination of these
components. The availability evidence must identify still-singleton critical
dependencies. All existing platform source and signed bundle invariants,
including preloading for both online and offline build-host modes, apply to
each phase.

### Service-by-service rollout candidates

The original singleton baseline used `replicas: 1` for most application
Deployments. The qualified services now use the common workload policy. Several templates use `_helpers.tpl`'s `podNodeName` helper,
which the installer feeds through `placement.nodeName`, and several use
`Recreate` strategy. The top-level `replicaCount: 1` in chart values is not used
by the control-plane Deployment. The existing `appliance-ctl/internal/helm/readiness.go`
`WaitDeploymentAvailable` considers any positive available count sufficient.
Generalize chart schema, values, rendering, and install/upgrade checks together.

| Workload | Initial desired direction on an HA appliance | Prerequisites and constraints |
| --- | --- | --- |
| UI server | Two replicas | Verify session continuity, shared backend/keys, host log ownership on eligible nodes and rolling update. |
| Auth and application identity | Two each | Shared database/keys, schema initialization serialized, request/OTP/session handling and pool recovery. Local OTP socket mode is a single-pod test workflow; qualify event delivery for production. |
| Provider and offering services | Two each where required | Validate concurrent migrations, authorization, transactions, locks and business retries; prepare service log directories per eligible node. |
| Geo data API | Two when Geo is enabled in the HA preset | Shared SQL and snapshot target, serialized migrations and snapshot operations, distributed placement, verified retained-data cutover. |
| Control plane | One initially; two for HA-dependent routes | Current Deployment mounts an RWO data PVC, node-local metadata and logs. Audit all durable state, one-time bootstrap, scheduled/reconciliation work, login/session behavior and shared keys. Split singleton responsibilities from request-serving replicas where needed. |
| Channel integration | Two when channel integration is enabled in the HA preset | Replicated delivery journal, exclusive durable OTP consumer with standby takeover, cross-replica webhook claims and explicit ambiguous-send handling. |
| Automation runtime and job workers | One coordinator; independently sized worker capacity where supported | Existing automation runtime has local data/metadata and a Recreate Deployment. Qualify ownership, leader election or idempotency and independent workflow execution placement. |
| Zonapps | One or two per profile | All signed Zonapps use stateless or managed PostgreSQL storage and support concurrent replicas. |
| Host agent and LAN DNS | Per applicable node or qualified service endpoint | Current host-agent socket and DNS listener are host-specific. A host daemon or DaemonSet is appropriate for per-node work; a Deployment replica count represents shared service endpoints. Preserve local network management behavior. |
| Artifact registry and embedded blob storage | One while backed by current local RWO storage | Select a qualified shared object/storage backend and service-specific HA design. External S3 removes the embedded blob workload. |
| Inference and model serving | Per model/server capacity and hardware | Reuse the inference manager's existing CPU/memory/GPU scheduling and runtime catalog; model instances have their own configuration. |
| Traefik and CoreDNS | Two or more distributed instances as qualified | Maintain service availability and node/LB target health; assess actual DNS/ingress traffic and maintenance requirements. |
| CNPG and JetStream | Three for initial one-failure tolerance | Resolve replica/quorum durability independently from ordinary Deployments; five-instance/stream-copy policy separately qualified. |

### Placement on heterogeneous servers

The Kubernetes scheduler already compares each incoming Pod's CPU, memory and
extended resource **requests** with each eligible node's allocatable resources
and other assigned requests. Nodes may have different CPU, RAM, disk and GPU
capacity. Use observed `status.allocatable` and storage topology; the node
inventory need not specify nominal CPU/RAM or a fixed service-to-node map.

- Ordinary relocatable workloads should be schedulable on any suitable node.
  Use resource requests to express their needs. Resource limits bound runtime
  usage (memory limit can cause OOM kills; CPU limit can cause throttling).
  Initial resource requests should be measured and reserve enough headroom for
  expected peaks. Scheduler feasibility is based on resource requests and
  remaining allocatable capacity.
- Require hostname anti-affinity or hard topology spread for critical replicas
  that must survive a node outage, adding zone spread for AWS. Use preferred
  spread for lower-criticality or burst workloads where flexible packing is
  acceptable. The `spread` setting in the proposed config resolves into the
  chart's qualified Kubernetes affinity or `topologySpreadConstraints`; hard
  constraints can leave a pod Pending when only ineligible nodes have capacity.
  Avoid tying a normal service to a particular server name.
- Use node labels/selectors and required node affinity for real constraints
  (GPU, attached storage, a particular host socket or network interface).
  Use taints/tolerations only for deliberately reserved nodes. Keep local PV
  node affinity, per-node directory ownership and host paths explicit. A local
  PV remains bound to its storage node. Separate ordinary app scheduling from
  storage/host placement. Prepare required service log directories on every
  eligible node and verify safe concurrent logging during replicas/surge,
  preserving the operator-facing service log interface. A singleton relocatable
  workload can restart on another node, with an outage during detection and
  startup; that is a different availability objective from an active replica.
- For qualified replicated Deployments, configure rolling updates, sensible
  readiness/startup probes, graceful shutdown and PDBs based on the service's
  minimum available replicas. Example two-replica stateless service with
  `minAvailable: 1`, and rollout `maxUnavailable: 0`, `maxSurge: 1` if the
  third-pod request fits. PDBs protect voluntary evictions; failure tolerance
  must still be proven with node/AZ loss. Use PriorityClasses only where they
  help keep critical services schedulable under resource pressure.
- Kubernetes will place new/replacement pods onto feasible hosts; ordinary
  scheduling does not continuously move existing healthy pods to the currently
  least-used machine. Start with fixed configured counts, profile-driven
  resource sizing and evidence. Consider an opt-in bounded HPA for proven
  stateless services only when resource/load measurements justify it; give
  autoscaling a minimum that meets the selected availability objective and a
  maximum that the surviving cluster can actually sustain. Do not apply
  generic autoscaling to CNPG, JetStream quorum or single-writer workloads.

References: [resource requests and limits](https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/),
[pod topology spread](https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/),
[pod disruptions and budgets](https://kubernetes.io/docs/concepts/workloads/pods/disruptions/),
[horizontal pod autoscaling](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale-walkthrough/).

### Resource measurement and readiness evidence

The existing chart declares the following requests/limits per main application
container. These are configured defaults from `appliance-control-plane/values.yaml`.
Observed consumption and production sizing require workload measurements.

| Application workload | CPU request / limit | Memory request / limit |
| --- | --- | --- |
| Control plane | 250m / 1 | 256Mi / 512Mi |
| UI | 50m / 250m | 64Mi / 128Mi |
| Auth | 10m / 100m | 16Mi / 64Mi |
| Identity | 25m / 250m | 32Mi / 128Mi |
| Offering | 25m / 250m | 32Mi / 128Mi |
| Provider | 25m / 250m | 32Mi / 128Mi |
| Geo API | 50m / 500m | 64Mi / 256Mi |
| Channel integration | 25m / 250m | 32Mi / 128Mi |
| **Subtotal, one replica each** | **460m / 2.85** | **528Mi / 1472Mi** |

The subtotal omits K3s/system services, CNPG, NATS, object storage, ingress,
mini-apps, init containers, logs, other profile workloads, and runtime overhead.
For example, the current blob-storage container and Geo schema init container
have no explicit CPU/memory requests. Establish explicit measured requests for
such components before relying on preflight capacity estimates. Re-size the
CNPG operand and backup sidecars from representative database load, rather
than transferring the existing single-PostGIS resource allocation mechanically.
Account for the DB pool budget across every replica and rolling-surge pod;
current max open connections include control-plane 12, identity 10, provider 8,
offering 8 and Geo 8 per process.

For future authorized LAN qualification, start with the existing K3s Metrics
Server and Kubernetes scheduling/health evidence. The following are examples
of read-only inspection commands for a running test cluster:

```bash
sudo kubectl get nodes -o wide
sudo kubectl describe nodes
sudo kubectl top nodes
sudo kubectl top pods -A --containers
sudo kubectl get pods -A -o wide
sudo kubectl get deployments,statefulsets -A
sudo kubectl get events -A --sort-by=.metadata.creationTimestamp
```

Collect a time series during idle, startup/migrations, representative normal
and peak traffic, backup and a rolling update, then repeat after each possible
node outage. Metrics Server gives short-term CPU/memory samples; retain history
using a lightweight local collector or monitored load-test run. Include CPU
usage/throttling, memory working set/high-water marks, OOM kills, restart and
Pending reasons, disk I/O/capacity, DB connections and latency, NATS lag,
application throughput/error rate and p95/p99 latency, and AWS CPU credits if
applicable. Select requests/limits and replicas with measured headroom and
capacity to sustain the chosen service objective. Distinguish temporary start,
failover and steady-state resource use.

Capacity evidence has to cover each individual node and every allowed failure
scenario, especially loss of the largest node in a heterogeneous cluster.
Calculate allocatable capacity of surviving eligible nodes minus system,
DaemonSet and other workload requests, then verify actual per-pod scheduling
fit (including affinity, PVC topology and rollout surge). Account for all
containers, pod overhead and init-container peaks. A sum of cluster-wide RAM
is insufficient when a pod exceeds the capacity of every eligible node.
Require every declared critical service to retain its minimum useful capacity
and verify expected recovery of desired replicas. Flag a lower replicated or
pinned service as degraded/unavailable according to its measured objective.

Extend existing `zonctl` status/verify and release evidence to report desired,
updated, ready and available replicas, actual nodes/zones, requested CPU/RAM
versus allocatable capacity and pending/constraint reasons for every enabled
workload. Installation and upgrade gates should wait for the resolved intended
replicas, readiness and placement, rather than a single available pod. A
running cluster may report healthy, degraded or unavailable by workload while
still retaining etcd quorum; product claims follow the minimum required
service chain. Treat first-day profile selection and subsequent measured
configuration revisions as part of the same operator workflow.
[Resource metrics pipeline](https://kubernetes.io/docs/tasks/debug/debug-cluster/resource-metrics-pipeline/).

## 5. PostgreSQL first implementation

Use one CNPG Cluster for the shared PostgreSQL server, with a stable `-rw`
Service for every logical database connection. CNPG manages primary election,
streaming replication and fencing. Existing application credentials remain
Secret references in their current namespaces. Reconcile main database and
separate roles/databases/extensions with CNPG declarative resources or a
verified idempotent privileged bootstrap Job, gated before application startup;
keep runtime roles least-privileged. No workload hardcodes the current primary
pod name. Use server-side TLS and a trusted CA for application DSNs; verify
network policies for application clients, the operator, replication, backup
and DNS. Do not carry over the local `sslmode=disable` default into HA.

For the initial three-node configuration, the target CNPG CR shape includes
the following durability fields (verify the selected CRD/API at version freeze):

```yaml
spec:
  instances: 3
  postgresql:
    synchronous:
      method: any
      number: 1
      dataDurability: required
      failoverQuorum: true
```

Require a successful commit to be durable on the primary and a standby; allow
writes with two healthy database members; block writes if no synchronous
standby remains. Quorum failover prevents unsafe promotion when the surviving
replica cannot be proven sufficiently current. Test the actual partition and
promotion behavior, including when the Kubernetes API loses quorum. A refused
promotion or stalled write is an expected durability-preserving result in an
unsafe state. An unknown commit outcome is still possible if the connection
breaks while returning a successful commit response. Do not replay mutations
blindly; reconnect pools and use operation-specific idempotency/transaction
retry behavior. [Replication](https://cloudnative-pg.io/docs/current/replication/),
[failover quorum and partition examples](https://cloudnative-pg.io/docs/current/failover/).

For the five-instance durability policy, resolve `instances: 5` and synchronous
`number: 2` with the same `required` durability and failover quorum settings.
Verify two-failure and 2/3 partition behavior before claiming that policy. All
replicas require distinct hostnames; spread across available AZs using balanced
zone placement (three nodes: 1/1/1; five across three AZs: 2/2/1) and confirm
that losing an AZ leaves the required synchronous/failover quorum. Do not
require five distinct AZs for five servers. Use independent PVCs with
`WaitForFirstConsumer` binding. For LAN, qualify node-local persistent volume
provisioning and stable node ownership/permissions (a local disk cannot move
when the node is lost; CNPG rebuilds a replica on an eligible replacement).
For AWS, use the self-managed EBS CSI driver, encrypted gp3 PVCs with retention
and expansion, appropriate driver identity, correct AZ/region and EC2 metadata.
An EBS PV is bound to an AZ; PostgreSQL replication handles AZ failure. No
additional replicated disk layer is required for this database. Validate host
security exceptions for CSI separately from Restricted application namespaces.
[Self-managed EBS CSI prerequisites](https://github.com/kubernetes-sigs/aws-ebs-csi-driver/blob/master/docs/install.md).

Use CNPG Barman Cloud Plugin for continuous WAL archiving, scheduled physical
base backup and PITR. Plan 30-day retention, monitoring, protected encryption,
conditional restore into a new CNPG Cluster and independent backup storage.
Keep logical export/import for explicit migration and service-level recovery;
replace hardcoded StatefulSet exec assumptions with a provider-aware operation
that selects a writable primary or uses a verified client job, and protects
all four databases and credentials. Coordinate DB backup with etcd snapshots,
tokens, object data and product keys/configuration per recovery-set policy.
Test recovery onto fresh hosts, not just dump creation.
[CNPG Barman Cloud concepts](https://cloudnative-pg.io/plugin-barman-cloud/docs/concepts/).

## 6. Remaining production dependencies

- **K3s and ingress:** generalize the current staged server workflow to the
  signed inventory size. Add stable
  optional API DNS/L4 front end and TLS SAN while preserving direct-address
  checks. Replicate Traefik and configure independently healthy node targets;
  LAN can use an operator-provided front end or qualified LAN VIP, AWS a
  provisioned multi-AZ load balancer. Preserve product/audience hostnames and
  certificate behavior. Keep peer/API access on private authorized networks.
- **NATS:** configure cluster route discovery/headless Service, peer ports and
  policies, inventory/policy-derived persistent members across failure domains,
  and readiness that verifies membership and JetStream health. Extend the
  messaging SDK stream contract so all critical producers/consumers reconcile
  the resolved desired replication factor (RF=3 initially, RF=5 for the
  later two-failure policy) and detect mismatched streams. Prove migration without deleting messages.
  Move OTP/webhook deduplication to durable/shared handling before multi-replica
  operation; account for an externally accepted send with a lost local ACK.
- **Object data:** external S3 mode must suppress embedded blob deployment and
  associated waits/storage ownership checks, preserve file/archive/video/Geo
  functionality, and use scoped rotating credentials. Prefer AWS workload
  identity with a supported self-managed-K3s mechanism; EKS-specific identity
  integration cannot be assumed. Scope cloud egress to explicitly selected
  service endpoints. LAN uses local or independent S3-compatible storage and
  remains operable with public internet disconnected. Keep S3 backups outside
  the appliance and independent of its application object credentials.
- **Application pods:** review each service's pool bounds, migrations,
  readiness, retries, sessions, in-memory state, leader election, workflow and
  scheduled jobs, credential handling, and shutdown. Only enable replicas for
  components with verified shared state and safe concurrency. Audit mini-app
  per-app PVCs, host-agent/local functions, logs, Geo snapshots, workspaces,
  registry data, metadata and inference/model volumes separately. Preserve
  operator-visible `/data/zon/logs/<service>` permissions on every eligible
  node; plan for inspection during node outages. Host-local functions must
  advertise their node dependencies. Full appliance HA requires an explicit
  decision for each durable capability, including registry and workflows.
- **AWS provisioning:** add a separate Terraform module after the LAN contract
  works. Provision VPC, three private subnets/AZs and an inventory-driven number
  of ARM64 Ubuntu servers (three for initial production),
  appropriate peer/security-group rules, optional stable API front end, public
  HTTPS front end, CSI identity and separate application/backup buckets. Output
  the ordinary install inventory and provider inputs. Keep the signed artifact
  and K3s/Helm lifecycle owned by Zon; infrastructure provisioning does not
  install an alternate product stack. No billable apply during planning.
- **Capacity:** candidate 3 × t4g.medium provides 6 vCPU and 12 GiB memory total,
  falling to 4 vCPU and 8 GiB before OS/K3s reservations after one node fails.
  Measure requests and real peak memory, CPU credit consumption, disk/WAL and
  inter-AZ latency/traffic for all enabled components. 8 GiB nodes are the
  next sizing experiment if the two-survivor capacity gate fails. Do not
  infer that inference/large models or the full pack set fit this envelope.

## 7. Implementation order and owners

| Slice | Work and ownership | Exit evidence |
| --- | --- | --- |
| 0. Compatibility | `appliance-release` pins and `appliance-code`/`appliance-ctl` compatibility inputs; inventory actual K3s, Traefik, CNPG, PostGIS, Barman and CSI version candidates and image architecture coverage. | Published compatibility evidence recorded; later signed-version matrix and single-/three-server substrate qualification on the candidate; defined fresh and upgrade scope. |
| 1. Deployment contract | Product-owned signed profile/schema/defaults (`appliance-code`); typed selection, inventory, per-workload replica/resource/placement policy, receipt, validation and lifecycle (`appliance-ctl`); existing config parsing, example and orchestration wiring (`appliance-release`). | Existing config and receipt compatibility; one-/three-/five-node fixtures with shared loops/quorum policy; heterogeneous resource and workload override fixtures; a new appliance profile resolves without deployment entries and a new ordinary workload inherits one replica; fail-closed invalid mode, missing pack, conflicting inventory and provider inputs before host mutation. |
| 2. Database provider and bundle | Canonical chart/role/extension/DSN integration in `appliance-code`; shared packaging and `deps/` seeds in `appliance-release`; verified selection/preload, CRD/operator installation, readiness and credential replication in `appliance-ctl`. Retain singleton path and add external-provider validation. | Helm render/schema/policy test, architecture checks, both online and seeded offline exports with matched platform digests, install in a disposable LAN cluster with public egress denied. Optional one-instance CNPG test harness before three-instance qualification. |
| 3. PostgreSQL availability and recovery | CNPG cluster config, backup plugin, provider-aware recovery, migration and diagnostics across product and ctl; runner health and fault evidence. | Three distinct healthy instances, synchronous WAL policy, acknowledged transaction survival, blocked unsafe writes/promotion, stable endpoint reconnect, verified backup/PITR and restore. |
| 4. Production application | Messaging, external blob and ingress, service concurrency and storage audits; preserve single-node settings. | NATS quorum/redelivery, qualified per-service replica and placement policy, application functional checks through one stable endpoint after any node fails, application data and authorization intact. |
| 5. AWS and operations | Terraform provisioning and config output, EBS CSI integration, scoped identity/egress, resource budgets; member replacement, lifecycle fences, substrate rolling upgrade and complete recovery. | Three-AZ fault tests and clean-cluster recovery, two-node capacity, version upgrade/rollback, controlled replacement. |
| 6. Release qualification | Existing release runner and installed/client verification extended with explicit HA evidence; additional current profiles and full pack publication. | Profile matrix, both architectures and source policies, single-node regression, no known producer/consumer mismatch, operator runbooks and measured RPO/RTO. |

Each slice must be coherent across producers and consumers. Bundle path:
upstream pins/seed → export OCI archive and platform digest → product
release-input → signed pack manifest → verify/preload/tag on every eligible
node → selected `zonctl` values → Helm/operator → actual workload image and
service endpoint → installed evidence. Every new image/file, including
operator init/sidecars, plugin, CSI controller/sidecars and CRDs, requires a
pinned online input, LAN seed and offline remap, release validation, and no
install-time upstream input. Do not change existing frozen artifact digests
without establishing matching online/offline export evidence. Add any required
infrastructure delivery pack to signed selection based on deployment profile,
independent of product capabilities, or include the infrastructure artifacts
in the common foundation after measuring packaging impact. Decide during slice
1, with tests for missing and unselected dependencies.

## 8. Acceptance matrix and go-live gate

Run the following on disposable installations before using real production.
All real-host executions require explicit current-turn authorization and fault
injection must use isolated test infrastructure. Preserve normal local API
verification opt-in (`--verify-local`) and run existing installed checks during
ordinary release flows; run disruptive fault tests as a separate qualification.

| Test | Required result/evidence |
| --- | --- |
| Single node | Current profiles with the legacy config, fresh install, resume, workload upgrade and supported recovery; same credentials, routes and feature behavior. |
| LAN multi-node | Initial three-node and future five-node qualification: cold install, interrupted stage/finalize and rerun, one live schedulable server per inventory slot, etcd voting membership, direct API endpoints, no public upstream access. Verify membership and majority dynamically, including two losses for five nodes. |
| PostgreSQL | Policy-derived PVC/instance count across nodes/zones, exactly one primary, healthy streaming standbys, sync quorum, correct roles/extensions and TLS; fail primary pod, power off nodes up to the selected tolerance, isolate primary, and exceed the required standby loss; prove acknowledged data survives and unsafe operations stop. |
| Recovery | Base backup and WAL continuity, PITR before/after a sentinel transaction, restore all logical databases and app credentials into a clean cluster, object and etcd state recovery; record RPO/RTO. |
| External database | Complete installation with compatible external DB resources, no embedded DB/operator workload, valid credentials and TLS, correct role isolation and app traffic. |
| NATS | Policy-derived peers and stream/consumer RF, publish and consume through the selected member-loss tolerance, redelivery and deduplication checks, recovery of stream replicas. |
| Application | Login for all configured audiences, provider and offering workflows, Geo reads/writes, mini-apps, OTP/event delivery and webhook integrity, data persistence during failover; no authorization drift. For other profiles exercise their enabled files, artifacts/builds, DNS, video and inference paths. |
| AWS | ARM64 image closure, private peer traffic, actual AZ labels and volumes, load-balancer health/endpoint continuity, application S3 and independent backup bucket, AZ loss, node replacement and restored quorum. |
| Lifecycle/sizing | Rolling maintenance/upgrade and documented rollback, storage ownership including service logs, capacity with any one node absent, latency and CPU credits under representative load. |

Record separate Kubernetes, database, messaging, ingress, recovery and
capability-level availability evidence. Before claiming production readiness,
run the AWS N-1 acceptance and demonstrate sustained application availability,
acknowledged-write survival and independent recovery. Agree acceptable database
and application outage durations and disaster-recovery RPO/RTO before the
qualification runs, then record measured results separately from the database
synchronous-commit durability target. Preserve single-node supported defaults
and qualify the initial three-node installation and later five-node installation separately.

## LAN CNPG candidate integration

The database-only candidate is selected independently of the appliance profile.
The default deployment profile remains `single-node-postgres-v1` and the
default build retains the soaked K3s pin. Build the candidate with
`K3S_VERSION_OVERRIDE=v1.36.8+k3s1`. It includes the pinned CNPG operator
chart and both digest-pinned OCI images in the signed foundation pack. See
[offline dependency seeding](../offline-build-deps.md) for the matching
candidate inputs.

Select the candidate on a fresh LAN inventory using the install configuration:

```yaml
install:
  deployment:
    profile: cnpg-postgres-v1
    environment: lan
    database:
      storage_class: zon-local-ha
      storage_size: 24Gi
```

The database instance count and static retained local PVs are derived from the
validated server inventory. The current embedded-etcd topology supports one
or three nodes. The CNPG chart supports larger odd counts for future topology
qualification. Each server requires a dedicated, appropriately sized local
filesystem at `/data/zon/cnpg-postgres`; the PVC size is a scheduling capacity
declaration and is not a filesystem quota.

The installer deploys the operator and waits for its CRDs before applying the
database cluster. Readiness requires all database instances ready on distinct
inventory nodes and a current primary. Existing application workload defaults
and per-workload resource override semantics continue to apply.

Coordinated recovery exports logical PostgreSQL artifacts from the observed
writable primary and verifies them using the bundled PostgreSQL verifier.
Fresh same-provider recovery restores into the reconciled databases before
application startup. The retained data directory and staged storage policy
prevent implicit reuse of a previously populated volume. Changes to the
database provider, operand/operator image pins or volume size require
separate migration or upgrade qualification.

Qualification still requires online/offline candidate export digest parity,
a disposable single-server regression and CNPG install, a three-server LAN
install with failover and backup/restore drills, and subsequent AWS storage
and cross-AZ qualification. Continuous WAL/PITR and automatic provider
conversion remain separate workstreams.

## Automation runtime, durable workers and host agents

Automation is a signed appliance capability. The existing runtime invokes
signed automation documents, including the audit-export operation, and
performs periodic audit checkpoint and retention work. The profile does not
introduce additional automation capabilities or a general cron engine.

- On PostgreSQL-backed appliances with automations enabled, the control plane
  and runtime use the same audit, operation and metadata records. Export
  results and custom metadata archives live in the appliance-internal bucket.
  A standard single-node installation uses one runtime with the singleton
  providers. The HA availability preset uses two distinct runtime replicas
  with CNPG and distributed blob storage. The existing
  `deployment.workloads.automation-runtime.replicas` accepts one to three
  replicas subject to provider and inventory capacity.
- Workers take a non-blocking transaction-scoped lock on an operation ID.
  Interrupted transactions remain eligible for retry. Every export attempt
  writes to its own object key, and the committed operation selects the
  successful result. Periodic maintenance uses a transaction-scoped lock and
  a database checkpoint, so concurrently starting replicas share one cadence.
- Before converting an installed SQLite-backed automation runtime, zonctl
  quiesces the old workload, mounts its retained claim and metadata directory
  read-only, and runs the signed migration command. It verifies a consistent
  SQLite backup and successful export objects in shared storage, copies active
  and previous metadata records and operation IDs, and commits a durable
  migration checkpoint. Completed legacy exports retain their original
  bytes. Incomplete exports resume against the authoritative shared audit
  chain. The old independent audit chain remains in the verified SQLite
  snapshot and retained claim. After cutover begins, retries converge forward
  rather than starting an old writer. No data deletion is required.
- Host capability remains profile-selected. Each enrolled server gets one
  native host daemon and a non-root HTTP adapter bound to its local socket.
  Each adapter has a separate Service and is pinned to its inventory node.
  Existing host routes default to the bootstrap server. Authorized console
  callers may pass the enrolled Kubernetes node name in the `node` query
  parameter to target that server. Unknown or unreachable hosts return an
  error. The system backup endpoints retain bootstrap targeting. Existing
  peer Wi-Fi and mDNS state survives daemon updates; initial peer setup does
  not enable the bootstrap appliance mDNS alias.
- Stage and application refresh prepare peer metadata, daemon packages,
  signed binaries and host-local log directories before rollout. Installer
  checks verify node-specific host adapters and Services as well as distinct
  runtime replica placement. Host-agent resource overrides apply per instance.

Qualification includes one-node and three-node chart rendering, shared
operation claiming and worker interruption/recovery, legacy database and
export migration including reruns, download from a different replica, and
explicit host routing with a failed peer. A disposable physical multi-node
cluster is needed to measure node-power-loss recovery and validate real
host networking operations.


## Portable recovery implementation

The encrypted v2 recovery set is the independent appliance recovery path. It
captures the quiesced logical PostgreSQL, object and JetStream data, appliance
identity and required keys, supported persistent PVCs and bootstrap-owned host
trees, plus the native etcd snapshot and server token. Artifacts are authenticated
and checked before restore. The same install YAML accepts `recovery_set_path`
and `recovery_key_file` for a fresh inventory; the installer uses the configured
single-node or three-node storage providers and gates workload startup on import.
An import journal binds retries to the same set and cluster and prevents replay
after writers have started. Use the original signed bundle, mini-app and metadata
inputs during recovery. Existing same-appliance logical migration remains on its
legacy format.

Qualification requires restoring an independently stored set onto fresh one-server
and three-server installations, checking application identity, accounts, payments,
mini-app state, object content, durable messaging, and restarting each node in
turn. This physical exercise remains a deployment qualification step. Native
same-cluster etcd restore, independent external Geo storage and continuous WAL/PITR
need their own provider-aware procedures. See the operator guide for the backup
and release configuration commands.

### Sequential failover qualification

Separate provider endpoint readiness from restored storage redundancy. The local
three-member MinIO drill showed that an object acknowledged during a one-member
outage can become unavailable if a different member is stopped before the first
member heals. Require explicit healing completion and verify all objects before
proceeding to the next one-member-loss scenario. The NATS drill waits for both
stream followers to be current with zero lag before faulting another member.
A planned appliance reset can now preflight a portable set on every enrolled
server and retire only its verified provider storage, retaining the filesystem
mountpoints for fresh recovery. Perform that reset only after the independently
stored recovery set has been verified and source writers are stopped.

### Physical LAN recovery qualification, 30 December 2026

The `application-core` profile on the three enrolled AMD64 LAN servers was
qualified with encrypted recovery sets stored independently of the appliance.
The original appliance identity, database tables, appliance keys and mini-app
content were compared across the restores. The verified backup before each
reset included the data acknowledged before application writers were fenced.

The original CNPG deployment was recovered onto a fresh singleton, and that
singleton survived a physical reboot. The full HA candidate subsequently
restored onto three fresh servers with clustered NATS, distributed MinIO and
CNPG. The trial uncovered retry defects in recovery prerequisites, PVC root
metadata, Geo migration readiness and namespace ownership, and stale ServiceLB
pod addresses after server enrolment. These defects were corrected in the
installer and product sources. The original signed release's build receipt is
also retained with its archive so recovery verification can use the matching
platform revision after the source pins have advanced.

The physical node-loss drill used `0.1.12-ha-recovery.20261230`. Each server
was rebooted with K3s temporarily disabled and then re-enabled after the outage
checks. Two etcd servers remained Ready, the surviving SQL primary accepted
new writes, and both object and message providers acknowledged writes and
returned every earlier fixture. Public authentication returned the expected
anonymous HTTP 401 and the public UI returned HTTP 200 during each outage.

| Server temporarily unavailable | Time to verified reads and writes from drill start | Time to verified three-member convergence |
| --- | ---: | ---: |
| `192.168.1.155` (bootstrap and initial PostgreSQL primary) | 157.6 s | 197.8 s |
| `192.168.1.153` | 138.0 s | 196.4 s |
| `192.168.1.152` | 142.8 s | 183.8 s |

The timings include the scheduled reboot, node-loss detection, fixture
verification and, for convergence, re-enrolment and storage healing. They
measure this test procedure and are useful for qualification of the same host
class. The drill confirmed physical object shards on all three servers after
healing, current JetStream replicas, the preserved durable acknowledgement and
the four PostgreSQL fixture tables. The signed installed HA gate and public
client verification passed again after the servers returned.

The corrected `0.1.14-ha-recovery.20261230` release upgraded the live HA
appliance through the coordinated release workflow, and a fresh singleton
recovered its full HA recovery set without manual intervention. Recovery
converted JetStream replication from three to one and retained the original
appliance identity, managed Geo snapshot location, keys and mini-app content.
All seven acknowledged test records survived, and the recovered singleton
accepted an additional write to every data provider.

The eight-record singleton recovery set was then restored onto the three fresh
servers through the normal release workflow with the same corrected signed
release. The installer automatically replaced the third server's stale
ServiceLB pod with one in its current PodCIDR. Installed health, signed HA and
public client checks passed. The audit found no missing tables or reduced row
counts, and verified every fixture, appliance key and mini-app file. A separate
run of the corrected signed Geo migration on this cluster reproduced the
connection refusal and recovered on its next attempt. This migration exercised
the managed bucket against the restored appliance's empty local snapshot
history.

The two bundled mini-apps remained pinned to the bootstrap server's local
volume. Their endpoints were unavailable during that server's outage, and
their data was present after it rejoined. Continuous mini-app availability
requires each mini-app to adopt an appropriate replicated persistence and
concurrency model. The trial used an independent file-backed XFS volume on
each physical host. Dedicated storage hardware and other appliance profiles
require separate qualification. Authenticated customer and provider mini-app
checks require their corresponding test sessions.

## Zonapp HA and managed persistence

Zonapps use the same deployment profiles as the foundation. Business schemas,
authorisation and background work are application owned. The platform provisions
durable storage and controls workload lifecycle.

1. Require every signed Zonapp to declare `storage: stateless` or
   `storage: postgres` and `replicaSafe: true`. Run one replica in the singleton
   profile and two replicas on distinct enrolled servers in the HA profile.
2. Water Can is stateless; its business records live behind platform APIs.
   Prepare its runtime logs on every eligible server.
3. Provision a dedicated database and least-privilege login for each managed
   PostgreSQL Zonapp. Use the writable endpoint of local PostgreSQL or CNPG
   selected by the profile. Inject the app-specific Secret and permit only
   the required network access. Apps initialize their own schema idempotently
   at startup, coordinating concurrent replicas through the database.
4. Bills uses PostgreSQL for its invoices, schedules and payment references.
   Database transactions and uniqueness constraints prevent duplicate recurring
   occurrences. No app-specific persistent local volumes are part of the
   storage contract.
5. Include managed Zonapp databases in the authenticated logical recovery set.
   Fail verification when a declared database is missing. Recreate isolated
   credentials on the fresh appliance and restore all logical data before any
   app writers start. Retain databases belonging to temporarily unselected apps.
6. Qualify fresh single-server and three-server installations, portable recovery
   in both directions, authenticated customer and provider workflows, and every
   individual server outage. Verify data and continued availability, then restore
   redundancy before the next outage.

Future app-scoped object storage will use the existing replicated object-store
provider and separate bucket credentials.

### Qualification

The dedicated kit and Zonapp artifacts are published separately from the
platform release. Candidate versions are kit 1.0.39, Water Can 0.1.37 and Bills
0.1.23. Physical qualification requires a signed release containing those
artifacts. Local verification exercises profile-based chart rendering,
database login isolation, fresh Bills schema initialization, recurring billing
and payment workflows, and portable PostgreSQL recovery in both provider
directions. Physical fault injection and live signed recovery are separate
qualification gates.

## One inventory-based deployment architecture

Use embedded etcd and the same provider/workload architecture for every
qualified inventory. The inventory describes eligible servers. Availability
is a policy preset, with explicit provider and workload replica settings
available for controlled overrides. Do not use a separate architecture for
an inventory containing one server.

Implement in this order:

1. Resolve desired replica counts, provider modes, placement and durability
   from the deployment configuration and verified inventory. Keep the present
   physical qualification envelope of one and three active servers until a
   wider inventory has been exercised. Treat node counts as capacity and
   quorum inputs rather than deployment identities.
2. Use CNPG on fresh embedded-etcd installations with signed CNPG artifacts,
   including a one-instance database. Use the same writable service,
   retained volume provisioning and database connection contract.
3. Use a common NATS StatefulSet and retained-volume layout. Resolve route
   membership and JetStream replica factor from policy. Use one blob-storage
   StatefulSet with a stable storage layout; select standalone or distributed
   object-store operation according to its qualified storage policy.
4. Apply the resolved workload placement and replica policy to platform and
   Zonapp services, ingress, CoreDNS and per-host adapters. Prepare node-local
   resources on eligible hosts independently of the number of running replicas.
5. Use the destination provider policy for backup, recovery, readiness and
   placement checks, including stream and consumer membership. Preserve data
   and fail closed when a requested placement or storage operation is not
   qualified.
6. Verify one- and three-server plans, signed chart rendering, provider
   integration, fresh installations and portable recovery in both directions.
   Physically qualify node failure and service continuity before widening the
   supported inventory envelope. Preserve the separate signed Zonapp publishing
   workflow.

Provider-specific durability constraints remain explicit: an etcd inventory
must satisfy the qualified quorum rules; distributed object storage needs
a qualified disk layout and erasure configuration; a one-member PostgreSQL
cluster does not wait for a synchronous standby. Deployment policy selects
these requirements rather than choosing a different application model.

### Common configuration and release selection

The normal fresh bundle uses the already pinned CNPG-compatible K3s substrate.
Every fresh inventory resolves the same CNPG provider and retained broker and
object-storage StatefulSets. The standard availability preset gives the broker
and object store one member. The HA preset explicitly selects clustered
messaging and distributed object storage. Database instances follow the
verified inventory in either preset.

```yaml
install:
  deployment:
    profile: cnpg-postgres-v1
    availability: standard
    database:
      storage_size: 8Gi
    messaging:
      mode: standalone
      storage_size: 2Gi
    blob_storage:
      mode: standalone
      storage_size: 8Gi
```

For a qualified redundant inventory, use `availability: ha`,
`messaging.mode: clustered` and `blob_storage.mode: distributed`; provider
membership follows the inventory. The same storage classes, service names,
workload kinds and node ownership apply in both configurations. Distributed
MinIO additionally requires a dedicated XFS volume on each eligible server.
The standard storage defaults are 8 GiB for PostgreSQL and object storage and
2 GiB for messaging, allowing the existing foundation disk baseline to be used.
Distributed blob storage keeps the 100 GiB default and clustered deployments
retain the 24 GiB database default. Every capacity can be overridden and the
installer checks available space.

Retained provider membership changes and conversion from earlier local
storage layouts require a verified logical recovery onto a prepared
destination. Existing signed receipts retain their provider selection for
application refreshes, and the coordinator selects the installed K3s pin.
This avoids silently changing a running appliance's storage layout or
attempting an unsupported Kubernetes version jump. Fresh recovery uses the
destination policy and the portable logical recovery set.

Physical qualification must exercise fresh signed one- and three-server
installs, cross-inventory recovery, bootstrap-node outage and return, and
compare recovered PostgreSQL, S3, JetStream and Zonapp contents. Local render
and lifecycle tests cannot certify these results.

### Local verification evidence

- Helm renders the same retained broker and object-store StatefulSets for
  one server, a standard three-server inventory and a three-server HA
  inventory, with the corresponding CNPG cluster and eligible workload
  placement.
- Local PostgreSQL 16 provider integration restores platform, provider,
  offering and Zonapp databases through the common CNPG backup/restore
  commands and checks record bytes and database-access isolation.
- The pinned NATS and MinIO binaries restore logical backups between one
  and three members in both directions. Sequential tests stop and return
  each of the three members, checking acknowledged messages, durable
  acknowledgement positions, object bytes and metadata, and healed
  membership before further failure injection.
- Release, installer and product repository verification gates cover the
  signed input pairing, inventory validation, lifecycle tests, chart
  rendering and application API contracts.

These are local and process-level results. Real Kubernetes node recovery,
ingress continuity and synchronous PostgreSQL failover still require the
fresh signed-appliance qualification run.
