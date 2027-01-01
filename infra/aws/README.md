# Private AWS qualification deployment

The same three release role configuration files drive a private AWS appliance.
The regional Terraform state owns the shared network and ALB. Each cluster has
an independent state, target group, stable three-member inventory, encrypted EBS
volumes and pinned on-demand runner launch template. The first supported AWS
configuration is AMD64 `application-core` in Mumbai (`ap-south-1`).

The initial minimum-size experiment uses three `t3.small` members, each with
two vCPUs and nominal 2 GiB RAM. The installer checks at least 1792 MiB of
usable RAM per host. This is an admission floor for qualification; measure
pod requests, memory peaks, CPU credits, and capacity on the two surviving
nodes before claiming a production sizing tier. Increase node size when the
measured workload requires it.

The infrastructure and delivery implementation is available for **qualification**.
The production go-live gates in the [HA plan](../../docs/internal/three-node-production-ha-plan.md)
must be completed before supporting a data-bearing production appliance. The
coordinator requires `aws.deployment.purpose: qualification` until those gates
have been implemented and exercised. No real AWS deployment has been used to
qualify this code yet.

## Prepare the account once

- Use AWS CLI v2 and Terraform 1.10 or newer. The Terraform AWS provider is
  locked to the checked-in version. Configure AWS SSO or another short-lived
  scoped identity outside the config files. Account IDs are quoted strings.
- Select three available Mumbai AZ IDs in your account and non-overlapping
  VPC/subnet CIDRs. Name globally unique regional state, release, backup and
  report buckets. The wrapper can create the state bucket separately.
- Choose pinned Ubuntu Server 24.04 AMD64 AMIs. The node AMI must include
  `xfsprogs`, `util-linux`, Python 3, curl, systemd and SSH. Ubuntu's configured
  SSH account must support `sudo -n`. The runner AMI must include Python 3.12
  or later, AWS CLI v2, bash, OpenSSH, tar, gzip, curl and standard utilities.
  Bake these prerequisites into the reviewed AMIs. No package download is
  performed on a private node or runner during installation. The ephemeral
  runner receives a locally built, vendor-based Linux `zonctl` verifier and
  the committed release coordinator over its EICE SSH connection.
- Choose dedicated EC2 key pairs and protected local identity files for the
  nodes and runner. The coordinator checks SSH fingerprints against the EC2
  console's host-key fingerprint block before sending protected data. Ensure
  the pre-baked AMIs generate unique host keys and publish fingerprints in the
  console. For already qualified node keys, config may contain an explicit
  `aws.deployment.node_host_fingerprints` mapping from slot to a list of trusted
  SHA256 fingerprints. The ephemeral runner always uses EC2 console evidence.
- Supply regional ACM certificate ARN(s) covering the configured hostnames and
  an ALB trust-store ARN for zone-specific Cloudflare authenticated origin
  pulls. Populate the **complete** current Cloudflare IPv6 CIDR list in the
  regional config. The example list contains only an illustration. For the
  optional dualstack IPv4 fallback, also populate the IPv4 CIDRs. Configure
  Cloudflare proxied CNAMEs using the ALB DNS output, Full (Strict), origin
  authentication, WAF/rate limits and private dynamic-page cache exclusions.
  The target connection remains HTTPS to Traefik with the original hostname.
- Select external HTTPS egress explicitly if the chosen application requires
  it. `none` has an S3 gateway and private management paths without NAT. The
  `nat-per-az` selection provisions a NAT gateway and public IPv4 per AZ and
  permits node HTTPS egress (for example the WhatsApp Graph API). The runner
  remains limited to private SSH, verification and S3 in either case.

The provisioning identity needs scoped EC2/VPC, ELB, S3, IAM creation and
Terraform state-lock permissions for this account. The deployment coordinator
needs read-only EC2/subnet/launch-template/ELB inventory (including
`ec2:DescribeInstanceAttribute` to validate termination protection) and console-output
access, permission to launch and terminate the tagged runner using its exact
launch template and instance profile, permission to pass that role, EICE
OpenTunnel access for that endpoint, and narrowly scoped S3 object/version
permissions for this cluster's `clusters/<cluster>/` prefixes. Conditional
lease deletion needs `s3:GetObject` and `s3:DeleteObject` on its lease key.
Backup monitoring also requires prefix-scoped `s3:ListBucket` for report
objects and `s3:GetObjectVersion` on retained reports, backups and releases.
Keep AWS credentials, SSH keys, first administrator passwords, TLS private
keys and integration descriptors outside Terraform state and S3 release data.

## Infrastructure from the existing devhost configuration

Start with the [AWS devhost YAML example](../../.agents/skills/release/references/config.aws-devhost.example.yaml).
Use indented YAML scalar lists for hostnames, CIDRs and certificates, and
`[]` for empty lists. The shared configuration reader also accepts existing
JSON role files. The same build/publish and install role files remain separate.
Add a second cluster to `aws.clusters` with distinct names and listener rule
priorities to reuse the same regional state. Select it with
`target_host.cluster_id`. Set the stable `bootstrap_slot` explicitly.
Keep all cluster declarations in the regional configuration and serialize
regional and cluster infrastructure changes. The wrapper checks for conflicting
existing host rules and priorities when planning and applying a cluster.

State, regional and cluster provisioning are explicit reviewed operations.
From the developer machine, substitute the absolute devhost config path:

```bash
python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope state plan
# Review the state bucket plan, then use the exact path and displayed SHA256.
python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope state apply \
  --plan /path/to/review.tfplan --approve-digest <displayed-sha256>

python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope regional plan
python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope regional apply \
  --plan /path/to/review.tfplan --approve-digest <displayed-sha256>

python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope cluster plan
python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope cluster apply \
  --plan /path/to/review.tfplan --approve-digest <displayed-sha256>
```

If using an existing separately provisioned state bucket, start at the regional
plan after verifying its versioning and privacy. Back up the small local state
for the bootstrap bucket separately. The remote regional and per-cluster states
use the S3 native lockfile. The wrapper binds approval to the exact plan bytes,
account, state key, source and variables, rejects deletes/replacements and
in-place changes to live member instances/volume attachments/retained volumes.
It never runs an apply during deployment. A permanent member replacement needs
the signed lifecycle workflow rather than a Terraform instance replacement.
`receipt` reads the selected state and regenerates its non-secret output file.
Use the cluster receipt path in `aws.deployment.receipt_file`.

### Review a future rolling instance resize

Each cluster slot has a stable EC2 instance ID, private address and retained
root, data and blob-storage EBS volumes. A compatible EBS-backed EC2 instance
type change stops and starts the same instance. A three-member cluster can
retain a two-member quorum during one such operation if the two remaining
members have sufficient capacity and the providers are fully redundant.

To review the first step from `t3.small` to `t3.medium`, edit only the selected
slot's `instance_type` in the developer-host configuration and create a
single-member resize review:

```bash
python3 scripts/aws-infra.py --config ~/zon-aws-devhost.yaml --scope cluster \
  --resize-slot zon-1 plan
```

The review must contain exactly one in-place instance-type update and preserve
all other instance attributes, retained disks, attachments and infrastructure.
Changing several slots, replacing an instance or altering a volume is rejected.
The ordinary infrastructure apply command rejects these review artifacts.

The coordinated resize execution remains a qualification gate. Before enabling
it, the maintenance workflow must acquire the existing per-cluster S3 lease,
verify a current independently authenticated recovery checkpoint, and verify
all three K3s members and durable providers, including PostgreSQL standby
replay, NATS replica convergence and full object-shard redundancy. Withdraw only
the selected ALB target and wait for connection draining. Use a graceful host
stop/start with the approved new instance type; preserve its root and retained
volumes, private address and instance ID. Confirm the two surviving nodes and
public application routes throughout the operation. After restart, check the
original Kubernetes node identity, volume identities and mounts, renewed
leases, provider replication, restored ALB health and application data. Restore
full redundancy before permitting a resize operation on a different slot.
Leave the other nodes untouched if the selected member fails to recover.

The earlier distributed blob provider could delete dangling object metadata
during a dry-run. The patched pinned-source provider now supplies a read-only
deep audit, and the installer requires all members to report the reviewed
patch identity before using it. The local three-member fixture passed
under-replication and sequential recovery checks. The three-AZ rolling-resize
exercise and coordinated execution workflow are still required before enabling
data-bearing resize.
Do not apply a resize review directly using Terraform. See the
[EC2 instance-type change requirements](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/change-instance-type-of-ebs-backed-instance.html)
and the [HA plan](../../docs/internal/three-node-production-ha-plan.md).

Each instance mounts the exact two retained encrypted volumes before K3s can
start: `/data/zon` and a distinct XFS `/data/zon/blob-storage-ha`. The AWS boot
unit verifies EBS NVMe identities and rejects a missing or wrong mount, even
when the filesystem beneath it is XFS. Initial formatting is restricted to
the explicitly provisioned blank disks and an initialization marker. The ALB's
private health check uses port 8444 and `/ready` to check those identities,
the node-local K3s API and the local Traefik HTTPS UI/session routes. Normal
client traffic remains HTTPS on port 443. The health listener accepts only
private ALB security-group traffic and returns only a 200/503 status. This is
a cloud provisioning readiness adapter, not a second application installer.
The first qualification uses the existing `zon-local-ha` provider backed by
retained gp3 EBS volumes. Dynamic EBS CSI requires its own signed-provider
implementation and qualification.

## Prepare and promote a signed release

Use the [existing build/publish role](../../.agents/skills/release/references/config.build-publish.example.yaml)
with explicit `release.version`, reviewed `release.update_source_pins: false`,
`build_flow.target_arch: amd64` and the four application-core delivery packs
`foundation,app-stack,provider-stack,geo-stack`. The production-style deploy
command consumes the already built, reviewed export; it never auto-commits,
rebuilds, rebases a release, or seeds a different dependency set in an approved
deployment job. Build/publish-only uses the usual build host and collects the
complete export when the devhost config selects `aws_private`:

```bash
export ZON_WS="$HOME/ws"
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config ~/zon-aws-devhost.yaml --build-publish-config ~/zon-build-publish.yaml
```

Set `aws.deployment.release_run_dir` to the collected run directory (not the
`artifacts/export` subdirectory). Independently obtain and set the trusted
release public key SHA256. Inspect the complete export and enter the returned
release ID and digest in `approved_release_id` and `approved_export_sha256`:

```bash
python3 scripts/aws-private-release.py inspect-export \
  --config ~/zon-aws-devhost.yaml --build-publish-config ~/zon-build-publish.yaml
```

Select a new `change_id` and `operation` each time and complete the
[AWS install role](../../.agents/skills/release/references/config.aws-install.example.yaml).
Export applicable first-admin/operator credentials only in the initiating
shell. Private-key files must be protected (0600). Then use the same three
configuration arguments and normal release loop:

```bash
bash .agents/skills/release/scripts/run-release-loop.sh \
  --config ~/zon-aws-devhost.yaml \
  --build-publish-config ~/zon-build-publish.yaml \
  --install-config ~/zon-aws-install.yaml
```

| Approved operation | Existing release flag | Gate |
| --- | --- | --- |
| `fresh` | none | All three members must be uninstalled, with no pending stage or K3s. |
| `upgrade` | none | Different compatible signed version, finalized inventory, independently verified off-cluster recovery checkpoint. |
| `refresh` | `--force-application-refresh` | Same installed version, approved exact signed export, same checkpoint gate. |
| `backup` | separate backup-only command below | Exact installed signed source publication, verified encrypted checkpoint and protected separate recovery key. |
| `reinstall_preserve` | `--clean-reinstall-preserve-data` | Exact already installed signed release, two verified recovery checkpoints including the exact fenced cutover, separately retained key, existing per-node signed reset/restore preflight. |

Private managed environments reject `--clean-reinstall-discard-data`. The
existing LAN and single public EC2 workflow still has its previously supported
options. A same-version refresh never invokes a reset or infrastructure apply.
Use `--verify-local` to explicitly opt into the existing local suite before
the deployment job. The normal private procedure always checks installed
health inside the VPC and runs client/UI/API qualification on the initiating
machine through Cloudflare, using public DNS and TLS verification. Provide
dedicated authenticated mini-app test sessions and require their checks for
production acceptance.

## Job safety and recovery

Each approved job acquires a conditional S3 per-cluster lease and a unique,
one-time change record. It verifies the actual EC2 instances, subnets, disk
attachments, runner template and target-group members against the Terraform
receipt. It publishes every checksum-verified artifact using a conditional
S3 put and obtains its immutable version ID. Bucket policies require conditional
job writes and lease deletes. The runner's IAM role and the gateway endpoint
permit release reads only. The runner stages those exact
versions through the gateway and verifies the SHA256, trusted public key,
signed version, architecture, release ID and every pack signature before any
cluster lifecycle mutation. The current publisher supports the four selected
application-core archives with a maximum of 5 GiB per object. Larger artifacts
need a version-bound, independently checked multipart publication path.

The private runner is launched from the pinned template and given protected
inputs over the independently checked EICE SSH connection. It uses temporary
private SSH identities and the existing `devhost_scp` signed installer. For
upgrade, refresh and recovery-backed reinstall, it captures an encrypted
portable recovery set with the source's receipt-pinned metadata. The initiating
machine independently authenticates that set with `zonctl verify-recovery-set`,
retains the operator key separately under the configured
`deployment.recovery_key_dir` (default for interactive operations is
`~/.run/zon-aws-recovery-keys`), and
publishes only the encrypted set and metadata to the protected backup bucket.
During recovery-backed reinstall the runner additionally waits at the original
writer fence before *any* reset for an independently verified off-runner copy
and acknowledgement of the exact cutover checkpoint and recovery journal.

The job succeeds only after installed verification, required external client
verification, all three target-group health checks, evidence collection and
runner termination. The redacted final result and release report are published
in the dedicated report bucket. Logs and detailed evidence remain in the
protected workstation run directory under `~/.run/zon-aws-jobs/`. The lease is
conditionally released only after successful termination and reporting.

A failed job preserves its lease and immutable change record. If a worker may
have started a lifecycle operation, it retains the runner for inspection rather
than terminating an active coordinator. The wrapper never automatically retries
a production-style mutation, rebuilds the export or retires cluster members.
Inspect the recorded runner, installed receipts, recovery journal and S3
evidence through approved private access, then reconcile the exact pending
operation. A replacement runner must recover the recorded checkpoint and key
if a cutover has started. Before manually releasing a failed lease, prove the
worker is inactive and the cluster is in a safe, reconciled state. Use the
recorded lease ETag with a conditional S3 delete; never delete a live lease or
reuse a consumed change ID. Automatic interrupted-run replacement and permanent
member enrollment still require implementation and qualification. A lost backup coordinator can now
be reconciled from a surviving enrolled server after externally fencing the old
coordinator, using the shared writer-fence recovery command in the installer
backup guide. Never release the S3 deployment lease before that reconciliation.

For every backup, upgrade, refresh and recovery-backed reinstall, configure
`deployment.backup_staging_min_free_gib` from a measured recovery-set size and
peak staging footprint on the source, runner and initiating machine. The
example's 10 GiB is illustrative for a small qualification data set. Actual
data, concurrent staging, runner disk size and backup-window measurements
determine the required floor.

## Scheduled portable backup and status

Use a separate protected devhost configuration with `deployment.operation`
set to `backup`, `backup_source_change_id` set to the exact original reviewed
release publication, and the corresponding original release approval fields.
Set an absolute protected `recovery_key_dir`, the measured staging floor and
`aws.backup_schedule.enabled: true`. Set `max_age_hours` to the agreed maximum
recovery-point age. The scheduler runs on a trusted management host with the
existing private deployment permissions, the same three role configurations
and separately protected SSH credentials.

```bash
python3 scripts/aws-backup.py run --config ~/zon-aws-backup.yaml \
  --build-publish-config ~/zon-build-publish.yaml \
  --install-config ~/zon-aws-install.yaml

python3 scripts/aws-backup.py status --config ~/zon-aws-backup.yaml
```

The run command consumes one change ID per UTC date, reuses the original
immutable signed publication, takes a portable backup with writers fenced,
independently verifies it, resumes writers, records all exact S3 versions and
terminates the runner. It cannot perform an installation or upgrade. The
status command checks the newest successful result, newer failure records,
recovery point age, exact retained backup and signed release object versions,
and the fingerprint of the separately held random recovery key. It returns a nonzero exit status for a
missed or unusable recovery point. Configure external scheduling and alerting
using these commands only after a qualification drill measures the maintenance
window and confirms the agreed RPO/RTO. A failed job retains the lease and
requires explicit reconciliation.

## Local verification

`make verify` runs the AWS configuration, conditional object transfer,
checkpoint, host readiness and dispatch regression tests without AWS
credentials. `make verify-aws-infra` initializes the locked provider with
`-backend=false`, validates all three roots and runs Terraform plans using
mock providers. No account or real resource is needed. Real infrastructure
apply and the subsequent fault, capacity, recovery and authenticated workload
tests require a separately approved qualification environment.

Relevant official references: [ALB address and AZ selection](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/application-load-balancers.html),
[ALB target health](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html),
[EICE private SSH](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-with-ec2-instance-connect-endpoint.html),
[S3 gateway endpoint](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html),
[S3 conditional write/delete](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-deletes.html),
[Terraform S3 native locking](https://developer.hashicorp.com/terraform/language/backend/s3).
