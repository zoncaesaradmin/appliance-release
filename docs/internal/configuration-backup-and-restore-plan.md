# Configuration Backup, Restore, and Recovery Plan

## Status and decision

**Status: implemented baseline. Portable configuration capture, encrypted
file export/import, clean-target validation, PostgreSQL-backed revisions, and
verified PostgreSQL recovery sets are implemented.**

The appliance must treat configuration replay and disaster recovery as two
different operations:

- PostgreSQL is the authoritative live store for control-plane desired state.
- A portable, encrypted, authenticated configuration archive is the unit for
  moving desired configuration to a fresh appliance or another cluster.
- A recovery set is a broader, explicitly selected disaster-recovery artifact;
  it can include a consistent PostgreSQL backup and selected dependent data.

The default installation behavior remains a clean, signed-release bootstrap.
An installer must never discover and import an arbitrary backup automatically.
Restoring saved configuration is an explicit operator choice.

This plan extends the PostgreSQL/deployment-profile plan. Its M5 recovery work
is incomplete until this document's contracts and gates are met.

## Modular backup and restore design

Support three operator restore scopes: **Configuration only**, **Geo zones
only**, and **Full recovery**. The default backup captures every applicable
component in the selected deployment or explicitly configured group of
deployments. From that checkpoint, the operator can later choose the restore
scope and destination. A recovery request selects an existing backup and can
run independently of the original backup job or release run. The choices
below are implementation targets.

### What the operator can recover

| Case | Capture and restore scope | Current implementation and remaining work |
| --- | --- | --- |
| **Configuration only** | Restore portable platform desired state from a standalone backup or the configuration component of a full backup. Bootstrap a fresh appliance or explicitly replace the supported settings on an installed appliance. Preserve its target identity, credentials, application records, and Geo data. | The CLI and console already support portable configuration archives. `zonctl` has an install-time `restore-config` mode. Wiring it through the release installer, defining complete API-managed configuration coverage, and qualifying target portability remain implementation work. |
| **Geo zones only** | Restore an operator account's owned zones by stable ID from a standalone Geo backup or the same checkpoint as a full backup. Preserve membership, provider, and offering records. Preview affected zones and check references before replacement. | The Geo workspace already creates, lists, and loads account-scoped GeoJSON snapshots. Keep its domain format and transactional load. Move its operator workflow onto the common backup API with a reference-aware preview. |
| **Full recovery** | Restore the applicable components for the selected deployment or group using compatible signed releases, including database-backed settings where applicable. Restore dependent databases and blobs together. A full backup also includes portable configuration for participating services that own it and portable Geo snapshots for each in-scope operator account where Geo data is hosted. | The recovery-backed clean reinstall already uses PostgreSQL and blob artifacts. Qualify the complete checkpoint and independent full restore across the supported deployment layouts. Refuse to publish a full backup if an expected component is missing. |

Application data is restored through **Full recovery**. Keep separate dumps for
`controlplane`, `geodata`, `provider`, and `offering` as applicable, plus the
declared blob data. They are separately verified and reported but restored as a
group. Defer data-only restore that preserves the destination's settings. A raw
`controlplane` dump includes both settings and application data. The current
`--recovery-data-only` flag is a legacy capture option for database and blob
artifacts, rather than an operator restore scope.

### Deployment inventory and backup boundaries

Resolve the expected components from the selected deployments' declared
capabilities, service roles, data ownership, and configured backup participants.
Keep logical component IDs and their owning deployment in the manifest, with
source IDs for provenance and explicit destination mappings at restore. An
appliance's ability to fetch Geo data establishes a service dependency. Backup
and restore of that data require a separately authorized participant at the
deployment that owns it.

| Deployment layout | What Full backs up | Restore behavior |
| --- | --- | --- |
| Platform and Geo together | Platform configuration and data, the Geo store and portable Geo snapshots, and applicable blob components. | Recover the whole deployment, or select its configuration or Geo snapshots. |
| Geo-only deployment | The Geo store and portable snapshots for its in-scope accounts, plus any other components the Geo deployment owns. The manifest marks platform application databases and any other absent roles as inapplicable. | Restore the Geo deployment independently. **Geo zones only** applies the selected account snapshot. **Full recovery** can recover the Geo store and the other declared components of that deployment without provisioning platform services. |
| Platform without a Geo role or dependency | The platform's applicable components. Geo is inapplicable. | Recover the platform without requiring a Geo artifact or service. |
| Platform consuming Geo hosted separately | A backup of the platform alone captures its owned components and records the external Geo dependency. A full backup of an explicitly configured group includes the platform and the authorized Geo host's artifacts under the same checkpoint. The Geo host can also take its own full backup independently. | Show which deployment owns each artifact, map it to a compatible destination, and validate any retained Geo endpoint before resuming dependent services. A platform-only restore preserves the external Geo deployment. A grouped restore brings up the restored Geo service before platform consumers resume. |

Distinguish **inapplicable** (role absent), **captured** (verified artifact,
including a valid empty snapshot or database), **external dependency** (owned
outside the selected backup group), and **failed** (expected capture missing,
inaccessible, or unverified). Determine which components are expected before
capture. A failed participant cannot be reclassified as absent or external.
A deployment with no applicable data can report an inspected empty inventory.
Full backup must never imply that data owned outside its selected boundary was
captured. For a coordinated group, hold a consistent capture window across
the relevant writers and verify each participant's artifacts before publishing
the checkpoint as complete. A remote service read alone cannot establish that
the service's database or portable snapshots were captured in that checkpoint.

### Portable, API-managed configuration

Configuration-only backup and restore is a first-class workflow. Export the
declarative platform settings managed through supported configuration APIs as
a versioned desired-state document. API mutations that manage application
records or trigger operations remain in their own domains. Inventory each
configuration resource by owning API, export coverage, validation and apply
order, and any dependencies. The current archive covers custom profiles and
activation, desired DNS records, and signed metadata identity. Review remaining
API-managed settings explicitly so the preview can show the actual coverage.

Use the same domain validation and reconciliation as ordinary API changes.
The portable configuration component can be extracted and applied on its own
with the operator-held archive key. Its compatibility is based on configuration
schema, supported capabilities, and signed dependencies. It has no source-node
binding or dependency on the source appliance's database, Geo snapshots, or
backup service. Validate portable references on the destination. Obtain values
that describe the destination, such as node addresses, local storage paths,
credentials, and TLS identity, from its deployment inputs. Show any required
bindings or incompatible settings in preflight. Qualify this behavior even
when the source appliance is unavailable.

### How a checkpoint is stored and inspected

- The top-level manifest records the checkpoint ID, capture window, selected
  deployment or group, capabilities, compatibility, and storage target. It
  lists each expected component, its owning deployment, capture disposition,
  format/schema version, size, checksum, and dependency links. For captured
  components, retain an immutable locator reachable for authorized recovery
  independently of the source workload. Publish the authenticated manifest
  after all required artifacts verify. Keep incomplete attempts visible in
  job history with the exact failed component and stage.
- Capture the portable configuration and Geo artifacts in the same coordinated
  write pause as the database and blob components. Record the Geo account
  inventory and retain the snapshots with the checkpoint. The Geo database
  dump supplies **Full recovery**, and the portable Geo snapshots supply
  **Geo zones only**. Full restore applies the Geo database dump once, on its
  mapped destination. A full backup that includes a Geo host fails if the
  required portable snapshots are missing.
- Use the backend configured at deployment for backup creation, listing, and
  restore lookup. Select protected disk storage when S3 is disabled. When S3
  is enabled, report missing data or backend failure and leave the operation
  failed. Use the same recovery format on both targets. Resolve requested
  paths under the configured root or S3 prefix, and keep an off-node copy of
  local backups if they must survive node loss.
- Completion is tracked per component through capture, verification, storage,
  and restore. Report missing prerequisites, incompatibility, or interruption
  by component. A restore is offered only when all artifacts required by the
  selected scope are present and verified. A required component failure blocks
  publication of the requested recovery set as complete.

### Common backup API

Extend the existing `/api/v1/system-backups` model to create, list, and inspect
backups, preview and start a restore, and report operation and component status
for full and configuration recovery. Console Backup & Restore and the CLI
use the same inventory and operation semantics. Geo-only publication and apply use the canonical Geo snapshot domain API; full checkpoints may reference the same immutable snapshot artifacts without introducing parallel publication endpoints. Store job state outside the
databases being restored. Keep `zonctl` usable for local and install-time
recovery when the API is unavailable.

Reuse the existing configuration archive and Geo snapshot serializers and
restore handlers behind this model. Geo requests keep `geo.read` and `geo.write`
and the signed-in operator's account scope. The inventory presents only the
Geo artifacts a Geo caller can access, even when the artifacts belong to a
full checkpoint. Configuration and full recovery retain their appliance
permissions. Shared lifecycle code dispatches to versioned, component-owned
capture, verify, and restore behavior with explicit dependencies. Adding a
future component requires defining its scope and dependencies before it can be
offered for restore.

Geo publication and application use the canonical `/api/v1/geo/snapshots` collection and `/api/v1/geo/snapshots/apply` action. The Operator workspace uses the existing operator session and the common verified snapshot serializer. Full recovery captures Geo as a component and keeps configuration and full-appliance permissions separately enforced. The publication history is an operator-managed durable source, and a consuming appliance captures its local geodata and applied publication receipt. Restoring a consumer requires its recorded source and supplied source credentials. Capturing external authoring history within a full recovery archive still requires its verified external recovery adapter.

No Geo-only profile is introduced in this change. The existing profile selects GeoData and the deployment config selects local authoring or an explicitly published source. Retain modular service boundaries for future profile composition.

### Operator controls and recovery gates

1. **Back up.** Default to all applicable components in the selected deployment
   or configured group. Display the expected inventory, external dependencies,
   and authorized Geo scopes before capture. Keep standalone configuration and
   Geo capture available through the same API.
2. **Inspect and restore.** Select a backup ID or a path within the configured
   backend. List the available restore scopes, exact components selected,
   dependencies, compatibility, and what will be replaced. Let the operator
   select an offered scope and map it to the destination deployment. Apply
   component authorization and bind explicit confirmation to the verified
   artifacts, destinations, and scope. A restore that affects another
   deployment requires separate authorization for that destination.
3. **Apply the selected scope.** Configuration-only restore uses the existing
   desired-state revision and reconciliation path. Geo-only restore checks zone
   references and uses the Geo transaction. Check applicable retained
   dependencies, including remote applications declared as Geo consumers.
   Block a zone removal that would leave a reference unresolved or whose
   required reference check cannot be completed.
4. **Run full recovery.** Verify every required component and the target's
   signed release before changing state. Prepare infrastructure with writers
   stopped. Restore the complete database group and matching blob data while
   services remain unavailable. Reapply target database access rules and
   validate ownership and database-to-blob references. Validate remote
   dependencies and start and reconcile restored services in dependency order.
   The portable configuration and Geo components remain available for their
   selective restores. Record results per component and keep affected services
   out of service until a retry or rollback completes.

### Implementation order and qualification

1. Inventory API-managed configuration and qualify portable export and replay
   first. On disposable signed single-node appliances, restore to a different
   target with the source unavailable and explicitly replace settings on an
   installed target. Compare application data and Geo state before and after.
2. Add the shared inventory, operation status, storage selection, and scope
   checks. Migrate the Geo workspace and exercise existing snapshot IDs.
   Prove snapshot restore with stable IDs, a referenced zone that would be
   removed, and a second operator account whose data remains intact.
3. Qualify full backup and independent full recovery from a retained set with
   the source unavailable. Use that same ID to prove configuration-only and
   Geo-only restore. Verify member and provider sign-ins, existing onboarding
   state, blob references, and service-role isolation. The local PostGIS round
   trip preserved identities and access but showed that restore reopened
   `CONNECT` on the platform database for the Geo role. Keep the role access
   check as a release gate.
4. Exercise disk and S3 with corrupt and incomplete artifacts, access
   failures, and interrupted capture or restore. Verify that status identifies
   the failed component and partially restored state stays out of service.
5. Qualify the same API and manifest on Geo-only, co-located platform and Geo,
   platform without Geo, and split platform/Geo deployments. Prove a full
   Geo-only backup and independent restore, an empty Geo snapshot, and a
   grouped checkpoint that can restore Geo alone. Verify that an unreachable
   or unauthorized required participant fails capture, that platform-only
   recovery leaves external Geo in place, and that grouped restore validates
   the Geo dependency before platform traffic resumes.

## Review baseline (2026-10-21)

The following records the starting point of the original execution plan. The
modular design review above describes the later implementation findings and
proposed operator controls.

| Area | What exists now | What it does **not** provide yet |
| --- | --- | --- |
| Local database runtime | One PostgreSQL primary is deployed as `platform-postgres` in `ace-infra`, with its own appliance-owned durable directory. The control-plane connects using a DSN, so the connection endpoint can be local or managed/cloud PostgreSQL. | HA and provider-specific managed-PostgreSQL lifecycle. |
| Control-plane persistence | Production uses the generic `sqlstore` PostgreSQL provider, with advisory migration locking; local SQLite is retained only for local/test use. | PostgreSQL-native migration definitions (rather than the compatibility SQL translation) and recovery-set database hooks. |
| Desired-configuration foundation | Immutable configuration revisions, canonical payload digesting, metadata-identity validation, clean-target import, an authenticated same-appliance archive, and control-plane revision/archive APIs are implemented in `appliance-code`. | Import preview/reconcile status and installer bootstrap integration. A revision archive is still not a full appliance backup. |
| Operator archive commands | `zonctl configuration-export` and `configuration-import` provide a portable AES-256-GCM archive, protected by an operator-supplied 32-byte key file, over the same HTTPS configuration API for local or cloud PostgreSQL targets. `zonctl backup --recovery-set` produces a verified recovery set. | Archive listing and retention policy automation. |
| Current command safety | PostgreSQL recovery sets include a verified logical database dump and encrypted configuration archive. `factory-reset` accepts a verified recovery set, and install accepts `restore-recovery-set` with explicit confirmation and key material. | `adopt` and configuration-only bootstrap are intentionally not implemented. |
| Blob storage | Blob storage is a distinct local storage domain. | Proof that it is off-appliance or covered by a backup. It must not be assumed durable merely because it uses an object-storage API. |

The first implementation rule is therefore: **do not remove the current
fail-closed guards until their replacement passes the associated exit gate.**

## Historical findings at the original review baseline

| Finding | Current behavior | Required correction |
| --- | --- | --- |
| `zonctl backup` scope | Copies K3s data and staged metadata bundles. | Do not report success for a PostgreSQL-backed appliance until PostgreSQL is captured by a PostgreSQL-aware mechanism. |
| PostgreSQL data | Local PostgreSQL uses `/data/zon/controlplane-database`, outside the K3s data directory copied by the current backup. | Capture a consistent logical PostgreSQL backup; never copy its live data directory as the database backup protocol. |
| Blob data | Local blob storage uses a separate host path and is not captured by the current backup. | Include selected blob objects only when the chosen backup class requires them, with a manifest proving the selected scope. |
| Configuration model | Configuration is spread over PostgreSQL tables, signed metadata files, Helm values, Kubernetes Secrets, and host identity. | Define one versioned desired-configuration export model and explicit inclusion/exclusion rules. |
| PostgreSQL implementation | Production wiring now uses `storage/sqlstore`, including advisory migration locking; the old unselected PostgreSQL stub has been removed. | Replace compatibility migration translation with PostgreSQL-native migration definitions before a recovery-set feature is supported. |
| Existing database on install | Installation has no explicit, user-visible fresh/adopt/config-restore/recovery-restore choice for a non-empty database. | Add fail-closed bootstrap modes and record the selected source in installed-state/evidence. |

Until the first correction lands, `zonctl backup` must either reject the
PostgreSQL deployment profile or mark it unsupported and exit non-zero. It
must not create a successful-looking backup that omits the control-plane
database.

## Current persistence inventory

### PostgreSQL-backed control-plane state

The control plane persists more than a simple settings document: users and
roles, password/token/session material, throttling, audit history, operations,
registry grants, DNS records, licensing, custom profiles and activation,
metadata-bundle references, builder catalog, application definitions and
instances, builds, workspaces, jobs, focus content, WebUI grants, and
idempotency/maintenance data.

The configuration archive must **not** blindly copy all of this state.

### Outside PostgreSQL

The following are separate ownership domains and must not be confused with
application configuration:

- signed release defaults, profile definitions, charts, and immutable images;
- control-plane process configuration rendered from Helm values/ConfigMaps;
- Kubernetes Secrets, including the database DSN and generated credentials;
- appliance/node identity, network names and addresses, TLS material, and K3s
  credentials;
- signed metadata bundle files, for which the database currently records only
  active/previous references;
- user file/video/blob content, local model caches, workspaces, and runtime
  workload state.

The existing S3-compatible blob service is appropriate for objects, but its
local appliance instance shares the appliance failure domain. It is not an
off-appliance backup merely because it is object storage.

## Configuration archive boundaries

The portable archive follows the configuration scope in the modular design
review. Password hashes, API/session/reset tokens, audit history, operations,
K3s credentials, database DSNs, target identity, and application/blob content
are outside that archive. Review proposed additions such as builder catalogs
and application definitions against the configuration schema and migration
contract before exposing them as restorable configuration.

Licensing and custom identity policy need an explicit product decision before
implementation. The default configuration archive should carry a license
*reference/status* only, not silently transfer an entitlement or its private
material to another appliance.

## Target architecture

```text
                 PostgreSQL (authoritative live desired state)
                                    |
                  transactionally create configuration revision
                                    |
                         canonical configuration export
                                    |
              encrypted + authenticated archive and manifest
                       /                              \
       local, operator-exported file          configured backup target
       (air-gapped transfer)                  (external S3-compatible store)
                       \                              /
                         explicit zonctl bootstrap mode
                                    |
                     fresh target validates then imports
                                    |
                 reconciler applies and records result
```

The archive must be portable without public internet access. A cloud profile
may use managed PostgreSQL and cloud object storage, but it uses exactly the
same control-plane configuration APIs, archive schema, validation rules, and
restore state machine. Only the configured DSN and `BackupTarget` adapter
differ.

## Required contracts

### Configuration repository and revisions

`appliance-code` will add a backend-neutral configuration domain contract:

- `ConfigurationRepository` reads/writes the supported desired-configuration
  aggregate, not raw tables;
- every accepted update creates an immutable `ConfigurationRevision` with
  schema version, creator, timestamp, canonical payload digest, validation
  result, and apply/reconciliation status;
- export reads one validated revision under a consistent transaction/snapshot;
- import validates the entire archive before changing the destination and
  records an auditable import/reconciliation result;
- the PostgreSQL provider is the production implementation; interfaces are
  independent of appliance-local versus managed-cloud PostgreSQL.

The generic `storage.DB.Backup(destPath)` contract is not sufficient for this
work. Replace or narrow it so that a database provider is never asked to
pretend that a local file copy is a complete recovery protocol. PostgreSQL
logical backup belongs to a coordinated recovery-set service.

### Archive format

Use a versioned archive with a small, inspectable manifest and encrypted
payloads. The manifest contains no secret values.

Required manifest fields:

- archive format and semantic schema version;
- archive ID, creation time, and producer version;
- supported configuration schemas, capabilities, and signed dependencies for
  portable configuration, plus release, profile, and PostgreSQL compatibility
  for full recovery;
- configuration revision ID and canonical payload digest;
- metadata bundle version/digest/signature requirements;
- declared component inventory, per-object checksums, encryption/authentication
  algorithm and key reference, and restore class;
- source identity as evidence only, with target-identity handling policy;
- required operator confirmations and incompatibility reasons.

The archive format must support a local file path for air-gapped transfer.
An optional `BackupTarget` can store the exact same bytes remotely. Do not
make a network URI mandatory at installation time.

### Backup target interface

Define one target interface with operations to write, enumerate, verify, and
read immutable archive objects. The initial adapters are protected local disk
and S3-compatible object storage. Select one target at deployment. Additional
providers can implement the same interface.

Every target must use a dedicated backup prefix/bucket and credentials distinct
from ordinary file/video content. The local appliance blob target alone must
be labelled "same-appliance" and cannot satisfy an off-appliance recovery
policy.

### PostgreSQL recovery

Use `zonctl` as the recovery-set coordinator. For local PostgreSQL it uses
pinned `pg_dump` tooling, verifies logical dumps in an isolated disposable
PostgreSQL target, and records the outcome before declaring success. The
full recovery manifest identifies each expected database and the coupled
components. PostgreSQL recovery uses those verified logical dumps.

Cloud-managed PostgreSQL needs a provider adapter that can either create a
portable logical export with the same compatibility contract or identify a
provider-native snapshot in the manifest. A cloud-only snapshot alone is not
portable configuration transfer.

Point-in-time recovery/WAL archiving and PostgreSQL HA are later availability
work, not prerequisites for the first portable configuration archive.

## Install and restore state machine

The installer must expose one explicit bootstrap source. Names below are
contract names; final CLI spelling follows the public CLI review.

| Bootstrap mode | Preconditions | Result |
| --- | --- | --- |
| `fresh` (default) | Destination database/storage is empty or explicitly reset. | Apply signed defaults, create target-local identity and secrets, initialize an empty configuration revision. |
| `restore-config` | Fresh destination; supplied configuration archive verifies and is compatible. | Initialize platform, import desired configuration, reconcile it, and retain target-local identity/secrets. |
| `restore-recovery-set` | Clean target, explicit restore confirmation, compatible signed release, and a verified recovery set. | Restore the declared database and blob group, verify the target access policy and references, then start and reconcile the appliance. |
| `adopt` | Existing PostgreSQL state proves appliance ownership and compatibility. | Retain existing state after validation; no archive is implicitly imported. |

If the database or its local storage is non-empty, installation stops before
mutation unless a supported adoption or explicit reset/recovery path applies.
Configuration bootstrap requires a clean target. The running-appliance
configuration API handles explicit replacement of supported settings.

An interrupted import remains recoverable: the destination stays in a
recorded restoring state, the control plane does not serve partially applied
configuration, and rerun either resumes safely or rolls back to the
pre-import clean state. No import can merge unknown pre-existing state.

## Original implementation roadmap

### Implementation snapshot and remaining execution order

The checklist records the original PostgreSQL and recovery work. The modular
design above defines the current implementation order and restore scopes.

1. **Preserve the archive contract (implemented; verify on every change).**
   Keep the versioned manifest/payload digest contract shared by
   `appliance-code` and `appliance-ctl`; control-plane-local archives use the
   target-local archive key, while portable `zonctl` archives use an
   operator-supplied key. Verify ciphertext before any target mutation.
2. **Complete installation-time configuration restore (implemented; pending
   release qualification).** The explicit
   `--bootstrap-mode restore-config` input set to `zonctl install`: archive
   path, protected key file, and `--confirm restore-config` are now required.
   `zonctl` authenticates/decrypts the archive before host mutation, creates a
   temporary namespace-local payload Secret, and the control plane imports it
   before its listeners open. The Secret is removed after readiness. `fresh`
   remains the default and no mode may overwrite non-empty database storage.
   The next required work is an end-to-end signed-bundle qualification.
3. **Add reconciliation and import observability (partially implemented).**
   Startup now transitions the latest revision through `applying` to `applied`
   only after canonical payload and staged-metadata validation; it records
   `failed` and prevents readiness on validation failure. Remaining work is
   downstream controller reconciliation and installer evidence exposing the
   final revision/status rather than merely reporting pod readiness.
4. **Introduce target storage as an optional delivery concern.** Promote the
   existing file and S3-compatible archive target adapters to an operator
   interface for retention/list/read/verify. Appliance blob storage may be a
   convenience target but must be labelled same-appliance; an external S3
   target is the resilient option. Cloud object storage is another adapter,
   not a different archive/API model.
5. **Build the recovery-set feature.** The pinned database export, isolated
   restore verification, and blob capture exist today. The modular design
   adds an authenticated component inventory and portable configuration and
   Geo artifacts to the full checkpoint. Keep verification gates for legacy
   recovery sets.
6. **Finish PostgreSQL-native schema lifecycle and qualify.** Move remaining
   translated migration definitions to PostgreSQL-native form, retain advisory
   locking and schema-version refusal, then run the full cross-repository
   scenario matrix from signed bundle through fresh-target restore with no
   public egress.

### Corrections discovered during implementation

- The archive encryption key is control-plane-local. It must be generated in
  the `ace-control` source Secret but **must not** be replicated to `ace-apps`,
  where no workload uses it. Replicate only shared session/signing/pepper
  material; this avoids needless secret distribution.
- A portable archive cannot reuse the target-local archive key: another
  appliance cannot decrypt it. The cross-appliance CLI therefore uses a
  distinct, operator-controlled key and the canonical revision API. This is
  the same interface for an on-premise or cloud PostgreSQL endpoint.
- Local blob storage is not an off-appliance backup. Any UI or documentation
  that calls it a backup target must show its failure-domain limitation.
- Existing `backup`/`restore` success semantics remain invalid for PostgreSQL
  until the recovery set exists. Their current rejection is intentional
  protection, not a missing compatibility path.

### P0 — Correct the current safety claim

- In `appliance-ctl`, detect the PostgreSQL deployment profile in `backup`,
  `restore`, upgrade rollback, and factory-reset backup validation.
- Make current file-copy backup unsupported for that profile until the new
  coordinator exists; update operator messages, docs, tests, and evidence.
- Audit every current caller that assumes a K3s directory snapshot is a full
  appliance backup.

**Exit gate:** no command can report a restorable PostgreSQL appliance backup
while omitting the control-plane database.

### P1 — Freeze semantics and native PostgreSQL foundation

- Publish the inclusion matrix above as product/API contract and settle the
  licensing/identity policy.
- Complete the native PostgreSQL repository set and current schema; remove
  production dependence on the SQLite-named compatibility adapter.
- Add clean-schema initialization, bounded query timeouts, and PostgreSQL
  integration tests.

**Exit gate:** every current repository contract passes against native
PostgreSQL and no production PostgreSQL code path uses SQLite migrations or
the unimplemented PostgreSQL backup method.

### P2 — Configuration revisions and canonical export/import

- Implement the configuration aggregate, revision tables, repository,
  validation, audit events, export, import preview, and apply status.
- Implement deterministic canonical serialization and archive manifests.
- Add encryption/authentication with target-independent key references; never
  place secret values in CLI arguments, logs, manifests, or support bundles.
- Add the reconciler that materializes configuration safely into downstream
  systems and records observed success/failure.

**Exit gate:** a configuration revision survives process/database restart and
can be exported, verified, imported into a clean PostgreSQL target, and
reconciled without raw-table copying.

### P3 — Archive storage and operator operations

- Implement local file export/import first for the air-gapped path.
- Implement the `BackupTarget` interface and initial S3-compatible adapters;
  isolate backup credentials and prefixes from user blob data.
- Add archive listing, verification, retention metadata, evidence, and
  explicit operator confirmation for import/restore.

**Exit gate:** a disconnected archive can be copied by the operator and
validated before target mutation; external object storage is optional, never
an install-time internet dependency.

### P4 — Coordinated recovery set

- Add PostgreSQL logical dump/restore tooling as a signed, pinned product
  capability and validate restore in an isolated target.
- Capture portable configuration, portable Geo snapshots for Geo-enabled
  profiles, separate database dumps, and declared blob objects in the full
  checkpoint. Record signed and target-local prerequisites separately.
- Implement the full restore sequence and component-level compatibility,
  verification, and failure reporting.

**Exit gate:** clean-node recovery is demonstrated without copying a live
database directory or assuming all storage is on the control-plane node.

### P5 — Installer bootstrap modes

- Add `fresh`, `restore-config`, `restore-recovery-set`, and `adopt` as
  explicit install choices with mutually exclusive inputs.
- Stage and verify a supplied archive before Helm/control-plane mutation.
- Record bootstrap source, archive/recovery-set ID, compatibility outcome, and
  resolved deployment-profile digest in installed state/evidence.

**Exit gate:** all four modes fail closed on ambiguity, corruption, incompatible
release/schema, missing metadata, or non-empty unselected destination data.

### P6 — Qualification and documentation

- Add API, database, chart, installer, packaging, upgrade/rollback, and
  cross-repository end-to-end tests.
- Document the operator distinction between configuration export, backup
  target, recovery set, factory reset, and restore.
- Measure backup/restore duration, archive size, database/WAL growth, and
  resource impact for the supported single-node profile.

**Exit gate:** each edited repository passes `make verify`; a full signed
bundle → install → export → factory reset/new target → restore → verification
run succeeds with public egress denied.

## Repository responsibilities

| Repository | Responsibilities |
| --- | --- |
| `appliance-code` | Native PostgreSQL storage and migrations, configuration aggregate and revisions, common backup API with scope authorization, Geo and console clients, archive validation and reconciliation, recovery hooks, and chart support for backup tooling. |
| `appliance-ctl` | Fail-closed current backup behavior; archive/recovery orchestration; bootstrap modes; staging; evidence; target and ownership checks; factory-reset/upgrade integration. |
| `appliance-release` | Signed artifacts required by recovery tooling; release-input/bundle validation; offline dependency seed/remap; cross-repository contract and air-gap tests. |

## Current recovery-set format and transition

A recovery set is deliberately not a synonym for a Kubernetes or host-path
snapshot. The installed format has these components:

- PostgreSQL custom-format logical dumps, bundled into one database artifact,
  produced inside the database pod and accepted only after a disposable,
  pinned-image PostgreSQL instance has restored them successfully;
- an authenticated/encrypted desired-configuration archive when the requested
  backup includes it;
- the local blob-storage archive;
- the local installed-state receipt and a scope declaration, both checksummed.

Read legacy recovery sets according to their declared inventory. A legacy set
can supply a configuration-only restore if it contains a portable configuration
archive. Geo-only restore requires a portable Geo snapshot. New full backups
carry the portable components applicable to their participating deployments.
Never synthesize a missing selective-restore component from a legacy database
dump during restore.

The portable configuration archive key is operator-held and must be preserved
through an independent protected mechanism. It is kept separately from the
ciphertext, manifest, and command line. Recovery-set creation
requires an empty operator-selected destination; the appliance state directory
is not an acceptable sole recovery location because factory reset removes it.

The control-plane archive target is selected by the deployment configuration,
not by its HTTP API: the appliance profile uses protected local file staging;
cloud profiles set `configurationArchiveTarget: s3` and a dedicated prefix.
Both use the same `ArchiveTarget` contract and authenticated archive format.
The S3 credentials remain a protected runtime secret and must be separate from
ordinary application-object credentials in production cloud profiles.

For local PostgreSQL, `install --bootstrap-mode restore-recovery-set` verifies
every member and checks that the recovery set's platform version and pinned
PostgreSQL image match the signed bundle before target mutation. If the set
includes a configuration archive, the installer authenticates it with the
supplied key at preflight. It starts infrastructure first, restores the
database artifact, and then starts the control plane with the desired
configuration already present in the restored database.

Workspaces, build caches, inference models, and objects outside the declared
local blob store are outside the current recovery scope. Additional objects
need an ownership and selection contract. A future encrypted key/certificate
component needs an explicit ownership, rotation, and target-identity policy.

## Required scenario matrix

- ordinary pod/control-plane restart retains PostgreSQL desired configuration;
- fresh installation starts from signed defaults only;
- configuration archive import restores desired configuration to a new
  single-node appliance while retaining its target identity and secrets;
- the same archive imports into a cloud-managed PostgreSQL deployment through
  the same API contract;
- full recovery set restores a failed appliance from a clean target;
- the same full checkpoint offers independently authorized configuration-only
  and account-scoped Geo restores, with per-component provenance and status;
- Geo-only, platform without Geo, and split deployments each use the declared
  inventory and distinguish an unavailable participant from an absent role;
- corrupted, unsigned/unauthenticated, incompatible, incomplete, or replayed
  archives fail before destination mutation;
- interrupted export, import, and restore recover deterministically;
- blob-dependent configuration detects missing declared objects;
- multi-node topology never mistakes a worker's node-local models/workspaces
  for shared control-plane configuration;
- no command needs public internet access and no secret escapes manifests,
  logs, evidence, CLI arguments, or support bundles.

