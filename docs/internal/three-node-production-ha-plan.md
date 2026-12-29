# Three-node production deployment and PostgreSQL HA

Status: repository assessment and proposed implementation sequence. The existing
one-/three-server installer is implemented; this plan does not claim that
PostgreSQL or the full application is already highly available. It extends
[the embedded-etcd transition plan](../three-server-etcd-transition-plan.md)
and [the PostgreSQL deployment-profile plan](postgresql-deployment-profile-plan.md).

## 1. Intended deployment contract

Use the same signed, architecture-specific product release, application charts,
capability metadata and `zonctl` install lifecycle for one-node appliances,
three-node LAN installations, and three-AZ AWS installations. Select independent
infrastructure settings at installation time. Publishing a complete set of packs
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

## 2. Current code and operational gaps

Assessment of the local `appliance-release`, `appliance-ctl`, and `appliance-code`
checkouts, using the current tracked implementation as the source of truth.

| Area | Present implementation and required change |
| --- | --- |
| Topology | `appliance-ctl/internal/clustertopology/inventory.go` accepts exactly one or three named IPv4 servers; `internal/install/three_server.go` matches signed enrollments to inventory fingerprints. `cluster-finalize` waits for all planned servers and deploys the product once. Extend inventory with explicit failure-domain and private-address information. Preserve old inventory parsing and enrollment identity. |
| Release orchestration | `appliance-release/.agents/skills/release/scripts/common.sh` derives the inventory from `target_host.alias` and remote address discovery; `join-cluster-nodes-from-devhost.sh` stages peers and finalizes. Existing config supports EC2 SCP transport, public origins, direct TLS or Cloudflare, local OTP and Geo snapshot destinations. There is no unified runtime infrastructure provider selection. Retain these existing options. |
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

CloudNativePG 1.28 introduced the stable `spec.postgresql.synchronous.failoverQuorum`
API. Its release notes list Kubernetes 1.32–1.34 at introduction. The 1.30
release notes list 1.34–1.36. Neither covers the current signed K3s 1.30 pin as
an officially supported production pairing. Select a maintained compatible
K3s/CNPG/Barman/CSI/chart version set and prove it against the repository's K3s
configuration, bundled Traefik and image preload, supported Ubuntu versions,
and both `amd64` and `arm64`. Do not pin a new release until that matrix is
established. Treat this as an explicit release compatibility change, with a
fresh-install regression and a separate rolling substrate upgrade gate for
existing deployments. The current workload-upgrade flow cannot perform that
K3s upgrade.

References: [CNPG 1.28 release notes](https://cloudnative-pg.io/docs/1.28/release_notes/v1.28/),
[CNPG 1.30 release notes](https://cloudnative-pg.io/docs/1.30/release_notes/v1.30/),
[CNPG supported releases](https://cloudnative-pg.io/documentation/current/supported_releases/).

Stay on PostgreSQL major 16 for the first HA implementation and qualify the
required PostGIS and pgcrypto extension versions. The current upstream image
was selected for a Docker entrypoint/bootstrap contract. CNPG replaces the
entrypoint with its instance manager and requires compatible PostgreSQL tools
and image layout. Evaluate a CNPG-compatible PostGIS operand or a purpose-built
product derivative, both architectures, explicit major version, UID/GID,
locale, extension versions, probes and read-only root filesystem. Keep the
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
    profile: three-node-ha-v1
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
    profile: three-node-ha-v1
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
release declares selectable deployment profiles and their complete defaults and
required artifacts; `zonctl` resolves and validates the selected configuration
against them. Three-node HA derives three PostgreSQL instances, three broker
members and three-copy critical streams from the signed profile; operators
need not configure those correlated counts independently. A production
installation in either environment must use event OTP and the qualified
durability policy. LAN and AWS test installations may explicitly
select local OTP. The environment describes infrastructure choices; the
qualification evidence determines readiness for production.

Backwards compatibility and validation:

- Continue accepting current `target_host.alias` as the one-/three-server
  shorthand. Preserve its inventory numbering/fingerprint for existing receipts.
  Structured nodes are necessary for explicit failure domains and private IPs.
  Reject mixed forms, duplicate node names/addresses, two-node inventories,
  and three-node HA with missing or repeated failure domains. In AWS verify
  actual infrastructure labels against inventory and storage topology.
- Omitted deployment profile retains the existing local PostGIS selection for
  both one- and three-server inventories. Reject `three-node-ha-v1` on one
  server. Preserve existing installed values/schema for same-release reruns;
  reject backend/topology/storage changes during ordinary refresh/upgrade until
  a migration workflow has passed its acceptance tests.
- Persist selected/resolved deployment profile, non-secret values and
  fingerprint, storage class and provider identity in versioned installed
  state and staged enrollment/recovery evidence. Do not expose credentials.
- Maintain profile capabilities and package selection independently. Target
  addresses, domains, zones, buckets, credentials and cloud infrastructure
  identifiers remain outside portable signed bundle contents.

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

The target CNPG CR shape includes the following durability fields (verify the
selected CRD/API at version freeze):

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

Spread replicas using hard anti-affinity across hostnames and require distinct
zone labels in the three-node profile. Use independent PVCs with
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

- **K3s and ingress:** retain the staged one-/three-server workflow. Add stable
  optional API DNS/L4 front end and TLS SAN while preserving direct-address
  checks. Replicate Traefik and configure independently healthy node targets;
  LAN can use an operator-provided front end or qualified LAN VIP, AWS a
  provisioned multi-AZ load balancer. Preserve product/audience hostnames and
  certificate behavior. Keep peer/API access on private authorized networks.
- **NATS:** configure cluster route discovery/headless Service, peer ports and
  policies, three persistent members across failure domains, and readiness
  that verifies membership and JetStream health. Extend the messaging SDK
  stream contract so all critical producers/consumers reconcile desired RF=3
  and detect existing RF=1 streams. Prove migration without deleting messages.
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
  works. Provision VPC, three private subnets/AZs, three ARM64 Ubuntu servers,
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
| 0. Compatibility | `appliance-release` pins and `appliance-code`/`appliance-ctl` compatibility inputs; inventory actual K3s, Traefik, CNPG, PostGIS, Barman and CSI version candidates and image architecture coverage. | Signed-version compatibility matrix; single-/three-server substrate smoke tests on the candidate; defined fresh and upgrade scope. |
| 1. Deployment contract | Product-owned signed profile/schema/defaults (`appliance-code`); typed selection, inventory, receipt, validation and lifecycle (`appliance-ctl`); existing config parsing, example and orchestration wiring (`appliance-release`). | Existing config and receipt compatibility; valid one-/three-node fixtures; fail-closed invalid mode, missing pack, conflicting inventory and provider inputs before host mutation. |
| 2. Database provider and bundle | Canonical chart/role/extension/DSN integration in `appliance-code`; shared packaging and `deps/` seeds in `appliance-release`; verified selection/preload, CRD/operator installation, readiness and credential replication in `appliance-ctl`. Retain singleton path and add external-provider validation. | Helm render/schema/policy test, architecture checks, both online and seeded offline exports with matched platform digests, install in a disposable LAN cluster with public egress denied. Optional one-instance CNPG test harness before three-instance qualification. |
| 3. PostgreSQL availability and recovery | CNPG cluster config, backup plugin, provider-aware recovery, migration and diagnostics across product and ctl; runner health and fault evidence. | Three distinct healthy instances, synchronous WAL policy, acknowledged transaction survival, blocked unsafe writes/promotion, stable endpoint reconnect, verified backup/PITR and restore. |
| 4. Production application | Messaging, external blob and ingress, service concurrency and storage audits; preserve single-node settings. | NATS quorum/redelivery, application functional checks through one stable endpoint after any node fails, application data and authorization intact. |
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
| LAN three-node | Cold install, interrupted stage/finalize and rerun, one live schedulable server per inventory slot, etcd voting membership, direct API endpoints, no public upstream access. |
| PostgreSQL | Three PVCs on three nodes/zones, exactly one primary, healthy streaming standbys, sync quorum, correct roles/extensions and TLS; fail primary pod, power off each node in turn, isolate primary, disable second standby; prove acknowledged data survives and unsafe operations stop. |
| Recovery | Base backup and WAL continuity, PITR before/after a sentinel transaction, restore all logical databases and app credentials into a clean cluster, object and etcd state recovery; record RPO/RTO. |
| External database | Complete installation with compatible external DB resources, no embedded DB/operator workload, valid credentials and TLS, correct role isolation and app traffic. |
| NATS | Three peers, critical RF=3 streams, publish and consume through one-node loss, redelivery and deduplication checks, recovery of stream replicas. |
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
and qualify the three-node installation separately.
