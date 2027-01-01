# Three-node private AWS setup

Use these three role files with the existing appliance release workflow.

- [devhost.yaml](devhost.yaml) selects the AWS account, regional Terraform
  infrastructure, three-node cluster, and reviewed deployment.
- [build-publish.yaml](build-publish.yaml) reuses the existing AMD64 offline
  build host and artifact files API.
- [install.yaml](install.yaml) selects application-core HA with three K3s
  servers, replicated ingress, CNPG, JetStream and distributed MinIO.

The first planned cluster is `aws-qual-01` in `ap-south-1`. Its proposed
separate hostnames are `app-aws-qual.zonited.com` and
`channels-aws-qual.zonited.com`. Each AZ has an ALB public subnet, a private
subnet and one `t3.small` AMD64 EC2 server (2 vCPU, 2 GiB nominal RAM).
Each server has a 32 GiB root volume, 64 GiB retained data volume and 32 GiB
retained XFS blob volume. The on-demand deployment runner is `m6i.large`
with a 60 GiB root disk. The node size is the initial minimum qualification
tier; the installer requires at least 1792 MiB of usable RAM per server.
Measure CPU credits, memory, peak storage and surviving two-node capacity
before selecting production instance types.

The default regional network has an IPv6 public ALB entrypoint for Cloudflare,
private IPv4 nodes, EC2 Instance Connect Endpoint (EICE), an S3 gateway endpoint
and no NAT gateways. Terraform creates the VPC, subnets, security groups,
shared ALB, target group, instances, retained disks, buckets and runner launch
template. Private IP addresses, instance IDs, ALB DNS name and runner template
ID are assigned by AWS and recorded in the infrastructure receipts. A new
cluster in the same regional configuration can reuse this ALB with its own
hostname rule, target group and independent Terraform state.

## 1. Copy the three configuration files

From the Mac, prepare a private working directory. The files in this
repository are templates; the copies are the operator's runtime settings.

```bash
export ZON_WS="$HOME/ws"
cd "$ZON_WS/appliance-release"
cfg="$HOME/zon-aws-three-node"
install -d -m 700 "$cfg"
cp -n configs/aws-three-node/devhost.yaml "$cfg/devhost.yaml"
cp -n configs/aws-three-node/build-publish.yaml "$cfg/build-publish.yaml"
cp -n configs/aws-three-node/install.yaml "$cfg/install.yaml"
chmod 600 "$cfg/devhost.yaml" "$cfg/build-publish.yaml" "$cfg/install.yaml"
install -d -m 700 "$HOME/.run/zon-aws-recovery-keys"
```

Use AWS CLI v2, Terraform 1.10 or later, Python 3, SSH and the current
repository checkouts. If necessary, install the AWS CLI on the Mac with
`brew install awscli`. Configure an AWS SSO profile or another short-lived,
scoped AWS identity, and select the correct account before planning.

```bash
aws configure sso --profile zon-qualification
aws sso login --profile zon-qualification
export AWS_PROFILE=zon-qualification
export AWS_REGION=ap-south-1
export AWS_DEFAULT_REGION=ap-south-1
aws sts get-caller-identity --query Account --output text
aws ec2 describe-availability-zones --region ap-south-1 \
  --filters Name=state,Values=available Name=zone-type,Values=availability-zone \
  --query 'AvailabilityZones[].[ZoneId,ZoneName]' --output table
aws ec2 describe-instance-type-offerings --region ap-south-1 \
  --location-type availability-zone-id \
  --filters Name=instance-type,Values=t3.small,m6i.large \
  --query 'InstanceTypeOfferings[].[InstanceType,Location]' --output table
```

## 2. Complete the account-specific inputs

| Input | Setting in these files |
| --- | --- |
| AWS account | Replace the 12-digit zero placeholder in `aws.regional.account_id`, ACM and trust-store ARNs, and the receipt path. |
| Three available Mumbai AZ IDs | Confirm the proposed `aps1-az1`, `aps1-az2`, `aps1-az3`; adjust zones, management AZ, each node's AZ and runner AZ together if necessary. |
| EC2 On-Demand quota | In Mumbai, ensure at least eight unused Standard On-Demand vCPUs are available for the three `t3.small` members and the temporary `m6i.large` runner. Existing instances also count against the regional quota. Request a quota increase if required. [AWS EC2 On-Demand quotas](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-on-demand-instances.html#ec2-on-demand-instances-limits) |
| CIDRs | Confirm `10.40.0.0/16` and its six subnets do not overlap networks you may connect. |
| AWS state and data buckets | Choose four globally unique names for `aws.state_bucket`, `aws.regional.release_bucket`, `report_bucket` and `backup_bucket`. The wrappers create them. |
| ACM TLS | Supply an issued Mumbai certificate ARN covering both exact public hostnames. Additional certificates can be added to the regional listener. |
| Cloudflare origin authentication | Supply a Mumbai ALB trust-store ARN whose CA signed the dedicated Cloudflare origin-pull client certificate. |
| Cloudflare IP allowlist | The IPv6 list was copied from Cloudflare's current published list. Recheck it immediately before regional planning. |
| Base AMIs | Supply pinned Ubuntu 24.04 AMD64 node and runner AMI IDs in Mumbai. Both may use the same account-owned prepared image. |
| EC2 SSH keys | Create or import two dedicated Mumbai EC2 key pairs. Match their names and protected local private-key files to `node_ssh_key_name`, `runner_ssh_key_name`, `node_identity_file` and `runner_identity_file`. |
| Public hostnames | Confirm the two proposed qualification names, and use the same names in the devhost and install files, including the UI smoke-check command. |
| External egress | Keep `egress: none` for the initial install and internal application checks. Select `nat-per-az` before provisioning if external WhatsApp/Graph or similar HTTPS integrations must be qualified in this run. This adds three NAT gateways and their public IPv4 charges. |
| Bootstrap and integration data | Provide fresh administrator/operator passwords through shell environment variables at deployment. Supply a separate protected qualification integration descriptor if required. |

Terraform itself assigns the three private addresses. Verify the EC2 key
files are mode 0600. To create fresh key pairs locally and import their public
keys, run the following only if those names do not already exist.

```bash
ssh-keygen -t ed25519 -N '' -f "$HOME/.ssh/zon-aws-qual-node" -C zon-aws-qual-node
ssh-keygen -t ed25519 -N '' -f "$HOME/.ssh/zon-aws-qual-runner" -C zon-aws-qual-runner
chmod 600 "$HOME/.ssh/zon-aws-qual-node" "$HOME/.ssh/zon-aws-qual-runner"
aws ec2 import-key-pair --key-name zon-aws-qual-node \
  --public-key-material "fileb://$HOME/.ssh/zon-aws-qual-node.pub"
aws ec2 import-key-pair --key-name zon-aws-qual-runner \
  --public-key-material "fileb://$HOME/.ssh/zon-aws-qual-runner.pub"
```

The unattended deployment coordinator uses these private identity files
through SSH in batch mode. Use dedicated automation keys with protected local
storage and ensure they work without an interactive passphrase prompt.

### Prepare the AMI and TLS resources

1. Launch a temporary, clean Ubuntu Server 24.04 LTS x86_64 image-building
   EC2 in Mumbai with restricted management access. Install the base tools
   before imaging. On the disposable builder use
   `sudo apt-get update` and
   `sudo apt-get install -y xfsprogs util-linux python3 curl ca-certificates openssh-server bash tar gzip unzip`.
   Install the verified AWS CLI v2 Linux x86_64 distribution using the AWS
   installation instructions. Check `python3 --version`, `aws --version`,
   `sudo -n true` as the ubuntu user, and systemd, XFS and SSH tooling.
   Python must be at least 3.12 on the runner.
2. Make sure the clean image contains no appliance data, AWS credentials,
   private SSH keys or integration credentials. Prepare cloud-init for a new
   instance with `sudo cloud-init clean --logs --machine-id` on the disposable
   builder, and confirm its image configuration regenerates SSH host keys and
   publishes SSH host-key fingerprints to the EC2 console on first boot.
   At the end of the disposable builder session remove the temporary builder
   authorized keys from the ubuntu account, run the cloud-init clean command
   and shut the builder down. Create a private EBS-backed AMI from the stopped
   instance in the account with EC2 Create image, wait
   until it is available, then enter its ID for both AMI fields if applicable.
   Independently check fingerprints on a test launch before trusting the AMI.
   Retire the temporary builder once the image has been reviewed.
3. In ACM in Mumbai, request a public certificate covering both proposed
   qualification DNS names and complete DNS validation through Cloudflare.
   Wait until its status is issued and record its ARN.
4. Prepare a dedicated private CA and signed client certificate for Cloudflare
   authenticated origin pulls. Upload the client certificate and its private
   key using Cloudflare's per-hostname custom AOP setup, restricted to the
   two qualification hostnames. Store only the CA certificate bundle in a
   protected versioned Mumbai S3 bucket used for trust-store preparation.
   In EC2 Load Balancing, create a trust store from that CA bundle and record
   the trust-store ARN. The regional ALB HTTPS listener uses this store in
   mutual TLS verify mode.

The application nodes and runner install from the signed offline bundle
without fetching prerequisites from the internet. The build and signing keys
and all runtime credentials are separate from Terraform state.

See the [AWS CLI installation guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html),
[EC2 AMI creation guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/creating-an-ami-ebs.html),
[Cloudflare custom per-hostname AOP setup](https://developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/set-up/per-hostname/)
and [ALB trust-store setup](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/configuring-mtls-with-elb.html).
Recheck [Cloudflare IP ranges](https://www.cloudflare.com/ips/) before applying.

The provisioning identity needs infrastructure and state-lock permissions; the
deployment identity needs scoped EC2/ELB inventory, EC2 console and runner
launch/termination, role passing, EICE tunnel and conditional S3 access.
The [private AWS guide](../../infra/aws/README.md#prepare-the-account-once)
lists the exact required capability classes and custody requirements.

## 3. Provision with reviewed Terraform plans

After filling the runtime devhost file, use the repository's wrapper. Run
each plan, review its output, then replace both placeholders on that scope's
apply command with the exact plan path and SHA256 printed by the wrapper.
The cluster plan relies on the regional receipt, so complete scopes in order.

```bash
cd "$ZON_WS/appliance-release"
cfg="$HOME/zon-aws-three-node"

python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope state plan
# Review; copy the printed exact path and digest.
python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope state apply \
  --plan /path/to/state/review.tfplan --approve-digest STATE_PLAN_SHA256

python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope regional plan
# Review; copy the printed exact path and digest.
python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope regional apply \
  --plan /path/to/regional/review.tfplan --approve-digest REGIONAL_PLAN_SHA256

python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope cluster plan
# Review; copy the printed exact path and digest.
python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope cluster apply \
  --plan /path/to/cluster/review.tfplan --approve-digest CLUSTER_PLAN_SHA256
```

If a separately provisioned, protected versioned Terraform state bucket is
already available, begin with the regional scope. Back up the bootstrap
state separately. Each successful apply prints a non-secret receipt path.
Use the printed cluster receipt path as `aws.deployment.receipt_file`.
The regional and cluster receipts include the ALB DNS name. To regenerate
the receipt without applying any change, run

```bash
python3 scripts/aws-infra.py --config "$cfg/devhost.yaml" --scope cluster receipt
```

## 4. Point Cloudflare at the regional ALB

Create proxied CNAME records for both qualification hostnames, with the same
ALB DNS name from the receipt as the target. Set Full (Strict) TLS, custom
authenticated origin pulls for the two names, and WAF/rate limits appropriate
to the qualification site. Exclude dynamic API/authentication/private content
from caching. Confirm the original Host header is preserved by default and
avoid any Cloudflare origin host override. Do not change the current public
EC2 hostnames as part of this qualification.

The ALB uses port 443 with ACM and mutual TLS verification, preserves the
hostname and forwards HTTPS to Traefik on port 443. ALB encrypts the backend
connection; the target certificate is not validated by the ALB. A private HTTP readiness
check on 8444 checks the retained mounts, K3s and Traefik. Targets may report
unhealthy until the signed appliance installation completes. For an origin
connectivity issue with the default IPv6 ALB, review the Cloudflare and ALB
configuration before considering `dualstack` with the complete IPv4 CIDR list.
See the [AWS target group TLS behavior](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-target-groups.html).

## 5. Inspect and deploy the signed candidate

The templates already point at the retained LAN-tested release
`0.1.26-ha-safety.20270101072507`, exact release ID
`local-0.1.26-ha-safety.20270101072507-20270101T084542Z`.
The public signing-key SHA256 is pinned from the previously collected,
verified LAN build receipt. Keep the complete run directory available.
The approval fields intentionally require operator review for this AWS job.

When the candidate changes, use an explicitly chosen new product version
in `build-publish.yaml`, build/publish alone, set the resulting run directory
and independently trusted signing-key SHA256 in the devhost config, and
inspect that exact new candidate. A new offline build uses the existing
`DEV_REGISTRY`, `DEV_REGISTRY_USER`, `DEV_REGISTRY_TOKEN`,
`DEV_REGISTRY_TLS_VERIFY`, `DEV_IMAGE_REPO`, `DEV_IMAGE_NAME`,
`DEV_IMAGE_TAG` and `APPLIANCE_BUILD_SUDO_PASSWORD` environment variables
from the current EC2 release workflow. The retained export deployment
requires AWS access and the bootstrap credentials; the LAN build is already
complete.

```bash
# Only when building a new reviewed release.
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config "$cfg/devhost.yaml" \
  --build-publish-config "$cfg/build-publish.yaml"
```

For the retained or newly built candidate, run the local export inspection:

```bash
python3 scripts/aws-private-release.py inspect-export \
  --config "$cfg/devhost.yaml" \
  --build-publish-config "$cfg/build-publish.yaml"
```

Review the version, exact signed release ID and export digest. Copy the
returned `approved_release_id` and `approved_export_sha256` into
`aws.deployment` in the devhost file. Retain `operation: fresh` and a unique,
unused change ID for the first install. Export fresh bootstrap passwords
in the initiating shell.

```bash
printf 'New administrator password: '
read -rs APPLIANCE_FIRST_ADMIN_PASSWORD
printf '\n'
export APPLIANCE_FIRST_ADMIN_PASSWORD
printf 'New operator password: '
read -rs APPLIANCE_FIRST_OPERATOR_PASSWORD
printf '\n'
export APPLIANCE_FIRST_OPERATOR_PASSWORD

bash .agents/skills/release/scripts/run-release-loop.sh \
  --config "$cfg/devhost.yaml" \
  --build-publish-config "$cfg/build-publish.yaml" \
  --install-config "$cfg/install.yaml"
```

The runner checks the receipt against the live AWS inventory, publishes the
approved signed export with immutable S3 object versions, launches a private
runner and stages the exact export using the S3 endpoint. It runs the
existing signed installer across all three nodes, then checks installed
health, external HTTPS and all three ALB targets. On success it collects
evidence and terminates the runner. Review the report under
`~/.run/zon-aws-jobs/<account>/aws-qual-01/<change_id>/`.

## 6. Subsequent deployments and qualification

For a compatible signed version upgrade, review a new candidate and set
`operation: upgrade` with a new change ID. For an approved same-version
application refresh set `operation: refresh` and pass
`--force-application-refresh` to the same three-config command. Both use a
verified recovery checkpoint and the existing coordinated release lifecycle.
The separate `reinstall_preserve` operation uses
`--clean-reinstall-preserve-data` and its recovery/reset gates. A private
data-discard reset and automatic repeated deployment attempts are rejected.

Before production acceptance, exercise the actual AWS N-1 failure and public
request tests, capacity measurements, authenticated Bills and Water Can
sessions, off-cluster backup and fresh disaster restore. The still-pending
permanent-member replacement and coordinated resize gates are documented
in the [three-node HA plan](../../docs/internal/three-node-production-ha-plan.md).
Measure recovery staging before setting `backup_staging_min_free_gib` for
data-bearing jobs and enable the scheduled backup workflow only after
qualification. See the [private AWS guide](../../infra/aws/README.md) for
failed-job reconciliation, backup-only jobs and status monitoring.

No AWS resources are created by these configuration templates alone.
