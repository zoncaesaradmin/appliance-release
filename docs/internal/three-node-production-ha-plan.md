# Production multi-node deployment and PostgreSQL HA

Status: the current signed `application-core` release has passed the three-node
LAN application-layer failover qualification, including asymmetric partitions.
The [production readiness review](#2027-01-01-production-readiness-review) records
five follow-up items, deferred until production preparation and qualification.
The inventory-driven deployment contract covers
the qualified one- and three-node sizes; other sizes require their own
qualification. Three-AZ AWS production qualification remains outstanding.
This extends [the embedded-etcd transition plan](../three-server-etcd-transition-plan.md)
and [the PostgreSQL deployment-profile plan](postgresql-deployment-profile-plan.md).
For the next topology contract, the inventory-driven design below supersedes
the earlier fixed one-/three-server design; existing signed v1 releases retain
their original contract.

> Current architecture and default release selection are recorded in [One
> inventory-based deployment architecture](#one-inventory-based-deployment-architecture).
> Earlier candidate and singleton references below record the preceding phases.
> The approved direction for cloud infrastructure and continuous delivery is
> [AWS production deployment and CD](#aws-production-deployment-and-cd).
> The existing public single-node EC2 installation remains the cloud test
> configuration. The private three-node AWS configuration is the production
> qualification target. AWS infrastructure and automation are proposed work.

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

| Selection | Existing single node (LAN or public EC2 test) | Three-node LAN | Three-AZ AWS production |
| --- | --- | --- | --- |
| Product profile | Current selected profile | Same | Same |
| K3s | One active embedded-etcd server | Three active embedded-etcd servers | Three active embedded-etcd servers |
| PostgreSQL | Existing single PostGIS primary | CNPG, one primary and two standbys | Same CNPG topology |
| Database volumes | Existing static local volume | Three separate local volumes with node affinity | Three independent encrypted gp3 volumes |
| Object storage | Existing local S3-compatible server | Existing server for functional tests; independent HA S3-compatible service for availability qualification | Qualified distributed blob provider initially; optional external application S3 after provider qualification |
| JetStream | One server, single-copy streams | Three servers, three-copy critical streams | Same |
| Ingress | Existing direct appliance endpoint, Cloudflare proxy optional for EC2 | Three ingress replicas/targets with a lab front end | Shared regional IPv6-public ALB with private IPv4 targets, three Traefik replicas |
| Backups | Existing recovery contract | Independent LAN storage/bucket | Dedicated S3 backup bucket |
| Administrative access | Direct SSH to configured address or alias | Private LAN SSH | EC2 Instance Connect Endpoint for interactive debugging |
| Release delivery | Existing distributor or SSH/SCP from devhost | Existing distributor or SSH/SCP | Private S3 release staging and on-demand private deployment runner using the existing SSH/SCP transport |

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

AWS install example (future external application-object-storage variant, using
provisioned private addresses and actual region/zone labels in the inventory).
The S3 release bucket in the production CD design is independent of this
optional application storage provider. See the [AWS configuration and handoff
contract](#configuration-and-inventory-handoff) for the existing single-node
test case and the first production runner's configuration:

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
to three seconds, preserving response and transfer timeouts. The subsequent
three-node release and physical drill measured zero Cloudflare HTTP 530 responses
in 1,928 public requests, and both surviving connectors remained ready during
all three outages. Public routes stabilized after 92, 111 and 54 seconds for
the three nodes respectively. The standby outage preserved database writes but
produced intermittent Water Can timeouts while a failed endpoint was still
listed. Both channel-integration replicas also became unready during that
outage while the identity stream and delivery-journal stream retained leaders.
No acknowledged data was lost; all replicas eventually recovered.

#### Messaging client and backend routing recovery

Use one shared messaging reconnection policy for every deployment profile. The
SDK was using the NATS client defaults of a two-minute heartbeat and two
outstanding pings, allowing a silent network failure to persist for up to six
minutes. Use five-second client pings, two allowed outstanding pings (detection
on the third unanswered ping), one-second reconnect wait with existing jitter,
and unlimited reconnects. Retain the verified broker connection URL, NATS
server discovery, the durable consumer identity and the existing KV revision
ledger. Readiness continues checking real JetStream availability. Qualify
recovery of a long-lived journal client on a blackholed socket, reconnect after
a broker restart on a one-member deployment, and durable message/ack and KV
claim preservation on a replicated deployment.

For replicated HTTP backends, use Traefik's built-in per-server passive health
checks with a ten-second failure window and two failed attempts. Derive
enablement from each resolved workload replica count, including replica-safe
Zonapps; a sole backend retains ordinary Kubernetes readiness. Bounded read
retry policy uses three total attempts, a 100ms initial interval, and a
six-second retry budget for explicitly scoped GET/HEAD routes. Preserve the
original route and its priority, authentication, credential stripping and
path rewriting for writes; attach read retries after the original middleware
chain. The generic control-plane API retries only its session read endpoint;
large file transfers, streaming/inference paths, webhooks, and mutation routes
retain their original request handling. No extra infrastructure or deployment
configuration is required. Keep Kubernetes node-monitor and database quorum
settings intact while qualifying these improvements.

On multi-node inventories, bound backend TCP connection establishment to
750ms. The former three-second dial timeout exhausted the entire public
three-second request deadline before a retry could reach a healthy replica.
Single-node inventories retain the three-second dial timeout. For replicated
static UI, static Zonapp assets and the exact session GET/HEAD endpoint,
use a route-specific transport with a one-second response-header timeout and
a 2.5-second retry budget. Retry HTTP 504 on these reads as well as connection
errors, so a backend that accepted the connection and then stopped responding
can be bypassed. Ordinary API reads retain their existing six-second
connection-retry policy. Mutations, authenticated middleware ordering,
streaming and the 30-minute bundle transfer timeouts retain their existing
behavior. HTTP 503 during database primary election remains a separately
measured availability outcome.

Targets are delivery-journal reconnect within 15–20 seconds, rapid unhealthy
backend suppression with bounded recovery of read requests, and uninterrupted
surviving Cloudflare connectivity. Measure PostgreSQL primary promotion
separately. Verify single-node and multi-node rendered ingress, actual broker
restart and silent loss, authentication boundaries and write non-replay, then
run the normal release loop and repeat the physical node-by-node drill. Verify
both Zonapps, zero lost acknowledged records, messages and objects, and full
replica recovery before proceeding to the next outage. Optional VIP-holder
loss requires a separately selected address and live drill.

#### Configuration regression and LAN HA qualification, 31 December 2026

AMD64 signed release `0.1.17-ha-routing.20261231071300` uses platform
revision `9a5f4afa49751dbd4b435a5d6294b63020d2959a`, installer revision
`595c9582da71654f1445ca7f76518167ee2f22fc` and K3s `v1.36.8+k3s1`. The
release explicitly declares `0.1.15-ha-inventory.20261231031945` and
`0.1.16-ha-routing.20261231070133` as compatible upgrade sources. An earlier
candidate without this declaration was correctly rejected for coordinated
upgrade from `0.1.15`; the subsequent release retained the same reviewed
product changes and added the signed compatibility declaration.

| Configuration exercised | Actual result |
| --- | --- |
| Public single-node EC2, direct Traefik HTTPS, `devhost_scp` | Authorized clean fresh install of `0.1.16` on the new K3s substrate passed. Data-preserving coordinated upgrade to `0.1.17` passed installed status, health and smoke checks. A local disk-space failure interrupted source staging for client verification, which passed on independent rerun after temporary archive/source cleanup. |
| Three-node LAN, `devhost_scp` | Coordinated upgrade from `0.1.15` to `0.1.17` passed installed and public verification on the existing HA configuration. The physical outage drills below passed. |
| One-node LAN, authenticated distributor | All three source nodes were reset only after fencing application writers, independently verifying a portable recovery set and passing every reset preflight. Restored the same signed `0.1.17` release to one server using the common CNPG profile, standard availability, singleton messaging and standalone object storage. Signed finalization, installed and public checks passed. |
| Three-node LAN, authenticated distributor | Independently verified the singleton's recovery checkpoint, reset the singleton and restored the original three-node HA inventory on `0.1.17`. Signed finalization, installed health and public checks passed. |

Both `make verify` suites (product and release) passed before signing.
The messaging integration tests additionally recovered a blackholed broker
connection in 19 seconds and preserved its delivery journal, messages and
durable acknowledgement position. The singleton broker restart and replicated
versus singleton ingress rendering tests passed. The deployed Traefik CRDs
support the passive health and retry configuration fields. The LAN tests used
the existing three-node lab as the temporary singleton and returned it to its
original inventory. The independent Artifact Server was retained in service.

All three sequential physical node-loss service and data gates passed on
`0.1.17`, before the singleton recovery, with two surviving Ready K3s API
servers, a writable PostgreSQL primary, and ready channel-integration
endpoints during each outage. Each failed member fully rejoined before the
next was stopped. Timing starts at scheduling the reboot and includes node-loss
detection, fixture verification and, for convergence, storage healing.

| Node unavailable | Verified writes/read-back | Three-member convergence | Ready channel-integration endpoints during outage |
| --- | ---: | ---: | ---: |
| 155 (initial database primary) | 143.7 s | 192.6 s | 1 |
| 153 (subsequent database primary) | 150.7 s | 223.6 s | 2 |
| 152 (standby) | 113.4 s | 163.2 s | 1 |

All five synthetic records in each of five databases, five object fixtures,
five message fixtures and the durable acknowledgement floor survived. The
previous standby channel-integration readiness failure was resolved. The
audit after removing the isolated fixtures found no missing tables, reduced
row counts, appliance identity changes or key differences. Both the singleton
and final three-node restores preserved the 113-table set, original appliance
identity, all ten audited key sets and the mini-app contents. Optional
authenticated provider/customer mini-app checks remained explicitly unrun;
required public API checks passed.

The three-second public request probe still measured transient latency and
503 responses during primary failover. For node 153 the last-failure-to-stable
measurement from the scheduled reboot was approximately 111 seconds for UI,
108 seconds for authentication and 110 seconds for Bills. During standby
node 152's outage UI and Bills had no failed samples; the session route had
nine probe timeouts (stable at 56 seconds) and Water Can one timeout (stable
at 26 seconds). Both surviving Cloudflare connectors reported ready for all
150 observations in the 153 outage and all 116 in the 152 outage; no HTTP 530
was recorded in those measured windows. Continuous monitoring of the first
outage was partially interrupted by workstation disk exhaustion, although
the individual public and service gates for 155 passed. These are measured
recovery windows, separate from database durability. Agree application RTO
and latency limits and qualify them before claiming uninterrupted production
availability or extending the results to AWS or other appliance profiles.

Evidence is retained in workstation run directory
`~/.run/zon-regression-20261231T070133Z` (EC2 fresh and upgrade reports/client
recheck, single/three recovery reports, `failover-155.json`, `failover-153.json`,
`failover-152.json`, public and connector monitoring, audited comparisons and
independently verified encrypted recovery checkpoints). The normal three-node
upgrade has its separate release report under
`~/.run/appliance-release-loop/20261231T072107Z`. AWS private production
provisioning and CD remain a separate implementation workstream.

#### Public ingress latency follow-up, 31 December 2026

Signed AMD64 release `0.1.18-ha-ingress.20261231082936` (platform
`832a95bf14844ad04a15ca9a173cea0e1da102bc`, installer
`8f32953eca6d89462b80ead74699ee61e361402a`) was built offline, published and
installed by a coordinated, data-preserving upgrade from `0.1.17`. All three
edited repositories passed `make verify`. The embedded Traefik 3.8.1 chart
rendered successfully for single-node and multi-node inventories. Isolated
tests using the deployed Traefik binary reproduced TCP connect and stalled
response failures. Eight read requests to a pool containing a failed backend
completed successfully within 1.2 seconds with the new policy. HEAD, a normal
1.5-second response on an ordinary route and a lost-response write attempted
exactly once also passed. The installed configuration was checked on all three
Traefik replicas, including the scoped read transport, retry policy and all
six 30-minute transfer timeout arguments.

The three physical node-loss drills ran sequentially with the original
inventory and Cloudflare connectors. Each completed the service gates, write
and read-back checks across the five databases, messaging and object storage,
then returned to full three-member convergence.

| Node unavailable | PostgreSQL primary changed | Verified writes/read-back | Full convergence | Public outage-window probes | HTTP 503 | Pre-TLS TCP connect timeouts | Post-TLS client timeout / HTTP 504 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 155 | Yes | 144.5 s | 188.3 s | 364 | 134 | 1 | 0 / 0 |
| 153 | No | 119.1 s | 201.8 s | 320 | 0 | 2 | 0 / 0 |
| 152 | Yes | 160.2 s | 233.4 s | 404 | 127 | 11 | 0 / 0 |

The workstation monitor retained the original three-second request deadline
and recorded TCP/TLS/first-byte timing for 1,604 public requests throughout
the drills and recovery. Every completed HTTP response arrived within 2.81
seconds. There were zero post-TLS client timeouts and zero HTTP 504 responses.
The 23 unsuccessful TCP connects (14 while a node was unavailable) reached
neither the Cloudflare TLS endpoint nor appliance ingress. A second IPv4
observer on the LAN build server recorded 984 public requests from partway
through the second outage to completion, with zero client timeouts, zero
HTTP 504 responses and a maximum response time of 2.06 seconds. The existing
public EC2 was unreachable by SSH. The direct LAN probe
recorded 856 requests to the surviving ingress nodes during the outage
windows with zero client timeouts or HTTP 504 responses. All 428 surviving
connector readiness samples passed.

Database primary changes still caused actual service unavailability. The last
HTTP 503 response occurred about 113 seconds after scheduling the 155 reboot
and about 108 seconds after scheduling the 152 reboot. The standby outage
had no HTTP 503 responses. The LAN ingress timeout qualification passes,
including the strict public probe deadline for requests that establish a
connection. An explicit production availability target is still required for
the database primary-election application RTO. Uninterrupted availability and
the AWS deployment remain separate qualification goals.

All five acknowledged test records in every audited database and all five
message/object fixtures survived, including the durable acknowledgement
floor. After fixture cleanup the final audit retained all 113 tables, all
ten audited key sets, appliance identity and mini-app contents. Of the 113
table hashes, 111 were identical and row-level comparisons established that
the remaining two differed only in `updated_at` timestamps. Final installed
status and verification passed. The encrypted pre-upgrade, pre-drill and
final recovery checkpoints were copied off-host and independently verified.
The required installed API checks passed and the five optional authenticated
mini-app checks remained unrun because the corresponding sessions were not
supplied.

Evidence is under `~/.run/zon-ingress-latency-20261231T082432Z`, including
`transport-test.log`, `transport-final-test.log`,
`installed-ingress-policy.json`, the three `failover-*.json` reports,
`public-failover-metrics.json`, both public monitors, the direct LAN monitor,
`post-drill-comparison.json`, `changed-table-row-audit.json` and
`final-databases-verified.json`. The signed upgrade report is under
`~/.run/appliance-release-loop/20261231T083417Z`.

#### Primary election and channel delivery recovery follow-up

The repeated data-preserving LAN drill (`~/.run/zon-nats-failover-repeat-20261231T091800Z`) proved preservation of all 113 pre-existing tables, 25 test records, five JetStream messages, five objects and the durable acknowledgement floor. Kubernetes declared the failed node unavailable 57–77 seconds after the reboot was scheduled. The CNPG events explicitly deferred failover while Kubernetes reported the primary Ready, then selected a target immediately after NodeNotReady. Public recovery took 42–106 seconds. All seven affected surviving NATS connections reconnected, six within 25 seconds and one in 80 seconds. Channel integration had no Ready survivor for periods during two drills and recovered within 91 seconds. The delay includes the transport, consumer and readiness stages.

The approved implementation order is:

1. Resolve a single recovery policy through `deployment.availability`. HA uses a 35-second Kubernetes node monitor grace period and a three-second monitor interval, with the existing ten-second lease renewal cadence and a 15-second HTTP/2 dead-connection detection budget (10-second idle and five-second ping timeout). Standard uses the upstream settings. The installer owns two narrow K3s/systemd drop-ins; the normal release coordinator applies changes to enrolled servers sequentially and waits for direct APIs, inventory readiness and the current stateful providers before proceeding. The signed CNPG primary isolation, synchronous durability and failover quorum remain required. Its zero additional failover delay is already appropriate. No topology-specific election controller is needed.
2. All managed PostgreSQL connection secrets, including Zonapps and restored credentials, use the stable writable service with a three-second connection deadline and `target_session_attrs=read-write`. A common dependency readiness probe uses three-second checks and two failures, allowing applications to return to ingress rapidly once the database can serve. An acknowledged write has no automatic retry based solely on a connection failure.
3. Channel integration uses one replicated durable pull consumer shared by available workers. The stream keeps retained identity events; the new consumer replays them once on first creation, checking the longer-lived shared delivery journal and OTP expiry before an external send. The existing push acknowledgement history remains intact during the rolling release. All workers bind the same pull durable, explicitly acknowledge completed effects and defer retryable events. The SDK retains a reconnecting client, uses a three-second dial timeout and three-second broker heartbeat interval with two outstanding pings, bounds fetch and bind attempts, and avoids resetting the whole worker for one retryable event. HTTP readiness reflects the journal and identity registration; independent `/health/otp-ready` reports the background worker. This policy is common to singleton and replicated deployments. A journal claim in an uncertain sending state remains protected against duplicate external sends.
4. Verify locally using signed-version inputs and the profile/inventory render matrix, plus a real pinned NATS singleton and replicated broker test. Confirm two workers can simultaneously consume the same durable, retained messages and acknowledged offsets survive, and shared journal deduplication protects replay. Verify coordinated policy installation, idempotent rerun, failure recovery and teardown. Follow with a normal signed release on the three-server LAN inventory, a backup before testing, and sequential node losses with exact timing of node detection, primary promotion, writable endpoint, public recovery, HTTP readiness and OTP worker recovery. Exercise brief partitions and a former-primary isolation case without compromising the write quorum; use mock or authorized test delivery for OTP verification.

Initial acceptance targets are up to 35 seconds for node detection, 60 seconds for public recovery, and 25 seconds for NATS reconnection and channel readiness, with zero lost acknowledged data. These are targets for measured qualification, not established production results. A full cluster convergence time is tracked separately. Fresh installation, data-preserving coordinated upgrade and backup/restore use the same profile-based model. No mini-app source or third-party artifact pin changes are required for the managed DSN and readiness changes.

#### LAN primary election and shared worker qualification, 31 December 2026

Signed AMD64 release `0.1.19-ha-recovery.20261231135634` (platform
`58a7e8d4c4f6845bbdb64b5912de5819fb859b18`, installer
`4befb304472837801c82cf9e74e24a0f4691d7da`) was built, published and installed by
an ordinary data-preserving upgrade from `0.1.18`. The local verification
gates in all three changed repositories passed before release. The signed
coordinator applied the new recovery drop-ins to each peer and the bootstrap
server in sequence. The live HTTP/2 environment, controller grace/monitor
arguments, the existing database passwords, and all six managed database
connection secret settings were verified. The existing Bills and Water Can
Zonapp pins were retained.

| Unavailable node | NodeNotReady event | CNPG failover target | Sampled writable replacement | Public recovery | Shared worker stable readiness | Slowest affected NATS client reconnect | Full convergence |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 155 | 35.6 s | 38.6 s | 62.9 s | 68.0 s | 10.7 s | 12.3 s | 170.2 s |
| 153 | 32.8 s | No promotion | Continuously writable in successful samples | 38.8 s | 12.8 s | 11.8 s | 309.9 s (assisted) |
| 152 | 59.6 s | 62.6 s | 84.8 s | 89.1 s | 19.0 s | 18.5 s | 213.2 s |

Event, writer and public timings use the scheduled reboot trigger. Full
convergence includes each drill's initial service/provider prechecks. Actual
CNPG failover target selection occurred about three seconds after Kubernetes
marked the primary's node unavailable. Loss of server 152 also caused a new
Kubernetes controller-manager leader election at 22.6 seconds; NodeNotReady
followed 37 seconds later. The previous public recovery measurements were
95.6, 42.0 and 105.5 seconds. The 60-second public recovery target was not
achieved for both primary outages. The next database optimization must
include the controller-manager leadership transition and the measured interval
from CNPG target selection to a verified writable service.

All eight affected surviving NATS application connections reconnected on the
same pod identity and restart count within 18.5 seconds, versus the previous
worst case of 80.25 seconds. The surviving OTP worker readiness was restored
within 19.02 seconds, meeting the 25-second goal. The real shared pull durable
acknowledged three deliberately expired synthetic OTP messages while one node
was unavailable; acknowledgement after publish took at most 0.26 seconds and
no external message was sent. Probe port-forwards retried against stale broker
service discovery, so observed publication took 43, 43 and 65 seconds from the
reboot trigger. Each exact synthetic message was removed after verification.

A remaining stateful-provider recovery gap was observed on 153. Its NATS
broker pod returned Ready and cluster routes reopened, but the leader reported
the member behind on the replicated identity, delivery journal and test
streams. The other two brokers remained current and the acknowledged data was
verified. A restart of only the stale broker pod, preserving its PVC, allowed
the convergence gate to pass about seven seconds later. No later outage
began until all three members were current. This assisted recovery is recorded
separately from the successful automatic client reconnection. The cause of
the broker catch-up stall requires investigation before unattended full
convergence can be claimed. The 155 and 152 drills converged automatically.

The workstation recorded 1,852 public probes, 205 HTTP 503 responses, zero
HTTP 504 responses, one post-TLS client timeout and two pre-TLS connect
timeouts. All 334 surviving connector readiness samples passed; all 672
direct LAN survivor requests completed within their timeout. All 113 existing
database tables, the ten audited key sets, and the previously acknowledged
rows were retained. The six changed table hashes were explained by the signed
metadata revision, registration/role timestamps and normal audit/session
verification writes. All 25 fixture rows, five replicated messages, five
objects and the durable acknowledgement floor survived; the three expired OTP
fixtures were acknowledged and removed. The encrypted pre-upgrade and final
recovery checkpoints passed independent verification. Final `zonctl status`,
`zonctl verify`, both OTP workers, all nodes/connectors, and production NATS
stream replication passed. The authenticated mini-app API checks require
customer/provider sessions and remained unrun.

Evidence is under `~/.run/zon-primary-channel-live-20261231T135634Z`, including
`report.md`, `recovery-summary.json`, `kubernetes-failover-events.json`,
`postgres-failover-metrics.json`, `nats-failover-metrics.json`,
`broker-convergence-before-repair.json`, `broker-153-repair.json`,
`changed-table-row-audit.json`, `final-databases-verified.json` and
`final-nats-convergence.json`. The signed upgrade report is under
`~/.run/appliance-release-loop/20261231T135718Z`.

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
| Channel integration | Two when channel integration is enabled in the HA preset | Replicated delivery journal, shared durable pull OTP workers, cross-replica webhook claims and explicit ambiguous-send handling. |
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
  works, implementing the configuration-driven [AWS production deployment and
  CD plan](#aws-production-deployment-and-cd). Design and exercise the module
  and runner locally while the LAN HA gates are being completed. Keep the
  signed artifact and K3s/Helm lifecycle owned by Zon. Live AWS provisioning
  awaits explicit authorization and the relevant qualification prerequisites.
- **Capacity:** candidate 3 × t4g.medium provides 6 vCPU and 12 GiB memory total,
  falling to 4 vCPU and 8 GiB before OS/K3s reservations after one node fails.
  Measure requests and real peak memory, CPU credit consumption, disk/WAL and
  inter-AZ latency/traffic for all enabled components. 8 GiB nodes are the
  next sizing experiment if the two-survivor capacity gate fails. Do not
  infer that inference/large models or the full pack set fit this envelope.

### AWS production deployment and CD

The deployment decision on 31 December 2026 retains the existing single-node
public EC2 as a cloud test deployment. For production in Mumbai
(`ap-south-1`), start with
three private, schedulable K3s/etcd servers in three distinct Availability
Zones, one shared regional Application Load Balancer (ALB), private S3
release staging, an on-demand deployment runner, and AWS-managed interactive
SSH access. Terraform provisioning, the new runner and AWS HA behavior have
yet to be implemented and qualified. Configuration and local fixtures can be
developed before three EC2 instances exist.

#### Supported deployment cases

| Case | Inventory and infrastructure | Install/upgrade coordinator and bundle delivery | Verification and availability contract |
| --- | --- | --- | --- |
| LAN / offline, one or three nodes | Operator-owned Ubuntu hosts, private addresses, explicit inventory; direct ingress or existing optional LAN VIP / tunnel | Existing devhost, signed distributor or `devhost_scp` | Existing installed and client checks; selected provider and physical HA gates for redundant inventories |
| AWS cloud test | Existing single public EC2 (Ubuntu, one embedded-etcd server); direct Traefik HTTPS, optionally Cloudflare-proxied DNS; provisioning optional | Existing Mac/devhost runner, public SSH alias, `devhost_scp` | Current public-host smoke/install/upgrade/recovery regression; one-node availability |
| AWS production | Three private EC2s, three distinct AZs, shared ALB, private release bucket and VPC endpoint, diagnostic access via EC2 Instance Connect | On-demand runner inside that VPC; stage signed release from S3 and invoke existing coordinator over private SSH | Per-node internal checks, public hostname health and API checks, N-1 application/data availability and recovery gates |

All cases use the same `TARGET_ARCH`-specific signed release, pack selection,
K3s/Helm lifecycle and application contracts. Infrastructure provisioning and
bundle delivery are independent of the signed appliance profile and replica
policy. Keep the existing direct/SSH path as a supported operator-driven
fallback and recovery path in AWS when the coordinator can reach the private
nodes through authorized management connectivity. A public EC2 test remains
usable without Terraform, S3, ALB or a private runner. Select future inventory
sizes only when the signed topology and physical qualification allow them.

```mermaid
flowchart TD
    Users[Application clients] --> CF[Cloudflare DNS and WAF]
    Dev[Developer or administrator]
    CI[Build and approved release pipeline] --> S3[Versioned private S3 release bucket]
    subgraph VPC[AWS VPC - Mumbai]
        ALB[Shared regional ALB - three AZs]
        EICE[EC2 Instance Connect Endpoint]
        Runner[On-demand private deployment runner]
        ALB --> TG[Cluster-specific HTTPS target group]
        TG --> N1[AZ 1 - private server]
        TG --> N2[AZ 2 - private server]
        TG --> N3[AZ 3 - private server]
        EICE -->|Interactive SSH| N1
        EICE -->|Interactive SSH| N2
        EICE -->|Interactive SSH| N3
        Runner -->|Existing SSH/SCP lifecycle| N1
        Runner --> N2
        Runner --> N3
        Runner --> VPCE[S3 gateway endpoint]
    end
    CF -->|HTTPS over IPv6| ALB
    Dev --> EICE
    CI -->|Launch and monitor a job| Runner
    VPCE --> S3
```

#### Terraform infrastructure ownership

Place the proposed Terraform root/module tree under `appliance-release/infra/aws/`.
Keep regional/environment shared resources in state separate from per-cluster
resources. A shared VPC can serve multiple independently enrolled clusters in
the same AWS account, region and security boundary; dedicated environments
remain configurable for isolation. Each cluster has its own target groups,
node security group, private node inventory and retained data resources.
Separate the following responsibilities:

| Terraform module | Resources and requirements |
| --- | --- |
| Regional network | Configured VPC CIDRs, DNS resolution/hostnames, IPv6 allocation, three public ALB subnets and three private cluster subnets across distinct AZ IDs; private route tables, internet gateway for ALB public subnets, S3 gateway endpoint on applicable private route tables. Default private nodes have neither public IPv4 nor public IPv6 addresses, no paid NAT gateway and no public route. Optional scoped egress is a separately selected capability requirement. |
| Shared ingress | Internet-facing ALB with `dualstack-without-public-ipv4`, three AZ mappings, cross-zone routing and ACM certificate(s), Cloudflare origin security, listener/rule allocation and access-log storage. A configured IPv4 ALB fallback is available if the selected frontend/protocol needs it; recompute costs and ingress rules before enabling. |
| Cluster | Stable slot-keyed EC2 resources with architecture-matched pinned Ubuntu Server 22.04/24.04 AMI IDs, configurable instance type and encrypted root/data volumes; IMDSv2, private addresses, independently retained EBS volumes and per-cluster SGs. One server per distinct AZ for the initial production inventory. Validate instance architecture and actual AZ IDs against provisioning outputs and target-local discovery. |
| Management | One EC2 Instance Connect Endpoint per VPC, endpoint SG, narrowly scoped IAM for interactive access; optional explicitly selected recovery/management connectivity. A permanent public SSH bastion is unnecessary for the production default. |
| Release and delivery | Regional S3 release bucket with access policy, versioning, encryption and retention, scoped publisher/runner roles, pinned runner launch template, runner SG, optional job-state storage/lease and separate protected report location. Launch/terminate a runner per approved deployment rather than managing a permanent runner as an EC2 member. |
| Application data and recovery | Independent application object and backup buckets when selected, workload identity and EBS CSI roles/policies for qualified self-managed K3s providers, backup and volume retention guards. Keep release artifacts separate from runtime and recovery data. |

Use explicit AZ IDs supplied by configuration or discovered and validated in
the account; letter-based AZ names can map differently across accounts. Reject
production inventories with duplicate AZ IDs, overlapping CIDRs, incompatible
AMI/instance architectures or insufficient capacity. Use stable node slots,
without automatically scaling or replacing voting etcd members via an EC2
Auto Scaling Group. A replacement instance remains outside the active
inventory until the qualified fenced member replacement completes. Retain
data volumes and backups independently of EC2 termination; never use Terraform
destroy as an appliance reset. Protect shared state, production ALB, release
and recovery buckets and durable volumes against accidental deletion. Import
or reference existing infrastructure by explicit operator selection, without
adopting or replacing the current test EC2 implicitly.

Pin Terraform and provider versions (commit the provider lock file). Bootstrap
remote Terraform state separately with encrypted, private, versioned S3 and
state locking; scope state access and keep private keys, tokens, release signing
secrets and runtime descriptors out of Terraform inputs/state, user data and
outputs. Terraform plans and CI logs must also be protected. Review plans for
destructive replacements, and distinguish ephemeral runner cleanup from cluster
or shared-resource teardown. Production infrastructure apply is an explicitly
authorized infrastructure operation, independent of a normal signed release
deployment. Provisioning supplies infrastructure and SSH reachability; `zonctl`
owns host preparation, K3s, charts, artifact preload and appliance lifecycle.
[Terraform S3 state backend](https://developer.hashicorp.com/terraform/language/backend/s3).

#### Configuration and inventory handoff

Use ordinary Terraform configuration to declare resource choices, with a map
of logical node slots as the sole desired member count. The following is a
proposed `*.tfvars.json` shape for the production module; the identifiers and
values are examples, not an existing schema or deployable configuration:

```json
{
  "region": "ap-south-1",
  "environment": "production",
  "cluster_id": "zon-prod-1",
  "deployment_mode": "private-alb",
  "target_arch": "arm64",
  "nodes": {
    "zon-1": {"az_id": "aps1-az1", "instance_type": "t4g.large"},
    "zon-2": {"az_id": "aps1-az2", "instance_type": "t4g.large"},
    "zon-3": {"az_id": "aps1-az3", "instance_type": "t4g.large"}
  },
  "release_distribution": "s3",
  "deployment_runner": "on-demand-ec2",
  "administrative_access": "ec2-instance-connect",
  "ingress": {
    "shared_frontend": "zon-prod-mumbai",
    "ip_address_type": "dualstack-without-public-ipv4",
    "hostnames": ["app.example.com", "channels.example.com"]
  }
}
```

Resolve required AMI, network, EBS sizes (including selected database,
messaging and blob policies), runner instance/disk, bucket, certificates and
IAM configuration explicitly. Example `t4g.large` is a sizing candidate, to
be accepted only after measuring two-survivor capacity. Terraform derives
the count from `nodes`, enforces the one-/three-node signed envelope and
requires exactly three slots in the initial production mode. Optional
`public-ec2-test` provisioning takes one slot and direct HTTPS with a public
address; the existing manually managed test case needs no new Terraform state.
Future `existing` infrastructure inputs should be mapped through the same
inventory/output contract. Do not infer production mode merely from the cloud
region or assign providers automatically based on node count.

The three existing release YAML roles stay separate. Build/publish still
selects signed sources, architecture, build source policy and export packs;
the cloud delivery path consumes its verified export. Terraform emits a
versioned non-secret infrastructure receipt/cluster inventory and the runner
generates the devhost target fragment and SSH config (the release runner's
ordinary `target_host.alias` and, when supported, structured `target_host.nodes`).
Include schema version, cluster ID, region, `TARGET_ARCH`, stable slot/name,
EC2 ID, actual private IPv4, AZ ID, SSH user/alias, target groups, public
hostnames, ALB DNS name, allowed release location and relevant data volume
identities. Keep addresses, inventory and receipt fingerprints consistent
with SSH discovery and the enrolled K3s inventory. Terraform outputs for a
new cluster are desired infrastructure evidence before enrollment; installed
receipts remain authoritative for lifecycle changes.

Current public single-node cloud test configuration retains the existing
three-file invocation and settings (fragments; keep the currently working
profile, TLS files, audience origins and verifier selections):

```yaml
# devhost: existing public SSH alias (SSH config can hold the actual address)
target_host:
  alias: zon-cloud-test
```

```yaml
# install: existing single-node path
install:
  bundle_transport: devhost_scp
  appliance_profile: application-core
  public_origin: https://test-app.example.com
  tls_termination: traefik
client_verification:
  base_url: https://test-app.example.com
```

First AWS production runner target fragment uses aliases available **on the
runner**, with each resolving directly to its member's private IPv4; no jump
host is in the transfer path. The runner stages an export from S3 into its
local workspace and passes that directory into the existing `devhost_scp`
delivery flow.

```yaml
# generated devhost fragment for example three-node inventory
target_host:
  alias: zon-prod-1,zon-prod-2,zon-prod-3
```

```yaml
# install fragment using the common current provider policy
install:
  bundle_transport: devhost_scp
  appliance_profile: application-core
  public_origin: https://app.example.com
  channel_integration_origin: https://channels.example.com
  auth_service_otp_delivery_mode: event
  tls_termination: traefik
  deployment:
    environment: aws
    profile: cnpg-postgres-v1
    availability: ha
    messaging:
      mode: clustered
    blob_storage:
      mode: distributed
    ingress:
      replicas: 3
client_verification:
  base_url: https://app.example.com
```

The production fragment selects the existing common HA provider policy as
the initial qualification candidate; supply the validated per-node storage,
TLS, secrets, sizing and profile-specific settings through the existing
configuration contract. External application S3/EBS CSI settings require
their own provider qualification and may be adopted through the explicit
provider choices. `S3` in release distribution is the runner's upstream
delivery source, so `devhost_scp` remains the target bundle transport in both
EC2 cases. Any additional cloud runner configuration belongs to the external
provisioning/coordination layer, avoiding a fourth mandatory installer input.
Introduce additive config validation and examples, reject incompatible
combinations, preserve prior configs/receipts and allow direct invocation of
the current runner from a Mac or existing devhost. First-run and upgrade
configuration is generated from the same slot mapping and verified outputs;
no manually duplicated node count, target IP or hostname list.

#### Shared ALB, ingress and networking

- Configure one ALB per shared regional environment, a separate target group
  per cluster and explicit hostname rules covering the selected appliance,
  application, operator, provider, customer and channel origins as required.
  Fail unknown/overlapping hostname mappings and return a fixed 404 for an
  unmatched listener rule. Cloudflare proxied CNAME records reference the
  ALB DNS name. The public IPv6-only ALB receives Cloudflare origin traffic via
  IPv6 while clients may use IPv4 or IPv6 and the targets use private IPv4.
  Verify this path in both directions in a real qualification environment.
  Keep DNS-only or non-HTTP origins (if explicitly needed) on a separately
  qualified frontend, never exposing K3s/API or SSH through the shared ALB.
- Use Cloudflare Full (Strict), HTTPS :443 listener with regional ACM
  certificates covering all configured names, HTTPS :443 targets and
  Traefik's existing TLS entrypoint/certificate policy. The ALB terminates
  client-side TLS for hostname routing and encrypts the backend connection;
  backend certificates are not validated by ALB, so target SG isolation and
  private traffic are mandatory. Preserve `Host` using
  `routing.http.preserve_host_header.enabled=true`; keep URL path/query,
  redirects, secure cookies and OAuth origins intact. Test multi-host SNI,
  certificate rotation and WebSocket/streaming/API/OCI/file transfer behavior,
  including Cloudflare body/timeout constraints and ALB idle timeout settings.
- Restrict public ALB ingress to current Cloudflare IPv6 source prefixes;
  manage prefix changes and qualify zone-specific authenticated origin pulls
  with an ALB mTLS trust store to prevent shared-Cloudflare-network bypass.
  Scope Traefik trusted forwarded headers to the verified proxy chain and
  preserve real client identity. Cloudflare handles edge WAF/DDoS/abuse rate
  limiting; Traefik handles routing and service protection, and Zon services
  enforce authenticated user/tenant limits with shared state where needed.
  Disable caching for authenticated/private/dynamic endpoints. Do not let
  hostname or forwarded headers grant API authorization.
- Register the three verified private addresses or instance IDs on the
  cluster target group and enable all three AZs. Use three distinct Traefik
  replicas with local-ready targets. Define a dedicated ALB-compatible HTTPS
  readiness path accepting the health-check Host header (target IP), with
  bounded response time and meaningful local ingress/critical route readiness;
  avoid exposing operational details or requiring login. The health check
  must fail when the node's eligible local ingress or required route is
  unavailable. Test that one drained/unhealthy node is withdrawn and that the
  remaining two still serve requests. ALB can fail open when every target is
  unhealthy; ensure application readiness/error behavior fails safely, raise
  alarms and report outage. Configure deregistration delay, graceful shutdown,
  rollout readiness and enough surviving capacity for connections/uploads.
- Allow node ingress :443 only from the ALB SG and SSH :22 only from the
  deployment runner SG or EICE SG (with client IP preservation off); permit
  K3s API, etcd, CNI, kubelet and workload peer traffic only within the
  cluster's required private security boundary. No public K3s API or etcd.
  Keep cross-cluster traffic blocked unless an explicit interface requires
  it. Validate route tables, restricted egress, hostname separation and SG
  enforcement. Cohosted private workloads use qualified inter-AZ/storage
  networking and capacity; use the existing direct API inventory for K3s.
- Monitor ALB healthy/unhealthy target count, request latency, 4xx/5xx,
  Cloudflare origin errors and application-level synthetic checks; log
  request IDs and rotate/retain access logs separately from release data.
  Plan target-group, listener/certificate and rule quotas plus shared
  frontend failure radius as cluster count increases; independent customer or
  environment frontends are explicit isolation choices.

References: [AWS ALB address types](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/application-load-balancers.html),
[host-header preservation](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html),
[HTTPS target configuration](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-target-groups.html),
[health checks](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html),
[Cloudflare authenticated origin pulls](https://developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/),
[Cloudflare upload limits](https://developers.cloudflare.com/network/maximum-upload-size/).

#### Private administrative access

EC2 Instance Connect Endpoint (EICE) is the default interactive SSH path for
developers/operators. Provision one per VPC with scoped IAM permission to
open a tunnel to the approved cluster/port, operator SSH identity, trusted host
keys and CloudTrail connection records. The workstation can use ordinary SSH
with an AWS CLI v2 `ProxyCommand` (example instance ID placeholder):

```sshconfig
Host zon-prod-1-debug
    HostName i-0123456789abcdef0
    User ubuntu
    ProxyCommand aws ec2-instance-connect open-tunnel --region ap-south-1 --instance-id %h --remote-port %p
```

Keep access roles and credentials separate from deployment automation. EICE
has no fixed service charge, supports up to 20 simultaneous connections per
endpoint, limits sessions to one hour, and throttles high-volume transfer.
Use it for interactive troubleshooting and diagnostic commands, with normal
SSH access on Ubuntu; do not use it as the CD artifact transport. Because
the endpoint is zonal and one per VPC, qualify recovery if its AZ is lost
(recreate it in another AZ or use an independently tested AWS emergency
console/management path). Optionally evaluate SSM Session Manager with private
interface endpoints and session audit logging if required; interface endpoint
costs and agent connectivity must be accounted for. A shared bastion or VPN
may be selected as operator-managed recovery connectivity without changing
the signed release lifecycle, but production does not require a permanent
public SSH host. [EICE limits and pricing](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-with-ec2-instance-connect-endpoint.html).

#### S3 release storage and endpoint policy

Create a private versioned release bucket per delivery environment in the
same region as its gateway endpoint. Use encryption, block public access,
deny insecure transport, scoped IAM and endpoint policies, immutable release
IDs/version-aware references, retention and lifecycle rules preserving the
last deployable/recovery releases. Store the complete selected export tree,
signed release index, pack archives, signing public key/checksum sidecars
and release evidence under an immutable version/architecture/release-ID or
digest-addressed prefix. The separate trust root must already be configured
for the verifier; the public key delivered with a bundle cannot establish its
own trust. Upload all required objects and verify the manifest/object
checksums before publishing a completion marker or promoting the immutable
release reference. Reject partial, deleted, conflicting or substituted
objects; no mutable `latest` selection or unchecked fallback. Preserve the
existing signed pack verifier, artifact digest contract and source policies.

The build/publish CI principal can upload from outside the VPC to the
standard S3 endpoint with approved IAM (or a separate authorized publish
path). Configure a distinct runner role with read-only access to the exact
approved release location and write access only to its job results; the
endpoint policy and bucket conditions limit that role to the expected VPC
endpoint. Keep publisher policy separate so it can still upload from CI.
Targets receive the already staged bundle from the runner via SSH/SCP and
local verification, without S3 credentials or AWS connectivity for merely
installing it. Object-storage providers and backup paths use independently
scoped buckets/roles. Use a route-table-associated S3 gateway endpoint (no
additional endpoint hourly charge), explicitly validate DNS, route and IAM
behavior and account for S3 storage/request and inter-AZ transfer charges.
Do not enable a general NAT route to make a missing dependency work.
[S3 gateway endpoint behavior](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html).

#### On-demand CD runner and lifecycle

Implement a reusable external cloud delivery wrapper around the existing
release coordination entrypoints. For the first slice use an ephemeral EC2
runner launched into an approved private deployment subnet. Bake/pin the
runner's own Ubuntu AMI (matching its supported host architecture) with the
required CLI/tool versions, OpenSSH, Python, the release orchestration and
other tooling needed to execute the already published-release install,
independent of the target signed release. Provide release scripts by pinned
runner image/code revision or verified job artifacts. Qualify that all
runner dependencies are available locally or through explicitly authorized
private endpoints with internet egress disabled; no install-time fetch of
tools on appliance nodes. Managed CodeBuild in the private VPC is a later
executor alternative if its artifact and tooling connectivity and costs are
qualified; keep the same deploy job contract.

1. Existing CI builds, tests and assembles a signed release using the usual
   online/offline build-host source policy, then publishes the verified export
   to the configured distributor and/or the S3 staging destination. Preserve
   offline build seeding and portable bundle content. The operator or approved
   CD promotion selects an exact release ID and target cluster; no background
   appliance update agent, mutable tag deployment or GitOps polling dependency.
2. CI uses a scoped, short-lived AWS identity (e.g. GitHub OIDC) to read the
   approved non-secret Terraform inventory, request a release job with target
   cluster, expected installed identity, desired release digest/arch and unique
   run ID, and launch the pinned runner with restricted instance profile.
   Keep IAM permissions to approved launch template, subnets, SGs, selected
   release/report prefixes and runner termination; signing keys and cluster
   administrative secrets remain outside CI job descriptors/EC2 user data.
   Provision SSH host trust and a protected, revocable deployment identity in
   the infrastructure bootstrap (prefer short-lived SSH certificates or an
   explicitly protected credential delivery mechanism). Qualify any private
   secrets/KMS endpoints and cost before selecting them; never put a key or
   password in logs, Terraform state, command arguments or S3 release objects.
3. Before launching or running a mutating job, acquire a durable per-cluster
   deployment lease with run ID and fencing, reconcile it with zonctl's
   appliance lifecycle ownership and installed receipt, and reject overlapping
   promotions, replacement or infrastructure operations. Use a qualified
   conditional-write lock implementation, including expiry/renewal and safe
   takeover only after proving the previous operation cannot mutate the
   cluster. Runner loss cannot implicitly release a still-active remote
   lifecycle operation. Retain job state/progress outside the ephemeral disk.
4. The private runner reads the job, retrieves the full validated signed
   export (or the required signed packs within the complete index contract)
   via the S3 gateway endpoint and stages it onto a sufficiently sized
   encrypted workspace. Pin release ID/version/arch/profile compatibility;
   verify checksum/digest/signature and trust before use. Check inventory,
   actual host identity, SSH trust, remote address discovery, target-local
   storage/permissions, target arch, current receipt and cluster health.
   Check capacity for concurrent transfers and temporary copies. Abort before
   target mutations on invalid job, artifacts, credentials or inventory.
5. Generate the ordinary non-secret devhost/install/build-publish config
   inputs required by the published-release path. Reuse the
   `run-install-via-public-helper-on-target.sh` published-release coordinator,
   `common.sh`'s `resolve_target_bundle_export_dir` and
   `stage_target_bundle_export`, and the existing report/verification scripts.
   Stage the verified S3 export into the canonical run workspace
   `artifacts/export`, passing the existing `devhost_scp` transport. Stage and
   verify the local export on every eligible server. Reuse the same K3s/Helm
   provisioner, installed receipts, stage/finalize, idempotent resume,
   signed workload upgrade and
   rollback/recovery contracts. There is no direct ECR or public registry
   image pull, and no secondary installer for AWS. Only the location of the
   coordinating process and its artifact staging changes. Adapt the wrapper
   and the existing shared staging input API to accept the explicitly
   verified local export without rebuilding or requiring a Mac/build host
   connection; preserve `run-release-from-devhost.sh`'s normal three-file
   entrypoint for existing modes. Remove Mac-specific runtime assumptions
   from shared coordination only where necessary and test it on a Linux runner.
6. Run `verify-target.sh` installed checks in the private network over SSH or
   direct internal addresses and cluster inventory. External/client
   verification runs from the initiating CI environment or authorized public probe against the
   Cloudflare hostname, through the ALB; reuse `verify-client-access.sh`
   and the same product API/client contract. The private runner need not have
   general internet egress. Do not force public hostname resolution to the
   bootstrap private IP. Qualify the verification/report split and aggregate
   both stages so a failed client check fails deployment evidence. Preserve
   `--verify-local` as the explicit opt-in for local API tests and coverage.
7. Record signed release identity, per-server preload/installed digests,
   lifecycle status, node/etcd/DB/messaging/ingress health, target-group
   health, external API/UI check evidence and redacted logs by run ID in the
   report store. Capture failure and durable receipt state before runner
   termination. Keep recovery material per lifecycle retention policy; clean
   only job-owned temporary exports and credentials. CI waits for the final
   durable result, treats missing/incomplete evidence as failure, and retries
   a recoverable job with the same release/inventory under the lease. Terminate
   the ephemeral runner on completion or bounded stale-job cleanup after
   checking lifecycle ownership. Never destroy or reinitialize cluster nodes
   when cleaning up a failed job.

The production CD path should also support a manual, authorized run selecting
an already published signed release and target inventory. Standard manual
SSH/SCP remains the initial test and recovery interface. External CI can use
OIDC for short-lived AWS credentials; agents on the appliance remain optional
management integration, never a dependency for installation or offline
runtime. [GitHub Actions AWS OIDC](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws).

#### Selective upgrades, rollback and production gates

Keep platform and service versions independent within the verified release
manifest. The existing coordinated same-K3s workload upgrade and explicit
application refresh are the first supported CD operations; the refresh
currently reconciles all enabled application-owned Deployments, so a true
individual-service rollout is additional work. Add manifest-driven change
planning to `zonctl` and the coordinator before enabling finer-grained
delivery, with explicit compatibility and migration semantics. Compare
installed signed inventory with the requested signed release and preflight
the complete dependency set (including contract/UI coupling and DB/schema
compatibility). Preload digest-pinned new images on every eligible server
before changing Helm values; reconcile only changed, compatible services
and their proven dependencies, drain/readiness-gate rolling updates and
verify actual workload image digests and functional API/UI evidence. Reject
unsupported provider, K3s or topology changes in an application-only upgrade.
Record the new signed component inventory atomically after successful checks;
retain rollback artifacts and use explicit recovery when a migration cannot
be reversed. K3s/CSI/storage or membership upgrades require separate rolling,
quorum-safe lifecycle plans with backup, node-by-node gates and restore drills.
Never use `kubectl set image`, mutable tags, a direct Helm patch or Terraform
replacement as the canonical product upgrade path. Future smaller/delta
delivery may reuse existing verified artifacts by exact digest only after
both producer and installer contracts and full offline reconstruction are
qualified; keep complete signed exports available for fresh installs/recovery.

#### Cost and implementation slices

Mumbai illustrative 730-hour base budget (checked 31 December 2026): shared
ALB $0.0239/hour = $17.45/month plus $0.008 per LCU-hour. The IPv6-public
ALB avoids the three initially required public IPv4 charges (about
$10.95/month), and the three private cluster nodes avoid another $10.95
per cluster when compared with public node addresses. S3 gateway endpoint
and EICE have no additional fixed hourly charge; runner cost is compute and
disk per job, plus S3, data transfer, monitoring and any selected interface
endpoints. There is no required permanently running bastion or paid NAT.
A permanent `t4g.micro` bastion with 10 GB gp3 and public IPv4 would be
approximately $8.65/month if explicitly selected. Budget application EC2s,
durable volumes/backups, cross-AZ replication traffic and internet transfer
separately. Configure AWS tags, budgets, and resource-level cost reporting;
test no idle runner survives cleanup. [Mumbai ELB price list](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSELB/current/ap-south-1/index.json),
[IPv4 and networking prices](https://aws.amazon.com/vpc/pricing/).

| AWS/CD slice | Implementation and owner | Exit evidence |
| --- | --- | --- |
| A. Config and dry planning (can begin without EC2s) | `appliance-release`: Terraform module skeleton, pinned providers, explicit test/production selections, output schema, inventory generator, local fixtures and configuration validation. Review cost and state protection. | `terraform fmt/validate`, mock/fixture plans for existing single test node, provisioned single test node, three production slots/three AZs and two independently routed clusters sharing a frontend. Invalid inventory/architecture/hostnames and destructive replacements rejected or explicitly gated. No live apply. |
| B. Private network and edge | `appliance-release` Terraform network and ALB/Cloudflare/ACM integration, EICE policy; `appliance-code`/`appliance-ctl` product readiness and proxy/ingress settings as required. | Plan security groups, IPv6 frontend and IPv4 backend, no public node IP or NAT, disjoint target groups/hostname rules; test public one-node direct-HTTPS regression and LAN ingress locally, then qualify AWS TLS, trusted headers, safe health behavior and private debug access on authorized hosts. |
| C. Release publication and runner | `appliance-release`: append private S3 publication/staging using the authoritative verified export, external job/lease/credential runner, report storage, install-only reuse and client check orchestration. Any new signed artifact input follows paired online/offline seed policy. | Stub AWS/S3 and SSH tests, complete/partial/corrupt/prohibited-object fixtures, repeatable job creation/cleanup, abort before mutation, no public dependency. Existing devhost/SSH/SCP and distributor regression. |
| D. Cloud test and initial production qualification | Use existing single public test EC2 only on explicit authorization to exercise current path; provision disposable private three-AZ cluster through reviewed Terraform plan when authorized and reuse same signed release. | Fresh install, interrupted staging/resume and signed upgrade via runner, inspect nodes through EICE, verify ingress through Cloudflare, no direct public IPs, stable inventory and data, runner/report cleanup, cost and N-1 evidence. |
| E. Production upgrade and recovery | `appliance-ctl`/`appliance-code` signed compatibility/dependency and selective upgrade contracts, `appliance-release` promotion logic, failure reporting, replacement coordination and production runbooks. | Service-only and coordinated changes, unchanged-service evidence, rollback/migration recovery, failed runner/resume, node/AZ loss while serving traffic, backup restore into fresh inventory, no unverified image pull; run staged RPO/RTO and capacity acceptance before production promotion. |

Implement A and C's mockable/configuration work now, in parallel with the
remaining product HA gates. Authorize and provision the actual three EC2s
only after the dry plans and signed architecture/provider path are ready for
the qualification environment. No production claim or live apply follows
from writing this plan or from local tests alone.

## 7. Implementation order and owners

| Slice | Work and ownership | Exit evidence |
| --- | --- | --- |
| 0. Compatibility | `appliance-release` pins and `appliance-code`/`appliance-ctl` compatibility inputs; inventory actual K3s, Traefik, CNPG, PostGIS, Barman and CSI version candidates and image architecture coverage. | Published compatibility evidence recorded; later signed-version matrix and single-/three-server substrate qualification on the candidate; defined fresh and upgrade scope. |
| 1. Deployment contract | Product-owned signed profile/schema/defaults (`appliance-code`); typed selection, inventory, per-workload replica/resource/placement policy, receipt, validation and lifecycle (`appliance-ctl`); existing config parsing, example and orchestration wiring (`appliance-release`). | Existing config and receipt compatibility; one-/three-/five-node fixtures with shared loops/quorum policy; heterogeneous resource and workload override fixtures; a new appliance profile resolves without deployment entries and a new ordinary workload inherits one replica; fail-closed invalid mode, missing pack, conflicting inventory and provider inputs before host mutation. |
| 2. Database provider and bundle | Canonical chart/role/extension/DSN integration in `appliance-code`; shared packaging and `deps/` seeds in `appliance-release`; verified selection/preload, CRD/operator installation, readiness and credential replication in `appliance-ctl`. Retain singleton path and add external-provider validation. | Helm render/schema/policy test, architecture checks, both online and seeded offline exports with matched platform digests, install in a disposable LAN cluster with public egress denied. Optional one-instance CNPG test harness before three-instance qualification. |
| 3. PostgreSQL availability and recovery | CNPG cluster config, backup plugin, provider-aware recovery, migration and diagnostics across product and ctl; runner health and fault evidence. | Three distinct healthy instances, synchronous WAL policy, acknowledged transaction survival, blocked unsafe writes/promotion, stable endpoint reconnect, verified backup/PITR and restore. |
| 4. Production application | Messaging, external blob and ingress, service concurrency and storage audits; preserve single-node settings. | NATS quorum/redelivery, qualified per-service replica and placement policy, application functional checks through one stable endpoint after any node fails, application data and authorization intact. |
| 5. AWS and operations | Implement [AWS/CD slices A–E](#cost-and-implementation-slices) in `appliance-release` and the proven installer/product dependencies: Terraform configuration and generated inventory, private ingress/admin access, S3 distribution, on-demand CD runner, EBS CSI integration, scoped identity/egress and resource budgets; member replacement, lifecycle fences, substrate rolling upgrade and complete recovery. | Existing public single-node SSH/SCP regression, dry plans for absent AWS nodes, three-AZ fault tests and clean-cluster recovery, two-node capacity, version upgrade/rollback, controlled replacement and repeatable runner/job evidence. |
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
| AWS public single-node test | Existing public EC2 SSH/SCP with the existing configuration shape, signed fresh install or resume, same-K3s upgrade, direct Traefik HTTPS, external client checks and supported recovery; no ALB, S3 or runner requirement. |
| AWS infrastructure | Terraform can plan from configuration alone with no existing nodes; stable slots, architecture closure, actual AZ IDs and volumes, private peer traffic, no public IPs on production nodes, shared regional frontend with independent cluster target groups and hostnames, verified private EICE access and emergency access drill. |
| AWS ingress and availability | Cloudflare IPv4/IPv6 client access to IPv6 ALB, original hostname and URL forwarding, TLS and origin enforcement, healthy private node targets, separate public client and internal node checks, application S3 (when selected) and independent backup bucket, AZ loss, node replacement and restored quorum. |
| AWS release delivery and CD | S3 private-route-only staging from VPC, signed export/arch/identity verification including corrupt/partial artifact rejection, existing `devhost_scp` transport, fresh install and resumed interrupted upload/job, authorized application upgrade and rollback, cluster lease retention, report aggregation including public checks, no leaked runner/resources or public registry fetch. |
| Selective workload upgrades | Signed compatibility/dependency planning and all-node digest preload before changed-service reconciliation, unchanged-service evidence, data/session integrity during upgrades, migration recovery and failed-artifact/unsupported-substrate rejection. Until qualified, retain existing coordinated workload upgrade and application refresh. |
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

### Automatic controller election and JetStream convergence

The LAN qualification identified two independent gaps: controller-manager
replacement added 22.6 seconds before node detection, and one returned broker
needed a PVC-preserving restart after its replication stalled. Retain the same
availability and messaging policies and the signed, offline release path.

1. For HA availability, elect the Kubernetes controller manager with a 10-second
   lease, 7-second renewal deadline and 2-second retry. Test a 30-second node
   grace period with the existing 10-second heartbeat and 15-second HTTP/2
   detection budget, polling every two seconds. Qualify API jitter and node
   heartbeat continuity before further shortening the intervals. Retain CNPG
   synchronous replication and native primary election.
2. Retain the pinned NATS version until the exact stall is reproduced and an
   upstream fix is established. Use leader-side JetStream metadata, stream and
   durable consumer observations, plus follower progress, to distinguish a
   returning member from a stalled replica. Keep process probes available while
   the cluster has quorum.
3. Run a Kubernetes-scheduled recovery reconciliation using the existing signed
   platform image, independent of the API services, database and message bus.
   Observe a stable stalled follower over at least 60 seconds, require a healthy
   majority in every affected group and refuse to evict a stream or consumer
   leader or a sole copy. Fence the action with a durable compare-and-set record
   and a pod UID precondition. Evict gracefully through the disruption budget,
   preserving the StatefulSet identity and PVC. Allow a single recovery attempt
   until full replication has returned, then clear the incident. Incomplete or
   ambiguous observations and lost quorum defer repair. Expose the outcome in
   Kubernetes job logs and the deployment convergence checks.
4. Verify one-node and redundant profile rendering, rollback of the recovery
   settings, no action during progress or quorum loss, and the full retained
   message and durable acknowledgement recovery path. Repeat the physical LAN
   node-loss drills only after local verification passes. Targets are controller
   takeover within 15 seconds, node detection within 45 seconds even with leader
   loss, public recovery near 60 seconds, client reconnect within 25 seconds and
   automatic full replication recovery with zero acknowledged data loss.

#### Local recovery implementation and qualification

The recovery job is part of the signed message-broker chart and reuses the
verified control-plane OCI image, already preloaded on all eligible servers.
Its dedicated service account can read only the named StatefulSet and its pods,
patch the recovery record and request eviction of those named pods. Monitoring
port 8222 is permitted from the recovery job. It runs only for clustered
messaging, uses no database, NATS client, external network, host mount or new
third-party artifact, and retains the broker's normal process probes. The
installer checks both full local broker health and leader-side replica health
before advancing the sequential node-policy rollout or completing broker
installation. Recovery incidents are persisted across job rescheduling; an
explicit disruption-budget rejection permits a fresh observation next time.

The pinned NATS 2.10.26 source confirms that `js-enabled-only` omits metadata
and asset health. Its `/jsz` and `/raftz` responses provide the group leader,
membership, current state and applied/committed progress used for recovery.
Upstream issue [6687](https://github.com/nats-io/nats-server/issues/6687)
describes a catch-up stall involving a large sequence gap. The observed LAN
stall involved small streams and a stale metadata follower, so the exact cause
and a matching upstream fix remain unconfirmed. The signed NATS pin is retained.

A local three-process test with the pinned binary captured real metadata, stream
and durable-consumer monitor responses. One broker was interrupted and returned
with its original data directory. Both acknowledged messages and the durable
consumer remained present. The recovery unit tests use the real monitoring
shape and injected stalled observations, verify majority and independent RAFT
leader/replica state, test progressing replicas, singleton assets, ambiguous
leaders, lost quorum, a concurrent recovery record update and disruption-budget
rejection. Chart tests check recovery resources only for the clustered profile.
Physical K3s controller election and automatic broker eviction on the LAN
cluster remain part of the next installed qualification run.

#### Installed monitoring startup race

The first signed `0.1.20-ha-broker` LAN upgrade completed through the normal
release loop and applied the ten-second controller-manager lease on all nodes.
The first scheduled recovery jobs exited on connection refusal to broker
monitor port 8222. A disposable pod with the same recovery labels and UID
reached every broker for twelve successive samples. A disposable job using
the exact signed recovery binary and a ten-second startup delay reported all
JetStream replication current. This isolated the problem to access during job
startup. The recovery command now retries only initial transport failures for
a bounded interval before admitting the first complete sample. Lost quorum,
incomplete membership and later observation failures still defer repair. The
startup retry is covered by connection-refusal and persistent-unavailability
tests and must pass a new signed release and real scheduled-job check before
physical failover begins.

#### LAN controller and automatic broker qualification, 31 December 2026

Signed release `0.1.21-ha-broker.20261231155507` passed the normal data-preserving
release loop on all three enrolled LAN nodes after the initial monitoring
startup race was corrected. Platform source `208b3f4a57072de3bb95faa01b2658c5c45cd941`,
installer `6fcd39a848f672f54e2eb4cd6e7564291bcf839a`, standalone UI
`43d790a67120ac999babc081b7561fc9d0f0c5da` and release source
`edfa81a7355dd34ef7573b1a07bd087b6a31d900` were signed and deployed through
the existing release path. A real scheduled job recovered its initial monitor
connection refusal in three seconds and reported all JetStream groups current.
The active controller-manager lease was ten seconds. Actual RBAC checks allowed
only the expected broker eviction requests and denied a blob-storage eviction.

| Node | Controller election | NodeNotReady | PostgreSQL writable | Public recovery | NATS client reconnect | All NATS groups current after re-enable |
| --- | ---: | ---: | --- | --- | ---: | ---: |
| 155 | 14.4 s | 45.5 s | 70.9 s | 82.9 s | 16.3 s | 28.9 s |
| 153 | 17.3 s | 47.9 s | Continuously writable | No failed samples | 13.9 s | 44.3 s |
| 152 | 15.6 s | 46.0 s | 71.5 s | 77.8 s | 19.3 s | 46.0 s |

Times use the same scheduled reboot trigger as the previous qualification,
except the final column which begins when re-enable was requested. An earlier
153 physical reboot also passed data/replication recovery with controller election
at 17.0 seconds and NodeNotReady at 47.4 seconds, but a qualification-only OTP
identifier was rejected before publication, so the drill was repeated. All
canonical tests lost the active controller leader. Both 155 and 152 lost the
PostgreSQL primary. The 60-second public recovery target remains unmet in those
two cases. Maximum observed NATS client reconnection and shared OTP worker
readiness were 19.3 and 17.6 seconds respectively; 7/7 affected surviving
connections recovered without restarting their pods. All seven JetStream groups
converged automatically in each physical drill, and all five production groups
were current after fixture cleanup. There were zero corrective evictions because
the previous replication stall did not recur. The quorum-fenced eviction logic
remains locally tested and the real scheduled job's retry and health checks were
qualified; an actual stale-follower eviction has not yet occurred in the LAN run.

All 113 original tables were retained, 105 exact hashes remained unchanged, and
original-row comparisons on the eight changed control-plane tables showed zero
missing original rows. Appliance and cluster identities, database passwords,
all nine retained provider claim identities, six objects, six acknowledged
messages, thirty database fixture rows and the durable acknowledgement floor
were preserved. Three synthetic OTP events were handled by the shared worker
and precisely removed. All qualification fixtures and temporary remote staging
were deleted after verifying both production consumer acknowledgement floors and
the final production streams. All three encrypted portable checkpoints passed
independent verification and original/final contents compare successfully.
Both final zonctl status and verify passed after backup application resumption.
The existing Bills and Water Can application locks, public routes and workload
health passed; authenticated mini-app API checks remained unrun without sessions.

Evidence is retained locally at `/Users/zoncaesar/.run/zon-election-broker-live-20261231T153807Z`.

### Reduce primary election and public recovery below 60 seconds

The last LAN qualification isolated the remaining delay to Kubernetes node
failure detection, PostgreSQL promotion and UI readiness. For the two nodes
that hosted the PostgreSQL primary, node readiness changed at approximately
46 seconds, the primary became writable at 71 seconds, and the public UI
recovered at 78–83 seconds. The next qualification will measure each stage
using the same reboot trigger, along with NATS and channel recovery.

Apply the following changes in order through the existing deployment policy.

| Policy | Previous HA setting | Revised HA setting |
| --- | --- | --- |
| Kubelet node lease duration | 40 s | 20 s |
| Kubelet lease renewal / status update | 10 s | 5 s |
| Controller node-monitor grace | 30 s | 20 s |
| Controller monitor interval | 2 s | 2 s |
| CNPG primary lease duration / renew deadline / retry | 15 / 10 / 2 s | 10 / 6 / 1 s |
| CNPG readiness and liveness probe period / failure count | 10 s / 3 | 5 s / 6 |

The HA availability flag selects the timing policy independently of inventory
size. Standard availability uses upstream defaults. Kubelet status report
frequency remains five minutes. K3s owns the kubelet configuration drop-in,
controller arguments and systemd HTTP/2 transport settings. The existing
sequential recovery-policy rollout requires healthy inventory and stateful
providers before restarting each server and verifies its renewed lease and
effective lease duration afterwards. Fresh cluster finalization also checks
the effective lease duration on each inventory member. During a coordinated
rollout, old and new heartbeat intervals may briefly coexist.

The CNPG lease keeps a margin between its renewal deadline and expiry
(6 + 1 + 1 seconds for retry and default isolation request timeout, below
10 seconds). Liveness and readiness retain equal nominal failure windows.
Primary isolation, synchronous durability and failover quorum continue to
govern promotion. Startup probes retain operator defaults. The chart derives
this policy from the same availability flag as the installer. See
[CNPG primary lease](https://cloudnative-pg.io/docs/1.31/failover/#tuning-the-primary-lease)
and [CNPG instance manager](https://cloudnative-pg.io/docs/1.31/instance_manager/).
The release retains the existing database image and operator pins.

The UI serves its static application documents independently of API readiness.
The service version endpoint and the underlying API readiness probes still
report their respective upstream health. Browser bootstrap and subscribed
read resources retry temporary network and server failures every four seconds
for up to one minute after the initial failure. Existing data and valid
authentication are retained across transient errors. Retry timers are scoped
to the current view or session, and mutations remain explicitly initiated.

Qualification proceeds through the existing signed release loop on both
standard one-server and HA inventory profiles. Verify effective node leases,
CNPG lease and probes, live primary fencing, each database and mini-app
workload's readiness, public routes and end-to-end read recovery. Reboot each
LAN node individually, including the active PostgreSQL primary and controller
leader, and verify all acknowledged database writes, retained mini-app data,
objects and JetStream messages and consumer progress. Record public static
shell delivery separately from authenticated API recovery. The target is
complete public and database recovery below 60 seconds with zero loss of
acknowledged writes. Only real installed failure drills can establish the
observed recovery times.


#### LAN primary election and public recovery qualification, 31 December 2026

Signed release `0.1.22-ha-recovery.20261231170028` passed the normal
data-preserving release loop on the first attempt. The signed platform source
was `f894d1f9ed9165f47f33ddc98298edc47de107f0`, installer
`7ac73297f049527057437cbd095e6001646d37f7`, standalone UI
`a2235a54ac07ec3caabbe6ea9c2327d96785b827` and release source
`352bd5fd99267c6bcfe883b5ffd06bcbbd721061`. The Bills and Water Can
Zonapp release locks remained valid. All three enrolled servers downloaded
and verified the signed packs directly from the LAN artifact distributor.

The installed node leases all had the intended 20-second duration. The
CNPG Cluster declared a 10/6/1-second primary lease policy, its active
primary held a 10-second lease, and all three PostgreSQL instance pods
had matching five-second readiness and liveness probe intervals with six
failures and a five-second timeout. Required synchronous durability,
failover quorum and primary isolation were verified on the installed resources.

| Node | Controller election | NodeNotReady | PostgreSQL writable | Public recovery from trigger | Longest observed public request interruption | NATS client reconnect (slowest established) | All NATS groups current after re-enable |
| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: |
| 155 | 18.6 s | 38.9 s | 59.1 s | 63.9 s | 57.0 s | 13.5 s | 27.0 s |
| 153 | 17.6 s | 38.9 s | Continuously writable | 41.1 s | 34.0 s | 16.4 s | 27.0 s |
| 152 | 15.3 s | 36.4 s | 55.5 s | 59.3 s | 47.5 s | 16.1 s | 49.5 s |

Times use the previous qualification's scheduled reboot trigger, including
the deliberate four-second scheduling delay, except the observed public
request interruption (first unsuccessful request start to stable successful
response on that route) and broker re-enable columns. The public probe
includes a database-backed setup status read alongside the UI, session
gate, Bills and Water Can routes. All static UI and Water Can samples
succeeded during each canonical outage. The public interruption intervals
were below 60 seconds and both promoted PostgreSQL primaries were observed
writable within 60 seconds of the trigger. The conservative public RTO
target remains unmet for node 155 by 3.9 seconds. The prior qualification's
worst measured public recovery was 82.9 seconds and worst PostgreSQL writable
recovery was 71.5 seconds. CNPG selected the new primary 41.9 and 39.4
seconds after the trigger for 155 and 152 respectively; the first sampled
writable responses followed 17.2 and 16.1 seconds later. Public recovery
followed another 4.8 and 3.8 seconds later.

Four physical reboots were performed one at a time. The initial 152 drill
passed all durability and rejoin checks, but a devhost disk-capacity
interruption affected its timing samples. The regenerable Go build cache
was cleared, monitoring resumed, and 152 was repeated after it became
the PostgreSQL primary. Only the repeat is used for 152's timing
qualification. The original 153 and 155 outage samples covered their
complete outage windows. Each canonical test lost the active
controller-manager leader; 155 and the 152 repeat also lost the primary.
All five observed affected surviving NATS client connections reconnected
with their pod identity and restart count preserved. All replication
groups converged automatically after every rejoin, with zero corrective
evictions. The shared OTP worker acknowledged four expired synthetic
events, which were then precisely removed.

All 113 original tables were retained, with 105 exact content hashes
unchanged and zero missing original rows in the eight changed control-plane
tables. Across the original three drills and the repeat, 20 database
fixture records, four objects and four replicated messages were written
during outages and verified, in addition to all baseline fixtures. All
nine retained provider claims, appliance and cluster identity, audited
credential sets, managed database passwords and production consumer
acknowledgement floors were preserved. Both encrypted portable recovery
checkpoints passed independent verification; the final comparison
preserved the five database inventories, production object contents,
streams and durable consumer inventory. All synthetic fixtures and
temporary remote staging were removed. Final zonctl status and verify
passed after the backup resumed the application workloads; all
production JetStream groups were current. Authenticated customer and
provider mini-app API checks remained unrun without those sessions.

Evidence: `/Users/zoncaesar/.run/zon-primary-recovery-20261231T170028Z`.

### Qualify a 50–55 second recovery window

The installed instance-manager logs from the last primary losses explain the
remaining delay. During loss of node 155 the controller selected the new primary
at about 42 seconds, the candidate acquired the primary lease at 53 seconds,
and PostgreSQL promotion completed at 54 seconds. The surviving standby
restarted streaming at about 63 seconds, CNPG published the restored failover
quorum at 63.4 seconds, and the public database-backed setup route recovered
at 63.9 seconds. On the repeated node 152 loss, promotion completed near
50.3 seconds, quorum was published at 57.1 seconds, and the last public route
recovered at 59.3 seconds. The instance logs show an unchanged-lease wait of
about ten seconds and a standby WAL retrieval cadence of approximately five
seconds. The installed PostgreSQL settings confirmed a five-second
`wal_retrieve_retry_interval` and five-second `wal_receiver_timeout`.

Implement the following changes in order using the existing
`deployment.availability` policy. The shorter settings apply to HA
availability independently of inventory size. Standard availability retains
its existing timings. The installer projects a single chart-level availability
value for the CNPG and application readiness policies.

| Policy | Current HA | Revised HA |
| --- | --- | --- |
| Controller-manager election lease / renewal / retry | 10 / 7 / 2 s | 8 / 5 / 1 s |
| Kubelet node lease duration / renewal interval | 20 / 5 s | 16 / 4 s |
| Controller node-monitor grace | 20 s | 18 s |
| Controller node-monitor period | 2 s | 2 s |
| PostgreSQL WAL retrieval retry interval | 5 s | 2 s |
| PostgreSQL receiver timeout | 5 s | 5 s |
| Dependency readiness period / timeout / failure threshold | 3 / 2 / 2 | 2 / 2 / 3 |

The node-monitor grace remains greater than the existing 15-second HTTP/2
transport-detection budget and allows more than four normal heartbeat
intervals. Roll the node policy sequentially through the normal release
coordinator, waiting for the actual renewed lease and healthy providers
between servers. PostgreSQL's supported WAL retrieval interval controls
standby retry cadence during promotion and timeline changes. CNPG keeps
its 10/6/1-second primary lease, paired readiness and liveness probes,
primary isolation, synchronous durability and failover quorum. This phase
uses the shared dependency readiness helper for all applicable services and
mini-apps, retaining the nominal six-second failure window. See the
[Kubernetes controller-manager flags](https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/),
[PostgreSQL 16 replication parameters](https://www.postgresql.org/docs/16/runtime-config-replication.html)
and [CNPG failover policy](https://cloudnative-pg.io/docs/1.31/failover/).

Local verification covers effective installer policy selection, fresh
and enrolled rollout and rollback, chart render and schema contracts,
the required CNPG safety fields, and shared readiness across standard
and HA deployments. The next signed LAN qualification must verify all
effective controller and node lease timings, the WAL retrieval setting on
each database instance, and the application readiness timings. Keep a
continuous timestamped probe of actual synchronous transaction commits
using a dedicated test table and unique fixture IDs. Measure successful
commit acknowledgement, public API recovery, controller election,
promotion, standby streaming and restored quorum separately. A ready or
read-write PostgreSQL role alone does not establish that writes can commit.
Verify every acknowledged fixture after each outage; remove only the
qualification fixtures. Repeat simultaneous primary and controller-leader
loss, exercise temporary network partitions, preserve the production
data and quorum controls, and demonstrate convergence after rejoin.

The acceptance target is stable public and committed database recovery
within 60 seconds from the same scheduled reboot trigger, aiming for
50–55 seconds to provide margin. For a loss of quorum, verify that unsafe
promotion and writes remain blocked until the required quorum is
available. Only consider shortening the primary lease further if measured
results justify it and the isolation/fencing margins can be qualified.

#### 2026-12-31 signed LAN qualification

The normal release loop published and installed
`0.1.23-ha-latency.20261231181410` on the existing three-server LAN cluster
on its first attempt. The signed platform and UI inputs were
`a1e9be97e46703bd1e87c2f767b05941831a4576` and
`8db12ebabb254e0605acb42e64cbadbfd72ebc97`, and the installer source was
`df85352f5672c7d088fc1041247041fc78c4dd75`. The installed release gates
passed, including the three direct API endpoints, ingress connectors and
the published Bills and Water Can versions. The effective settings
matched the revised policy, including the two-second WAL retrieval
interval on each PostgreSQL instance, all three 16-second node leases
and the nine applicable application readiness probes at 2/2/3.

Each physical test rebooted one server, held it inactive until the
surviving workloads were verified, and waited for complete convergence
after rejoin. The additional repeat lost the primary and Kubernetes
controller-manager leader together. Separate partition tests assessed
host-path isolation and comprehensive isolation of both host and pod
traffic. The following times include the scheduled reboot trigger delay.
Public HTTP recovery covers the five sampled routes, with client TCP
connection timeouts recorded separately. The all-public-samples column
includes these timeouts, even when a later isolated timeout occurs after
healthy application responses have resumed.

| Disruption | Successful synchronous commits | Public HTTP recovery | All public samples |
| --- | ---: | ---: | ---: |
| 152 physical loss | Continuous | 33.50 s | 43.08 s |
| 153 physical loss | Continuous | 36.33 s | 87.46 s |
| 155 physical primary loss | 43.16 s | 44.13 s | 82.26 s |
| 152 comprehensive peer partition | 40.80 s | 46.33 s | 46.33 s |
| 155 repeat, primary and controller leader loss | 56.22 s | 58.43 s | 73.96 s |
| 152 host-path partition | 124.02 s, after reconnect | 125.21 s | 125.21 s |

All four physical tests and the comprehensive peer partition restored
successful synchronous writes and public HTTP responses within 60
seconds. The combined primary/controller loss has a narrow margin. The
strict public acceptance criterion remains open. During the 153 and
155 physical tests and the combined repeat, isolated client TCP
connections to the public hostname timed out before TLS at 84.3, 80.1
and 71.9 seconds respectively. Other routes continued to respond, and
similar connection timeouts were recorded between physical outages.
Keep these raw observations alongside the application recovery measures.

The host-path partition was held for 106.30 seconds. The surviving
Kubernetes API servers remained Ready, but the isolated CNPG operator's
lease continued renewing and the surviving operator logged timeouts
against the Kubernetes API service. The database cluster remained in
the instance-status extraction error phase; no synchronous write probe
acknowledged a commit during isolation. After peer traffic was restored,
the same primary resumed and the cluster converged. The comprehensive
partition test installed protected, automatically expiring packet
filters covering peer-node and peer-pod traffic; the old primary's local
PostgreSQL socket became unavailable at 9.00 seconds, the surviving CNPG
operator acquired leadership at 16.65 seconds, and the new primary
acknowledged synchronous commits at 40.80 seconds. All test rules were
removed and all three servers returned to readiness. The asymmetric
connectivity case requires further investigation of CNPG operator
leadership and progress when a controller can renew its lease while
database instance-status requests fail. Retain isolation, primary lease,
synchronous quorum and required durability protections for that work.

Kubernetes controller-manager elections completed in 13.23, 15.47 and
14.89 seconds when its incumbent node was lost. Existing NATS clients
reconnected within 12.40–27.05 seconds with surviving pod identities and
restart counts preserved. The four physical rejoin tests restored all
seven measured JetStream replication groups within 21.78–40.50 seconds,
without corrective broker eviction. Each physical test acknowledged an
expired synthetic OTP via the real shared worker and verified new
objects, messages and database records while a node was unavailable.

Across the two fixture batches, all 1,488 acknowledged synchronous
transactions out of 1,754 attempts were verified by unique ID and
payload hash after recovery, and no acknowledged transaction was
missing. All 113 original tables remained, with 106 exact content
hashes unchanged and the original rows of all changed tables retained.
The nine provider claims, application identities, mini-app content,
credential sets and database passwords were retained. Synthetic database,
object, message and expired OTP fixtures were removed after verification.
The pre-release and two post-drill encrypted portable checkpoints passed
independent artifact and database verification. The final checkpoint
retained both identities, all five database inventories, original object
contents, production streams and durable consumers. Production consumer
acknowledgement floors were preserved, all five production replication
groups were current, and final zonctl status and verify passed.
The Bills and Water Can workload readiness, public pages, authorization
gates and storage durability were exercised. Authenticated individual
customer and provider transactions remain unrun without those sessions.

Evidence: `/Users/zoncaesar/.run/zon-ha-latency-qualification-20261231T181410Z`.

### Asymmetric network partition recovery

The signed LAN qualification identified two different API paths during the
host-path partition. The affected CNPG operator could continue reaching the
shared Kubernetes API Service through pod-originated traffic and renewing
its controller lease, while its instance-status requests failed. The
surviving controller also experienced timeouts selecting the unavailable
API endpoint. The old database primary became unavailable, no synchronous
write was acknowledged during the 106-second isolation, and writes
resumed only following reconnection. Complete host and pod isolation
already exercised automatic controller and database failover successfully.

Make local Kubernetes API connectivity part of CNPG lease ownership.
Each enrolled embedded-etcd server has its own API listener at port 6443
and a TLS SAN derived from the validated inventory. Use the supported Kubernetes
downward API field `status.hostIP` for `KUBERNETES_SERVICE_HOST` and set
`KUBERNETES_SERVICE_PORT` to `6443` in both the upstream CNPG operator
deployment and the product CNPG Cluster's instance environment. The
mounted service account and trusted cluster CA authenticate that connection
normally. The controller deployment retains its distinct-host placement
and adds required inventory-node affinity. The local-volume placement
already binds the PostgreSQL instances to the enrolled servers, and
the database network policy permits the inventory API endpoints.

When the local embedded-etcd member loses its path to quorum, its API
cannot commit lease renewals. The isolated operator's existing lease
expires and a controller on a healthy server can acquire leadership.
The isolated database instance manager also loses its local API lease
renewal path, so CNPG's existing primary isolation and promotion rules
can execute. A failure to reach the required database quorum must continue
to block promotion. This policy avoids a separate controller or watchdog
that could compete with CNPG for ownership. It applies to both standard
and HA availability using the same inventory-based architecture, including
a single enrolled server. A single-server loss still requires that server
to recover.

Apply the policy using the existing pinned CloudNativePG 1.31.0 operator
chart and signed product chart in a full infrastructure release. The
operator rolls one replica at a time with no required spare placement
slot; the CNPG operator directs the database instance reconciliation and
preserves the retained local volumes. Install and upgrade wait for the
operator rollout and verify each ready controller's actual node, host IP,
and API environment, followed by the same effective checks on every
PostgreSQL instance, the observed ready primary and the existing WAL
retry policy. Retain primary isolation, required synchronous durability,
failover quorum and the existing lease timings.

Local qualification must render the checksum-verified upstream operator
chart for one and three servers, exercise the product Cluster render for
standard and HA profiles, and reject stale, misplaced or incorrectly
bound pods at the installer readiness gate. The normal release remains
manifest-driven and air-gapped; this change adds no runtime inputs.

After local verification, the next signed LAN qualification should:

1. Exercise the three sequential physical failures and simultaneous
   primary/controller loss with continuous acknowledged synchronous
   writes, verified fixture integrity and full provider convergence after
   each rejoin.
2. Repeat the observed host-path partition with the PostgreSQL primary
   and CNPG controller leader on the affected node if they are naturally
   co-located. Keep the fault active until the surviving controller
   acquires the lease and synchronous commits recover independently of
   network restoration. Confirm the isolated operator and primary can no
   longer renew through their local endpoints. Exercise comprehensive
   host/pod isolation as well, and confirm a lost database quorum still
   prevents unsafe promotion.
3. Record the first and last failed public TCP/TLS/HTTP samples and stable
   successful responses separately from confirmed database commits.
   For fault types with reachable surviving quorum, the target remains
   stable service recovery within 60 seconds. A partition that preserves
   local API quorum but independently blocks database instance traffic is
   a separate fault shape to observe during qualification.

Keep public monitoring as a developer-side, finite GET sampler. The
optional `scripts/monitor-public-ha.py` command captures the five-route
qualification using the existing core UI/auth/setup checks and the named
mini-app pages. It records HTTP status, content validity, DNS, TCP, TLS
and response timing, the connect address and probe timestamps. It performs
no automatic retries. A second observer on an independent network can
run the same command with the same duration; a separate direct-origin
observer can use `--resolve` if its DNS/TLS configuration supports that
path. For example, with the desired public origin supplied through the
local shell:

```bash
python3 scripts/monitor-public-ha.py \
  --origin "$PUBLIC_ORIGIN" --duration 240 \
  --mini-app bills=Bills --mini-app 'water-can=Water Can' \
  > public-availability.jsonl
```

A TCP timeout before TLS is recorded as an observed client connection
failure. Compare it with the independent public and direct-origin
samples before attributing it to appliance recovery. Keep the existing
normal release gates and application readiness checks.

References: [Kubernetes Downward API](https://kubernetes.io/docs/concepts/workloads/pods/downward-api/),
[client-go in-cluster API configuration](https://github.com/kubernetes/client-go/blob/master/rest/config.go),
[CNPG 1.31 failover policy](https://cloudnative-pg.io/docs/1.31/failover/),
and [CNPG 1.31 instance configuration](https://cloudnative-pg.io/docs/1.31/cluster_conf/).

#### 2027-01-01 qualification finding and ingress correction

The first signed candidate, `0.1.24-ha-partition.20270101001332`,
completed the normal retained-data release loop. Runtime inspection
confirmed the local API environment on both CNPG controllers and all
three PostgreSQL instances. During the host-path partition of the
PostgreSQL primary on node 152, its primary lease stopped renewing and
a surviving instance acquired the lease. Both continuous synchronous
commit probes first recovered about 47 seconds after the trigger. A
later isolated connection failure on one observer extended its raw
stable-sample time to 125 seconds. The acknowledged records survived.

The independent public clients nevertheless continued to receive
intermittent HTTP 503 responses while the partition was held. On the
isolated server, K3s was activating and direct UI/auth requests returned
503, yet the host Cloudflare connector and its localhost readiness
file continued to report a usable Traefik socket. Both surviving LAN
server endpoints returned the expected responses. This is an origin
availability defect during the asymmetric partition, distinct from the
previously observed client TCP connection timeouts before TLS.

The existing host origin bridge must require both a running local K3s
service and a successful local Kubernetes API `/readyz` response
before considering its last known Traefik route eligible. The local
API readiness includes its datastore health. EndpointSlice discovery
and UID-scoped transport probing use the same existing route
configuration. A brief discovery failure while the local API remains
ready can retain its previous reachable endpoint. The existing three
consecutive failure debounce governs connector withdrawal, and a
healthy API and ready endpoint automatically reconnect the connector
after rejoin. This adds no new service, configuration or external
dependency.

The local shell fixture must cover an API that loses readiness while
the Traefik TCP socket continues to accept connections, K3s
activation, withdrawal after consecutive failures, and automatic
recovery. It also verifies that healthy peers, transient discovery
failures and short local API interruptions retain the existing
connector behavior. Repeat the full physical and asymmetric
qualification on the corrected signed release; preserve both observers'
raw measurements and the original recovery checkpoints.

#### 2027-01-01 corrected signed LAN qualification

The corrected retained-data release `0.1.25-ha-partition.20270101003226`
completed the normal release loop on its first attempt. The signed
platform/UI pins select `f405189643b5af1cf23823646d51cea5ae17248c`
and `98ee90671151cceb42a3c7ac8094f319ece8b784` respectively. Installer
commit `61f5a1be9b5c7248167a3b1fd9c1620df3c3d9` contains the connector
correction. The existing signed Bills and Water Can releases were
retained. The live installation matched the corrected origin bridge
on each server; both CNPG controllers and all three PostgreSQL instance
managers used their own node's Kubernetes API endpoint.

All six fault scenarios completed with no errors in the drill reports,
with the failed member restored and all data verified before starting
the next scenario. Recovery is measured in seconds from the scheduled
fault trigger to the first stable acknowledgement/expected response,
including the time until the last failed sample. HTTP covers the UI,
authentication, setup, Bills and Water Can routes across both public
observers. Raw public timing also counts DNS/TCP/TLS failures before
an HTTP response exists.

| Scenario | Stable synchronous SQL writes | Public HTTP (both observers) | Second observer raw public | Devhost raw public |
| --- | ---: | ---: | ---: | ---: |
| Asymmetric PostgreSQL primary partition (152) | 48.313 | 49.023 | 48.127 | 75.130 |
| Asymmetric CNPG leader partition (153) | 31.172 | 42.291 | 33.720 | 80.031 |
| Full partition of PostgreSQL primary and CNPG leader (155) | 51.060 | 53.655 | 52.929 | 67.703 |
| Physical outage of 153, controller-manager and CNPG leader | 0 | 35.271 | 35.271 | 97.481 |
| Physical outage of 152, controller-manager and PostgreSQL primary | 52.809 | 55.145 | 54.881 | 126.154 |
| Physical outage of 155, controller-manager, CNPG leader and PostgreSQL primary | 54.484 | 57.510 | 56.129 | 137.543 |

- The asymmetric tests kept the affected node reachable from the test
  host and public network while blocking the selected cluster paths.
  The isolated connectors withdrew within 9.736–14.602 seconds in all
  three partition scenarios, including the full partition. The old
  PostgreSQL primary was observed fenced before the new writable primary
  recovered. The CNPG leader transfer was observed within 23.692 seconds
  in the full partition; the new primary lease was observed within
  44.713 seconds. The connectors reconnected automatically at rejoin.
- All three physical outages induced controller-manager leadership
  transfer, observed in 13.68–14.49 seconds. When the old PostgreSQL
  primary was lost, the new writable endpoint was observed in
  52.38–52.53 seconds. The 153 outage preserved uninterrupted SQL commits.
- Surviving auth and channel-integration clients connected to new NATS
  brokers in 14.49–16.01 seconds when their broker was lost. Pod UIDs and
  restart counts were unchanged. The real OTP worker acknowledged test
  events while each physical node was offline. All replicated JetStream
  groups became current again within 25.65–52.16 seconds from returning
  broker rejoin, with zero recovery evictions. All five production
  replication groups were current after fixture removal and durable
  consumer acknowledgement floors were preserved.
- There were 2,104 continuous SQL commit attempts on the corrected
  release, including 1,897 acknowledged transactions. Every acknowledged
  row and its payload were verified; six additional rows whose client
  acknowledgement was indeterminate were also present and verified.
  The first candidate separately preserved all 661 acknowledged rows.
  Fresh SQL writes across all five databases, object writes and durable
  stream writes succeeded during the corrected outages. All eight
  synthetic object/stream records (two baseline and six outage records)
  were verified before fixture removal. The pre/post production row
  audit found no missing original rows, no reduced table row counts and
  unchanged mini-app identities and claims. Changes to the eight
  control-plane tables were audited as release, maintenance, audit and
  session updates; all other audited tables were identical.
- The encrypted portable recovery checkpoints before and after the
  exercise independently authenticated all required artifacts, including
  all five database dumps, original object contents, production streams,
  durable consumer inventories, appliance and cluster identities. Final
  `zonctl status` and `zonctl verify` both passed, all three nodes returned
  to health and only the drill fixtures and staged tools were removed.
  No factory reset was required. The mini-app qualification covered
  workload availability, public entrypoints, retained storage and the
  Bills database. Authenticated end-user/provider business transactions
  were outside the authorized test scope.

The application-layer recovery objective of less than 60 seconds was
met for every corrected scenario. The strict public client objective
remains open: the devhost recorded 65 intermittent TCP connection
failures before TLS across the six outages, extending its raw sampling
windows up to 137.543 seconds. The second observer (a separate LAN
build host sharing the WAN connection) experienced zero such failures
and all of its raw recovery measurements were under 60 seconds. Keep
both metrics and phase-specific timeout monitoring. This evidence
establishes the connector-origin correction and observed application
recovery, while the source of the isolated devhost connection failures
remains unproven. The LAN exercise alone cannot establish a universal
end-to-end public client recovery guarantee.

Evidence (protected local qualification directories):

- Initial candidate: `/Users/zoncaesar/.run/zon-ha-partition-qualification-20270101T001332Z`.
- Corrected candidate: `/Users/zoncaesar/.run/zon-ha-partition-qualification-20270101T003226Z`.
- Corrected release report: `/Users/zoncaesar/.run/appliance-release-loop/20270101T003451Z/attempt-1/release-run/release-report.md`.
- Corrected qualification records include `actual-recovery-metrics.json`,
  `commit-verification.json`, `controller-broker-metrics.json`,
  `nats-failover-metrics.json`, `post-drill-comparison.json`,
  `changed-table-row-audit.json`, `backup-content-comparison.json`,
  `production-consumer-ack-floor-comparison.json`, `final-nats-convergence.json`,
  `final-zonctl-status.json` and `final-zonctl-verify.json`.

#### 2027-01-01 public connectivity diagnosis and closure

The remaining public connectivity timeout was reproduced without any node
failure or release activity. Historical qualification samples show that the
devhost's TCP timeout frequency was similar during and between outages. The
build host, on the same LAN and WAN connection, recorded zero TCP timeouts.

| Observation | Devhost | LAN build host |
| --- | ---: | ---: |
| TCP timeouts during fault windows | 65 / 1,875 | 0 / 1,995 |
| TCP timeouts between fault windows | 33 / 1,040 | 0 / 1,095 |
| Healthy-cluster probes using the original two-second connection budget | 7 / 390 | 0 / 400 |
| Direct TCP socket connections to the two Cloudflare IPv4 addresses taking at least two seconds | 3 / 112 | 0 / 120 |

The healthy-cluster comparison also pinned each of the two public IPv4
addresses and requested `/cdn-cgi/trace`, an endpoint
[served by Cloudflare](https://developers.cloudflare.com/fundamentals/reference/cdn-cgi-endpoint/).
Four of 196 devhost edge-only connections took at least two seconds to
establish TCP; all 200 corresponding build-host connections established in
under 33 milliseconds. With a six-second connection budget, all 588 devhost
HTTP samples and all 600 build-host samples completed successfully, including
the application and independent control endpoints. The TCP-only probe bypassed
DNS resolution for the Cloudflare addresses, curl, TLS, and application HTTP;
the longest successful devhost connection took 3.014 seconds. Connections to
the non-Cloudflare control were consistently fast in both observations.

The evidence localizes the intermittent delay to the devhost's path to the
Cloudflare edge, with the specific device, network or routing cause still
unconfirmed. The six corrected failover scenarios had stable application HTTP
and synchronous SQL recovery below 60 seconds across both observers, and the
second observer also met the raw public target. Close the platform ingress
failover gap on this evidence. Retain the devhost raw client measurements and
track client-to-edge availability separately from origin/application recovery.
On production, sample public access from at least two independent networks
and retain an internal health check plus phase-specific connection timing.
Further connector or ingress modifications require evidence of an origin-side
failure. No product changes or additional node outages were needed for this
diagnosis.

Evidence: `/Users/zoncaesar/.run/zon-public-connectivity-diagnosis-20270101T011207Z`
(`summary.json`, the original-monitor, edge HTTP and TCP-only samples).

### 2027-01-01 production readiness review

**Tracking status: deferred.** The five items below are the recorded production
readiness backlog. Pause further HA implementation and disruptive qualification
at the current LAN milestone. Revisit this backlog when preparing an actual
production deployment and a suitable production-shaped qualification target is
available. The technical findings and proposed acceptance evidence are retained
for that review; the items remain pending until their applicable production
gates are satisfied. Development and other product work can continue using the
current qualified LAN baseline.

The qualified baseline is the signed `0.1.25-ha-partition.20270101003226`
`application-core` LAN release. All three individual server outages and three
partition scenarios satisfy the observed application recovery target; all
1,897 acknowledged SQL transactions survived, and JetStream, object data,
ingress, application workloads and mini-app storage recovered. Single-/three-node
portable recovery was physically exercised in earlier signed releases; current
portable backup artifacts independently verify. These are strong N-1 results for
temporary outages where the failed server and its volumes eventually return.
Production acceptance also needs evidence for a permanently lost server, an
independent disaster recovery point, actual application transactions and the
chosen production environment. Use the existing profile and signed inventory
architecture for each of these gates.

| Priority | Remaining gate and evidence | Minimum production acceptance |
| --- | --- | --- |
| 1 | **Permanent server loss and replacement.** All physical drills restored the original server and its storage. `appliance-ctl/cmd/zonctl/cluster_commands.go` and `three_server_lifecycle.go` explicitly block embedded-etcd node removal and independent node lifecycle changes. While a failed server is absent the deployment lacks its original redundancy. | An explicit, inventory-driven, resumable replacement workflow from a surviving server. Fence the failed member and withdraw its routing, retain the surviving quorum and confirmed data, enroll a replacement from the signed release, reconcile the membership/receipt and storage placement, rebuild CNPG, JetStream and object replicas, then restore ingress eligibility. Qualify non-bootstrap and bootstrap replacement with a blank disk and verify the old member cannot rejoin. Test interrupted replacement and another outage only after full redundancy is restored. The normal release loop consumes the resulting inventory. |
| 2 | **Operational disaster recovery.** The verified portable backup is a point-in-time logical recovery set taken with writers quiesced and all members healthy. `appliance-ctl/docs/backup-restore.md` documents the on-demand export and separate key. The current qualification does not establish recurring off-appliance backup delivery, alerting on missed recovery points, or a restore of the latest signed release with its current managed Zonapp databases onto a fresh production-shaped inventory. | Agree the disaster RPO/RTO and acceptable backup maintenance window. Start with a scheduled, verified encrypted recovery set off the cluster, protected retention, separately held keys and original signed release inputs, plus pre-upgrade backup and missed-backup alerts. Perform a clean latest-release recovery drill with Bills, Water Can and real test data, recording time/data recovered. The existing product ADR 0006 proposes 24-hour RPO and four-hour RTO for initial single-node recovery; agree whether these are acceptable for production and payment-related data. Continuous PostgreSQL WAL/PITR and coordinated recovery of other providers become necessary if the agreed RPO or backup window requires them. Distinguish this disaster RPO from zero lost acknowledged transactions during tolerated N-1 failures. |
| 3 | **Authenticated application failover.** The signed release report explicitly records five authenticated mini-app checks as unrun. The outage probes proved public entrypoints, real expired OTP worker acknowledgement and database/provider persistence. | Seed test operator/Zonity admin, customer and provider identities with representative Bills and Water Can data. Exercise login/session, provider and customer actions, recurring billing and payment references, Water Can orders, and channel delivery across a primary/broker/ingress outage. Verify authorization, transaction effects, retry/deduplication, and all records after recovery. Test quorum loss separately with disposable fixtures to demonstrate that unsafe writes stop. Fix only reproduced product defects. |
| 4 | **Production environment and capacity qualification.** The approved private three-AZ AWS provisioning, regional ALB and release delivery plan is still proposed; the release checkout has no Terraform module. LAN tests used local XFS storage and one shared WAN. | Implement the approved minimum private AWS provisioning and signed-release delivery path using the common profile; exercise an isolated three-AZ target with actual network/volume/ingress settings, authorized private management, independent public observers and off-cluster backup destination. Run the same fault suite for node/AZ loss, replacement and recovery. Measure latency, replication and resource/disk headroom on two survivors under representative traffic and background jobs, including backup operation; keep the 60-second application objective and zero lost acknowledged N-1 data. Separate optional capabilities from the planned application-core profile. |
| 5 | **Safe day-2 operations and observability.** Same-K3s coordinated signed upgrades have passed real LAN release loops. The installer rejects changing the K3s version or CNPG operator/operand pins by that path. Current evidence is mainly active probes and command-driven checks. | Document and rehearse pre-upgrade backup, interrupted coordinated application upgrade/resume and recovery-based rollback on the chosen profile. Establish a documented maintenance/recovery route for substrate upgrades before an upgrade is required. Add simple independent alerts for lost quorum/member, under-replicated database/broker/storage, failed backups, unhealthy ingress and insufficient capacity, using existing health evidence. A specific alerting stack, selective service deployment or zero-downtime substrate upgrades can be chosen later when required. |

When this backlog is reopened, the proposed sequence is permanent server
replacement first, then scheduled
off-appliance backup and recovery. Qualify the authenticated app workflows
alongside these tasks, and implement the planned cloud environment and validate
all gates together against its real failure domains. Carry forward the current
normal release loop and use the separate, explicitly authorized fault tests.
The minimum go-live scope is the selected application-core profile and its
enabled Zonapps. Five-node/two-failure availability, additional profile-specific
capabilities, optional LAN VIP, external data providers, native same-cluster
etcd restore when fresh portable recovery meets the agreed RTO, finer-grained
service releases and further ingress timing optimization are outside the initial
go-live gate unless selected or required by the agreed recovery targets.

This review changes the plan and acceptance priorities only. It leaves current
release pins, deployment configuration and code intact. The LAN platform
ingress gap is closed; production go-live remains conditional on the gates above.

#### 2027-01-01 independent review of the preceding 48 hours

Reviewed the active repository histories and cumulative source diffs from the
first preceding commit in the review window through the signed LAN baseline
and deferred-plan commit. The review covered the shared deployment policy and
chart/installer/release inputs, node-local API leases and ingress routing,
PostgreSQL schema and replica coordination, JetStream replication and delivery
journal, object and portable recovery, Geo snapshots, automation/audit/metadata
shared state, host agent placement, UI read recovery and both managed Zonapps.
The platform and UI revisions, UI/OpenAPI revision, and AMD64 Zonapp release
commit/tag/digest lock are aligned. The signed LAN qualification remains valid
within its measured single-member-failure scope. No production deployment or
additional real cluster mutation was performed for this review.

**Confirmed defect addressed during review.** A repeat of the local native
JetStream migration test using NATS 2.10.26 restored the singleton into three
members, verified new acknowledged messages through all three outages and
rejoined every member, then stalled during the reverse backup. Independent
requests to all three brokers returned healthy stream and durable consumer
state. The stalled test's goroutine stack identified `ExportMessaging` waiting
inside `StreamInfo` with the one-hour recovery-set context. A request lost
during a leader transition could therefore keep the backup's writer fence in
place for up to an hour even when the providers had recovered.

The installer now bounds stream/consumer name and information reads to five
seconds per attempt with up to three attempts on transient failures; permanent
errors and parent cancellation stop the read. Mutating metadata requests use
their own bounded request timeout, while the existing native snapshot and
chunk-restoration handling and verified writer-fence rules are retained. The
45-second stream-convergence check has an actual context deadline. The native
test rerun preserved all three acknowledged outage messages, the original
stream contents and durable consumer acknowledgement state in both inventory
directions. Regression tests cover a lost response, permanent failure, retry
limit and overall cancellation. This is an installer-only change; no product,
UI, Zonapp or third-party artifact pin changes are required.

**Additional production safety findings.** These refine the existing five
deferred items. Give the first four priority when preparing a data-bearing
production deployment. The first item also applies to any future maintenance
operation that deliberately restarts multiple retained-storage servers.

| Priority | Finding and evidence | Acceptance before the affected production operation |
| --- | --- | --- |
| P1 | **Rolling restart can proceed before object storage is healed.** `appliance-ctl/internal/install/recovery_policy.go` checks ready CNPG members, ready StatefulSet replicas and JetStream group convergence before and after each node policy restart. Distributed blob readiness in the product chart uses `/minio/health/cluster`. The earlier sequential failover exercise established that quorum readiness alone can precede reconstruction of object shards, and its physical tests explicitly waited for healing before another outage. | Extend the common provider convergence gate to verify full object-store healing and valid PostgreSQL replication and JetStream memberships before another planned member restart. Keep application readiness separate from durable redundancy. Qualify a write while a member is absent, a deliberately delayed heal, and rejection of a second restart until reconstruction is verified. Use the selected signed storage provider's authoritative health interface, with bounded failures and a resumable release operation. |
| P1 | **Interrupted quiesced backup relies on the bootstrap host.** `cmd/zonctl/ha_recovery.go` stores application replica counts in local `ha-backup.json`; ordinary backup completion resumes writers through a defer, and the next backup can recover the journal. An abrupt coordinator or bootstrap-node loss can leave every stopped workload at zero replicas, with automatic failover unable to restore its desired count. | Before scheduled unattended backups, make the writer-fence ownership and interrupted-operation state recoverable from a surviving management node as part of the existing backup and replacement workflows. Reconcile exact replica counts only when the writer-fence owner is proven inactive, expose the pending operation in health evidence and verify coordinator loss during export, sealing and resume. Measure the whole backup maintenance window at representative data volumes and enforce secure staging capacity and cleanup of abandoned protected plaintext. |
| P1 | **Geo snapshot lock is not a fence after connection loss.** `appliance-code/services/controlplane/internal/geodata/postgres.go` takes a transaction-scoped advisory lock on one connection and returns a release callback. The snapshot handlers independently call pooled database connections and the object store. A disposable PostgreSQL test killed the lock-owning backend, showed another replica can acquire the lock, and verified that a separate connection can still write. An interrupted handler can therefore overlap a newer snapshot operation, including mutation of the shared `current.json` pointer. | Bind database changes to the transaction/fence that authorizes them, and protect snapshot publication and deletion against stale ownership with a provider-supported conditional update or equivalent verified fencing. Add a targeted failover/interleaving test for export/delete/load, verifying the current pointer, immutable snapshot content, and live zone data. The local test reproduced the lock boundary failure; it did not demonstrate loss of production zone data. |
| P1 | **Dedicated distributed blob mount identity after reboot.** `internal/install/infrastructure_ha.go` validates the exact XFS mount during preparation. The product blob init container checks only filesystem type. If the intended volume is absent and the underlying filesystem is also XFS, that container check can accept the wrong backing storage. A subsequent remount could hide writes accepted on that filesystem. | Validate the selected volume's actual mount identity before its node becomes eligible to serve storage, including startup and recovery. Fail closed for a missing, late or wrong disk even when the parent filesystem is XFS. Exercise missing/restored disks, cross-node replacement and storage ownership checks through the same profile-driven lifecycle. |
| P2 | **JetStream recovery incident ownership can remain fenced.** The broker recovery job correctly rechecks group quorum, uses a resource-version claim and a pod UID eviction precondition. After an ambiguous eviction response, the incident is retained while the same stale pod remains; it can continue deferring without an automatic resolution. The corrected physical test run observed automatic catch-up and no recovery evictions. | Include a monitored incident age, safe reconciliation or explicit repair of an ambiguous claim, and a real deliberately stalled follower/eviction test with lost response in the permanent-replacement/day-2 qualification. Preserve the rule that an unresolved incident cannot authorize another unsafe eviction. |
| P2 | **Production architecture and load selection.** `configs/zonapps.lock.json` has AMD64 Bills and Water Can releases; the ARM64 list is empty and staging intentionally succeeds with no selected apps. Short HA leases, one-second fast-read response-header timeout and the Bills database-wide write lock have been exercised in light qualification traffic. | Confirm intended architecture and selected app inventory before building production. Publish and lock ARM64 Zonapps only if ARM64 is selected, then qualify the same provider/capability contract. Under the existing AWS capacity gate, measure survivor CPU, disk and network latency, clock health, database pool/lock contention, browser recovery and authenticated writes under representative load. Keep current profile defaults until measurements justify a change. |

These issues can be addressed within the existing provider, recovery and
inventory contracts. Preserve the current signed pins and qualified LAN
milestone. Do not treat an application placement or provider endpoint check as
proof of full data redundancy. Normal application development can continue;
the production gates above remain pending, and no further ingress latency
tuning is indicated by this review.

As part of the scheduled backup gate, use the signed capability contract when
validating a captured recovery set. `RuntimeState.Validate` requires baseline
keys and validates included optional secrets and volumes; the restore-only
`validatePortableCatalog` additionally requires enabled identity, auth,
channel and provider secrets and the registry volume. A missing enabled asset
can therefore yield an encrypted backup whose later restore fails closed.
Apply the same required-asset validation when producing the backup, test
omission of each enabled asset, and alert on an unusable recovery point.

Independent local verification evidence is stored in
`/Users/zoncaesar/.run/zon-ha-independent-review-20270101T013204Z`, including
the original stalled native recovery test stack, the corrected native test,
`geo-lock-loss-proof.json`, the PostgreSQL portable round trip, native SDK NATS
failover and shared OTP replay, and both Zonapp test logs.

### Recovery-backed release reinstall

The `--clean-reinstall-preserve-data` option now uses the same encrypted
portable recovery format as fresh inventory restore. The regular release
build collects the exact signed export on the devhost and the existing upgrade
path aligns the source to its release ID. A successful portable backup holds
the application writer fence for the cutover. The runner checks the independent
copy and key, validates actual signed restore inputs with the finalization dry
run, and verifies every enrolled member with the portable reset dry run before
any reset. A durable cutover journal retains the immutable restore inputs and
resumes reset or finalization without a new backup after storage retirement.
The same workflow covers all supported server inventories and preserves the
installed deployment policy when it is omitted from the install config. Local
qualification uses the installer tests and isolated release-runner fixtures;
physical clean reinstall on the EC2 and LAN appliances remains to be verified.

### Private AWS qualification implementation (2027-01-01)

The first private AWS infrastructure and signed-deployment implementation is
available in `appliance-release`. See the [operator procedure](../../infra/aws/README.md)
and the AWS devhost and install examples linked there. The release loop retains
its three role configurations. An explicit target mode selects the AWS path.
The build/publish phase collects a portable signed release separately. An
approved deployment consumes its release ID, exact export digest and trusted
public key, and uses a one-time change ID and conditional per-cluster S3 lease.

- The state, shared regional and per-cluster Terraform roots use reviewed plans,
  separate state scopes and state locks. The regional root creates the public
  HTTPS ALB, three public and private subnet pairs, restricted S3 gateway
  endpoint and private EC2 Instance Connect Endpoint. Each cluster has three
  stable private AMD64 members, independent target group and hostname rule,
  retained encrypted XFS volumes and a pinned on-demand runner template.
  Optional NAT egress is explicitly selected. ALB routing retains the hostname;
  it uses TLS to Traefik, an independent node readiness port and Cloudflare
  origin authentication at the public listener.
- Private qualification accepts a fresh install, compatible signed version
  upgrade, same-version application refresh and recovery-backed reinstall.
  It stages immutable S3 object versions, verifies their signed manifests,
  uses checked SSH host fingerprints, and runs the shared installer and
  installed checks. External Cloudflare/DNS/TLS verification is independent
  of the private runner. A failure retains the deployment lease and evidence.
- The AWS node startup and readiness gates check the actual EBS volume identities
  at the two configured mountpoints before K3s can start. Upgrade, refresh and
  recovery-backed reinstall require independently verified encrypted recovery
  sets off the runner, with the key retained separately. Reinstall additionally
  pauses at the existing writer fence before storage retirement until its exact
  cutover set and immutable journal are verified and saved. `zonctl
  verify-recovery-set` authenticates the portable archive and its receipt-pinned
  metadata; backup now checks the same required enabled assets as restore.

The initial implementation is explicitly restricted to `purpose: qualification`.
Before production acceptance, complete permanent-member replacement including
fencing of the retired member, recoverable cluster-wide backup writer-fence
ownership, periodic off-cluster backups and tested full restore, MinIO healing
gates, Geo snapshot lock-loss handling, and the remaining independent-review
findings above. Qualify the physical three-AZ topology, signed image refresh,
recovery-backed reinstall, network and AZ loss, independent authenticated
transactions, Cloudflare origin policy, backup and restore, customer-facing
latency and two-survivor capacity. Establish production alerting, RPO/RTO,
retention, key custody and incident procedures. No real AWS apply or private
cluster qualification is implied by the local implementation or mocked plans.

### Production safety implementation update (local qualification)

The production-safety fixes now cover the following release and installer
contracts. The AWS configuration remains qualification-only.

| Finding | Implementation and local evidence |
| --- | --- |
| Geo snapshot ownership | Persist a committed, nonexpiring database owner; bind zone transactions to the same owner and authorize every object-store mutation. Preserve ownership after an ambiguous store response. A disposable PostGIS test killed the owner connection, prevented the competing owner and rejected stale pointer publication, deletion and zone restore. Operator recovery requires external fencing and exact UUID reconciliation. |
| Provider redundancy | Require enrolled CNPG members, live synchronous replication and JetStream membership, plus a complete MinIO drive and deep shard audit before and after a deliberate K3s policy restart. Distributed storage template changes use OnDelete and an incomplete revision fails installed checks. |
| MinIO read-only audit | The original pinned 2025-05-24 server deleted the last metadata file of a synthetic dangling object even with dry-run and remove=false. The approved pinned-source patch preserves dangling data, reports bucket drive state, requires all drives during the traversal and includes persistent bucket metadata in the audit. All servers must advertise the reviewed patch ID before an audit starts. Both AMD64 and ARM64 OCI archives rebuilt byte-for-byte and were imported through the local OCI tooling with their pinned manifests intact. The shared builder is used for online packaging; offline packaging consumes the exact seeded files-API archive and validates its checksum and digest. A loopback HTTPS files-API fixture verified both architecture-specific seed/upload/download paths and rejected a corrupted archive. A disposable three-member test rejected missing shards with all drives healthy, preserved the last surviving metadata and verified the recovered data after sequential loss, write acknowledgement and healing of every member. The deep scan is bounded to 30 minutes; representative data volume and scan duration remain qualification measurements. |
| Retained storage | Bind startup to the exact host XFS mount UUID and verify the enrolled filesystem identity in the provider init check. Terraform requires Nitro NVMe storage and EC2 termination protection. Wrong, missing and duplicate storage identities fail local verification. |
| Lost backup coordinator | Persist cluster-wide writer-fence ownership and exact deployment UIDs/replica counts in etcd. Guard competing lifecycle operations, reconcile only after externally fencing the prior owner, and refuse implicit cutover recovery. Test coordinator loss and retry using surviving-member fixtures. Track protected staging directories by device/inode and clean abandoned plaintext on safe retry. |
| Scheduled recovery points | Provide a backup-only private runner path with the exact prior signed source publication, separate recovery keys, measured staging space, independently verified encrypted S3 versions, unique daily change ID and a monitoring command that fails for stale, missing or failed backups. Local regression fixtures check immutable object versions and missing or substituted keys. No external scheduler has been enabled. |
| Broker incident ownership | Keep an ambiguous eviction fenced until the original pod UID has retired and replication is safe. An incident older than ten minutes returns a failed recovery job for monitoring. Test both stale replication and healthy same-UID observations. Physical ambiguous-response qualification is pending. |
| AWS day-2 identity | Validate every enrolled Kubernetes node UID, actual private InternalIP, cluster ID, inventory fingerprint and installed control endpoint against the approved three-member infrastructure receipt before backup or deployment. Test actual installed receipt shape and reject replacement UIDs. |

An existing distributed installation running the unpatched MinIO provider
cannot pass the new audit or automatically roll a changed storage template.
A clean qualification install selects the patched signed foundation pack.
Retained production installations require a coordinated provider maintenance
or verified recovery-backed transition before another member can be restarted.

Before enabling production use, qualify the signed release end to end and
measure availability, capacity, backup window, actual IAM/Cloudflare controls,
and RPO/RTO on the private three-AZ environment. Permanent replacement of an
irretrievably lost embedded-etcd member (including the coordinator, enrolled
UID, storage inventory, receipt and provider membership transition) is still
a separate lifecycle implementation. The existing signed lifecycle and
Terraform plan checks reject implicit replacement. The qualification fault
suite must exercise that transition and the latest-release disaster restore.
The exact Linux ARM64 binary extracted from its pinned OCI archive also passed
the complete disposable three-member migration and sequential fault test.
The local AMD64 OCI manifest and archive were verified, but executing the
pinned Linux AMD64 binary in the workstation's ARM virtual machine was
blocked by its x86 emulator's Go runtime address-space failure. Physical
AMD64 provider and signed deployment qualification therefore remains required.
Cloud provisioning, signed release publication, and physical LAN or AWS
validation were not performed in this local safety-fix pass.

### Physical LAN qualification: filesystem identity correction

The first signed AMD64 candidate completed a fresh three-server installation
with the standard availability policy and passed its installed checks. The
patched MinIO binary reported the reviewed identity on a real Linux AMD64
server. A subsequent ordinary portable backup succeeded, was authenticated
off-appliance, and the new shared backup writer fence reached the released
phase with its exact deployment scale receipt. Five authenticated mini-app
scenarios remained unrun because dedicated test sessions were unavailable.

The first fresh HA-profile finalization then rejected two valid local XFS
volumes: the two machines had different filesystem UUIDs but the same Linux
statfs ID because both used `/dev/loop0`. Device-derived statfs IDs are scoped
to a machine and can also change on reboot, including with AWS NVMe storage.
The installer now enrolls the verified XFS UUID, records an installer-owned
read-only UUID marker on the actual retained filesystem, and publishes a
node-specific immutable identity map. The MinIO init container checks XFS
and that marker against the enrolled UUID. The exact-mount systemd UUID
guard remains the startup gate. A fresh signed stage retry also records the
identity on already-staged members. Old identity-map objects keep their
original names and cannot silently authorize the new check.

The LAN qualification used the existing separate artifact server and the
exact approved seeded AMD64 OCI archive. Coordinated retirement authenticated
a portable checkpoint and independently preflighted all three reset targets
using the signed candidate CLI. The 8 GiB test loop filesystems had less
than 8 GiB free after XFS overhead, so the operator grew each in place to
12 GiB with its original UUID. The install-time free-capacity guard remains
unchanged. The direct clustered discard shortcut continues to require
explicit coordinated retirement; the standard and HA configurations are
separate and the HA test selects clustered messaging and distributed blob
storage explicitly.

An unfinished fresh-stage retry normally requires the original signed release
ID. For an intentional same-version rebuild after a qualification defect,
the operator may set `install.resume_staged_release_id` to the exact reviewed
replacement ID from the collected build/publish receipt, with
`bundle_transport: devhost_scp`. The helper authorizes only that ID for a
server-ready or joined stage of the same product version. The signed installer
still validates the existing enrollment and K3s substrate, and preloads every
selected image in the rebuilt signed export. Installed-appliance upgrades,
portable cutovers and another-version replacements remain subject to their
existing lifecycle gates.

### Physical LAN qualification result (2027-01-01)

The final AMD64 signed candidate was
`local-0.1.26-ha-safety.20270101072507-20270101T084542Z`. Its four packs
(foundation, app-stack, provider-stack and geo-stack) were verified, published
and collected from the LAN build host. The three authorized LAN servers
were factory-reset following a verified portable checkpoint, independently
preflighted, and enrolled using the explicit HA configuration. The corrected
same-version candidate completed the unfinished fresh stages and cluster
finalization. Each server retained its original distinct XFS UUID.

Two further physical findings were corrected:

- Kubelet's shared fsGroup reconciliation changed the installer-owned UUID
  marker to mode 0664 with the expected shared group. The installer now
  validates the root-owned regular inode and exact UUID, then restores mode
  0444 when it sees this specific permission transition. The final signed
  retry restored the read-only marker on all three hosts.
- The generic replica placement verifier attempted Kubernetes rollout status
  on the OnDelete MinIO StatefulSet. The corrected check requires the
  observed generation, desired replica count, ready and updated members,
  matching nonempty revisions and distinct enrolled hosts. Tests reject
  pending revisions, stale generations, unready or co-located members.

All three embedded-etcd servers were Ready. CNPG, JetStream and distributed
MinIO each had three ready members on distinct enrolled hosts. Installed
health, smoke, DNS, cluster API and HTTPS checks passed. Client login, session,
operator and public product API checks passed. The release runner reported
a warning for five optional authenticated Bills and Water Can scenarios
because dedicated test sessions were unavailable.

The exact patched Linux AMD64 provider completed the read-only deep shard
audit against all three running LAN members, including after a successful
portable recovery backup. The new HA checkpoint
`recovery-20270101T085349Z-57c066afd3826a76` was copied off the appliance
and independently authenticated against the installed release identity,
cluster identity and receipt-pinned metadata. The cluster-wide writer fence
reported the released phase with ten deployment scale records. All three
storage and messaging members remained ready afterward.

All four repositories passed their mandatory verification targets during
the qualification. The state, regional and cluster Terraform modules
passed nine mocked plan tests. The LAN installation and actual AMD64
provider checks satisfy the physical installation gate for proceeding to
a separately authorized private AWS qualification cluster. Actual AWS
IAM/SSM access, ALB and Cloudflare routing, S3 endpoint delivery, on-demand
runner lifecycle, three-AZ failure behavior, capacity and disaster restore
remain qualification requirements before production promotion.
