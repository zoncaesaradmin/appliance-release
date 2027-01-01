#!/usr/bin/env python3
"""Approved private AWS release promotion using the existing signed installer."""

import argparse
import base64
import datetime as dt
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from aws_private import (AWS, ROOT, RELEASE_SCRIPTS, canonical_digest, check_host_key, cutover_descriptor,
                         console_fingerprints, digest, export_descriptor, load_aws_config,
                         load_config, require, run, write_json)


def deployment_inputs(args):
    config, aws, regional, cluster = load_aws_config(args.config)
    deployment = aws["deployment"]
    build = load_config(args.build_publish_config)
    version = build["release"]["version"]
    require(build["release"].get("update_source_pins") is False, "Production AWS promotion requires release.update_source_pins: false and an already built signed export")
    require(build["build_flow"]["target_arch"] == "amd64", "Private application-core deployment requires AMD64")
    run_dir = Path(deployment["release_run_dir"]).expanduser().resolve()
    export = run_dir / "artifacts/export"
    descriptor = export_descriptor(export, version, deployment["trusted_signing_key_sha256"])
    metadata = json.loads((run_dir / "metadata/build-publish.json").read_text())
    receipt = json.loads((export / "build-publish.json").read_text())
    require(all(metadata.get(k) == v for k, v in receipt.items()), "Export and collected build metadata disagree")
    expected = {name: entry["sha256"] for name, entry in descriptor["files"].items()
                if name not in ("sha256sum.txt", "build-publish.json")}
    require({entry["path"]: entry["digest"].removeprefix("sha256:") for entry in metadata["artifactChecksums"]} == expected,
            "Build metadata does not attest the complete export checksum list")
    return config, aws, regional, cluster, deployment, build, run_dir, descriptor, metadata


def validate_deployment(args, deployment, cluster, descriptor, install):
    require(deployment["approved_release_id"] == descriptor["release_id"] and
            deployment["approved_export_sha256"] == canonical_digest(descriptor), "The configured approval does not match the exact signed export; run inspect-export")
    change = deployment["change_id"]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", change), "Provide a unique change_id for this approved deployment")
    operation = deployment["operation"]
    require(not args.clean_reinstall_discard_data, "Private production rejects data-discard reinstall; provision a separately authorized disposable cluster")
    require(operation in ("fresh", "upgrade", "refresh", "reinstall_preserve", "backup"), "Approve one operation: fresh, upgrade, refresh, reinstall_preserve or backup")
    require(deployment.get("purpose") == "qualification", "Private AWS production promotion requires the outstanding replacement, recovery, application and three-AZ qualification gates")
    require(args.force_application_refresh == (operation == "refresh"), "The application refresh flag must match the approved operation")
    require(args.clean_reinstall_preserve_data == (operation == "reinstall_preserve"), "The recovery-backed reinstall flag must match the approved operation")
    if operation != "fresh":
        minimum = deployment.get("backup_staging_min_free_gib")
        require(type(minimum) is int and minimum > 0, "Data-bearing jobs require a measured positive backup_staging_min_free_gib")
    if operation == "backup":
        source_change = deployment.get("backup_source_change_id", "")
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", source_change) and source_change != change,
                "A backup requires the original signed publication change ID")
        require(bool(deployment.get("recovery_key_dir")), "Recurring backups require explicitly configured separate recovery key custody")
    product = install["install"]
    policy = product["deployment"]
    require(product["appliance_profile"] == "application-core" and product["bundle_transport"] == "devhost_scp" and
            product["tls_termination"] == "traefik" and policy["environment"] == "aws" and
            policy["profile"] == "cnpg-postgres-v1" and policy["availability"] == "ha" and
            policy["messaging"]["mode"] == "clustered" and policy["blob_storage"]["mode"] == "distributed" and
            policy["ingress"]["replicas"] == 3, "Use the qualified common application-core provider policy and three private Traefik replicas")
    require(not policy["ingress"].get("lan_vip") and not policy["ingress"].get("lan_interface"), "LAN floating ingress is incompatible with AWS ALB")
    require(not any(product.get(key) for key in ("cloudflare_tunnel_token_file", "image_pull_registry", "recovery_set_path", "recovery_key_file", "recovery_bundle_export_dir")), "AWS production requires signed local bundle transport and direct Traefik TLS")
    require(product.get("auth_service_otp_delivery_mode") == "event", "Replicated authentication requires event delivery")
    require(not product.get("geo_snapshot", {}).get("endpoint"), "External application object storage requires its own AWS provider qualification")
    hosts = set(cluster["hostnames"])
    for key in ("public_origin", "provider_origin", "operator_origin", "channel_integration_origin"):
        raw = product.get(key)
        if not raw and key in ("provider_origin", "operator_origin"):
            continue
        parsed = urlsplit(raw or "")
        require(parsed.scheme == "https" and parsed.hostname in hosts and parsed.port in (None, 443) and
                not parsed.username and not parsed.password and parsed.path in ("", "/") and not parsed.query and not parsed.fragment,
                f"install.{key} must use an approved HTTPS ALB hostname")
    client = install["client_verification"]
    require(client["base_url"].rstrip("/") == product["public_origin"].rstrip("/") and not client.get("connect_ip"),
            "Public client verification must use the public Cloudflare hostname without a direct address override")
    for key in ("allow_ingress_warning", "allow_verify_schema_bug"):
        require(install["verification"].get(key) is False, f"Production verification requires verification.{key}: false")
    return change, operation


def validate_live_inventory(api, regional, cluster, receipt):
    require(receipt["schema_version"] == 1 and receipt["account_id"] == regional["account_id"] and
            receipt["region"] == regional["region"] and receipt["environment"] == regional["name"] and
            receipt["cluster_id"] == cluster["name"] and receipt["bootstrap_slot"] == cluster["bootstrap_slot"] and
            receipt["architecture"] == cluster["architecture"] and set(receipt["hostnames"]) == set(cluster["hostnames"]) and
            receipt["app_hostname"] == cluster["app_hostname"], "Infrastructure receipt does not match this configuration")
    require(all(receipt[k] == regional[k] for k in ("release_bucket", "report_bucket", "backup_bucket")), "Infrastructure receipt bucket mismatch")
    nodes = receipt["nodes"]
    require(set(nodes) == set(cluster["nodes"]) and len(nodes) == 3, "Infrastructure receipt must contain exactly the three approved slots")
    ids = [node["instance_id"] for node in nodes.values()]
    addresses = [node["private_ip"] for node in nodes.values()]
    require(len(set(ids)) == len(set(addresses)) == 3 and all(re.fullmatch(r"i-[0-9a-f]+", value) for value in ids), "Invalid duplicate EC2 instances or addresses")
    for address in addresses:
        require(ipaddress.IPv4Address(address) in ipaddress.IPv4Network(regional["vpc_cidr"]), "Instance address outside the VPC")
    response = api.json("ec2", "describe-instances", "--instance-ids", *ids)
    instances = {node["InstanceId"]: node for reservation in response["Reservations"] for node in reservation["Instances"]}
    subnets = api.json("ec2", "describe-subnets", "--subnet-ids", *receipt["private_subnets"].values())["Subnets"]
    subnet_by_id = {item["SubnetId"]: item for item in subnets}
    for slot, node in nodes.items():
        actual = instances[node["instance_id"]]
        expected_az = cluster["nodes"][slot]["az_id"]
        expected_subnet = receipt["private_subnets"][expected_az]
        enis = actual.get("NetworkInterfaces", [])
        require(actual["State"]["Name"] == "running" and actual["PrivateIpAddress"] == node["private_ip"] and
                not actual.get("PublicIpAddress") and all(not eni.get("Association", {}).get("PublicIp") and not eni.get("Ipv6Addresses") for eni in enis) and
                actual["SubnetId"] == expected_subnet and subnet_by_id[expected_subnet]["AvailabilityZoneId"] == expected_az == node["az_id"] and
                actual["VpcId"] == receipt["vpc_id"] and actual["Architecture"] == "x86_64" and node["ssh_user"] == "ubuntu" and
                actual["ImageId"] == cluster["node_ami_id"] and actual["InstanceType"] == cluster["nodes"][slot]["instance_type"],
                f"Live EC2 member does not match approved private inventory: {slot}")
        tags = {tag["Key"]: tag["Value"] for tag in actual.get("Tags", [])}
        require(tags.get("ZonCluster") == cluster["name"] and tags.get("ZonSlot") == slot, f"EC2 ownership mismatch for {slot}")
        protected = api.json("ec2", "describe-instance-attribute", "--instance-id", node["instance_id"], "--attribute", "disableApiTermination")
        require(protected.get("DisableApiTermination", {}).get("Value") is True, f"EC2 termination protection is disabled for {slot}")
        attached = {mapping["Ebs"]["VolumeId"] for mapping in actual.get("BlockDeviceMappings", []) if "Ebs" in mapping}
        require({node["data_volume"], node["blob_volume"]} <= attached, f"Expected retained EBS volumes missing for {slot}")
    template = api.json("ec2", "describe-launch-template-versions", "--launch-template-id", receipt["runner_template_id"],
                        "--versions", str(receipt["runner_template_version"]))["LaunchTemplateVersions"][0]["LaunchTemplateData"]
    interfaces = template["NetworkInterfaces"]
    require(len(interfaces) == 1 and interfaces[0].get("AssociatePublicIpAddress") is False and
            interfaces[0]["SubnetId"] == receipt["private_subnets"][cluster["runner_az_id"]] and
            template["ImageId"] == cluster["runner_ami_id"] and template["InstanceType"] == cluster["runner_instance_type"] and
            template["MetadataOptions"]["HttpTokens"] == "required", "Runner launch template changed or is not private")
    targets = api.json("elbv2", "describe-target-health", "--target-group-arn", receipt["target_group_arn"])["TargetHealthDescriptions"]
    require({entry["Target"]["Id"] for entry in targets} == set(ids) and all(entry["Target"]["Port"] == 443 for entry in targets),
            "ALB target group must contain the exact three cluster instance IDs on HTTPS port 443")
    groups = api.json("elbv2", "describe-target-groups", "--target-group-arns", receipt["target_group_arn"])["TargetGroups"]
    require(len(groups) == 1 and all(groups[0].get(key) == value for key, value in {
        "Protocol": "HTTPS", "Port": 443, "TargetType": "instance", "VpcId": receipt["vpc_id"],
        "HealthCheckProtocol": "HTTP", "HealthCheckPort": "8444", "HealthCheckPath": "/ready"}.items()),
        "ALB target group differs from the approved private HTTPS and readiness configuration")
    rules = api.json("elbv2", "describe-rules", "--listener-arn", receipt["listener_arn"])["Rules"]
    selected = [rule for rule in rules if rule["RuleArn"] == receipt["listener_rule_arn"]]
    require(len(selected) == 1 and selected[0]["Priority"] == str(cluster["listener_priority"]), "Approved cluster listener rule is absent")
    rule = selected[0]
    conditions = rule["Conditions"]
    require(len(conditions) == 1 and conditions[0]["Field"] == "host-header" and
            set(conditions[0]["HostHeaderConfig"]["Values"]) == set(cluster["hostnames"]), "ALB hostname rule changed")
    actions = rule["Actions"]
    require(len(actions) == 1 and actions[0]["Type"] == "forward" and
            actions[0].get("TargetGroupArn") == receipt["target_group_arn"], "ALB hostname rule no longer forwards to the cluster target group")


def trusted_fingerprints(api, instance, override=None, attempts=30):
    if override:
        require(all(re.fullmatch(r"SHA256:[A-Za-z0-9+/]{43}", item) for item in override), "Invalid configured SSH fingerprint")
        return list(override)
    for _ in range(attempts):
        response = api.json("ec2", "get-console-output", "--instance-id", instance, "--latest")
        fingerprints = console_fingerprints(response.get("Output"))
        if fingerprints:
            return sorted(fingerprints)
        time.sleep(4)
    raise ValueError(f"EC2 console has no SSH host fingerprints for {instance}; provide independently verified fingerprints")


def ssh_config(path, api, receipt, instance, key, known_hosts):
    require(re.fullmatch(r"i-[0-9a-f]+", instance) and re.fullmatch(r"eice-[0-9a-f]+", receipt["eice_id"]), "Invalid EICE target identity")
    command = shlex.join([*api.command("ec2-instance-connect", "open-tunnel"), "--instance-id", instance,
                          "--instance-connect-endpoint-id", receipt["eice_id"]])
    path.write_text(f'''Host zon-runner
    HostName {instance}
    User ubuntu
    HostKeyAlias {instance}
    ProxyCommand {command}
    IdentityFile "{key}"
    IdentitiesOnly yes
    UserKnownHostsFile "{known_hosts}"
    GlobalKnownHostsFile /dev/null
    HashKnownHosts no
    StrictHostKeyChecking accept-new
    BatchMode yes
    ConnectTimeout 15
    ServerAliveInterval 30
    ServerAliveCountMax 3
''')
    path.chmod(0o600)


def private_file(value):
    path = Path(value).expanduser().resolve(strict=True)
    require(path.is_file() and path.stat().st_mode & 0o077 == 0, f"Use a protected regular file (0600): {path}")
    require(not any(ch in str(path) for ch in ('"', '\n', '\r')), "Invalid protected file path")
    return path


def recovery_key_directory(deployment, account, cluster):
    configured = deployment.get("recovery_key_dir")
    if configured:
        root = Path(configured).expanduser()
        require(root.is_absolute(), "Recovery key custody directory must be an absolute protected path")
        root = root.resolve(strict=True)
        require(root.is_dir() and root.stat().st_mode & 0o077 == 0, "Recovery key custody directory must be protected (0700)")
    else:
        root = Path.home() / ".run/zon-aws-recovery-keys"
    key_dir = root / account / cluster
    key_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(key_dir.stat().st_mode & 0o077 == 0, "Protected recovery key directory is required")
    return key_dir


def existing_publication(api, receipt, cluster, source_change, descriptor, result_root):
    bucket, account = receipt["release_bucket"], receipt["account_id"]
    key = f"clusters/{cluster}/releases/{source_change}/publication.json"
    entry = api.object_version(bucket, key, account)
    publication = result_root / "published-export.json"
    api.get_versioned(bucket, entry, publication, account)
    manifest = json.loads(publication.read_text())
    require(manifest["descriptor"] == descriptor and set(manifest["versions"]) == set(descriptor["files"]),
            "Original S3 publication differs from the approved signed export")
    for name, version in manifest["versions"].items():
        require(version["key"] == f"clusters/{cluster}/releases/{source_change}/{name}" and
                all(version[field] == descriptor["files"][name][field] for field in ("sha256", "size")) and
                version.get("version_id") not in (None, "", "null"), "Invalid source publication version identity")
    write_json(result_root / "source-publication.json", entry)
    return manifest


def build_verifier(workspace, output, linux=False):
    env = {**os.environ, "CGO_ENABLED": "0", "GOWORK": "off"}
    if linux:
        env.update(GOOS="linux", GOARCH="amd64")
    run(["go", "build", "-mod=vendor", "-o", output, "./cmd/zonctl"], cwd=workspace / "appliance-ctl", env=env)


def stage_job_capsule(workspace, staging, install, build, deployment, manifest, receipt, fingerprints, operation):
    job = staging / "job"
    job.mkdir(mode=0o700)
    secrets_dir = job / "protected"
    secrets_dir.mkdir(mode=0o700)
    repository = job / "workspace/appliance-release"
    repository.mkdir(mode=0o700, parents=True)
    # Only the reviewed release checkout is shipped. No .git credentials,
    # developer caches, source trees, or local runtime config enter the kit.
    archive = staging / "release-source.tar"
    with archive.open("wb") as output:
        run(["git", "-C", ROOT, "archive", "HEAD"], stdout=output)
    run(["tar", "-xf", archive, "-C", repository])
    build_verifier(workspace, job / "zonctl-verify", linux=True)
    key = private_file(deployment["node_identity_file"])
    shutil.copy2(key, secrets_dir / "node-key")
    shutil.copymode(key, secrets_dir / "node-key")
    product = install["install"]
    for field in (() if operation == "backup" else ("tls_cert_file", "tls_key_file", "channel_integration_runtime_file")):
        if product.get(field):
            source = Path(product[field]).expanduser().resolve(strict=True) if field == "tls_cert_file" else private_file(product[field])
            require(source.is_file(), f"Missing {field}")
            target = secrets_dir / field
            shutil.copyfile(source, target)
            target.chmod(0o600)
            product[field] = f"protected/{field}"
    credentials = {}
    for flag, env_name in (("bootstrap_admin", "APPLIANCE_FIRST_ADMIN_PASSWORD"), ("bootstrap_operator", "APPLIANCE_FIRST_OPERATOR_PASSWORD")):
        if operation != "backup" and product.get(flag) is True:
            require(bool(os.environ.get(env_name)), f"Export {env_name} through your protected local environment before deployment")
            credentials[env_name] = os.environ[env_name]
    write_json(secrets_dir / "environment.json", credentials)
    write_json(job / "install.json", install)
    write_json(job / "build.json", build)
    write_json(job / "job.json", {"schema_version": 1, "receipt": receipt, "manifest": manifest,
                                  "node_fingerprints": fingerprints, "operation": operation,
                                  "backup_staging_min_free_gib": deployment.get("backup_staging_min_free_gib", 0)})
    capsule = staging / "job.tar"
    run(["tar", "-cf", capsule, "-C", job, "."])
    capsule.chmod(0o600)
    return capsule


def collect_private_results(ssh_file, remote, local):
    for directory in ("metadata", "logs"):
        # Only transfer runner-generated evidence over SSH. No secret capsule,
        # recovery keys or private credentials go into the public report store.
        run(["scp", "-q", "-r", "-F", ssh_file, f"zon-runner:{remote}/run/{directory}", local])


def acknowledge_cutover(api, receipt, connection, remote, result_root, key_dir, change,
                        local_verifier, metadata_path, prepared):
    copy = result_root / "cutover-set"
    copy.mkdir(mode=0o700)
    key = key_dir / f"{change}-cutover.key"
    require(not key.exists(), "Original cutover recovery key path already exists")
    journal = result_root / "cutover-journal.json"
    marker = result_root / "cutover-ready.json"
    downloads = {
        "cutover/ready.json": marker, "run/metadata/clean-reinstall-recovery.json": journal,
        "run/recovery-key/recovery.key": key,
        "run/recovery-set/manifest.json": copy / "manifest.json",
        "run/recovery-set/recovery.tar.zon": copy / "recovery.tar.zon",
    }
    for path, destination in downloads.items():
        run(["scp", "-q", "-F", connection, f"zon-runner:{remote}/{path}", destination])
        destination.chmod(0o600)
    descriptor = cutover_descriptor(copy, key, journal)
    require(descriptor == json.loads(marker.read_text()), "Cutover changed while copying the fenced checkpoint")
    verified = json.loads(run([local_verifier, "verify-recovery-set", "--output", "json", "--recovery-set", copy,
                               "--configuration-archive-key-file", key, "--recovery-metadata-archive", metadata_path],
                              stdout=subprocess.PIPE, text=True).stdout)["data"]
    require(verified["recoverySetId"] == descriptor["set_id"] and verified["releaseId"] == prepared["installed_release_id"] and
            verified["clusterId"] == prepared["installed_cluster_id"], "Cutover checkpoint is for a different signed source or cluster")
    prefix = f"clusters/{receipt['cluster_id']}/cutover/{change}"
    objects = {file.name: api.put_immutable(receipt["backup_bucket"], f"{prefix}/{file.name}", file, receipt["account_id"])
               for file in [*copy.iterdir(), journal, metadata_path]}
    acknowledgement = {"checkpoint_sha256": canonical_digest(descriptor), "verified": verified, "objects": objects}
    ack_file = result_root / "cutover-acknowledged.json"
    write_json(ack_file, acknowledgement)
    api.put_immutable(receipt["backup_bucket"], f"{prefix}/checkpoint.json", ack_file, receipt["account_id"])
    run(["scp", "-q", "-F", connection, ack_file, f"zon-runner:{remote}/cutover/acknowledged.json.upload"])
    run(["ssh", "-F", connection, "zon-runner", f"mv {remote}/cutover/acknowledged.json.upload {remote}/cutover/acknowledged.json"])
    print("Exact fenced cutover recovery set and journal independently verified and retained off the runner", flush=True)


def apply_worker(connection, worker, operation, checkpoint):
    if operation != "reinstall_preserve":
        run(["ssh", "-F", connection, "zon-runner", f"{worker} apply"])
        return
    process = subprocess.Popen(["ssh", "-F", str(connection), "zon-runner", f"{worker} apply"])
    acknowledged = False
    try:
        while process.poll() is None:
            if not acknowledged:
                ready = subprocess.run(["ssh", "-F", str(connection), "zon-runner", f"test -f {checkpoint['remote']}/cutover/ready.json"],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
                if ready.returncode == 0:
                    acknowledge_cutover(**checkpoint)
                    acknowledged = True
            time.sleep(3)
        require(process.returncode == 0 and acknowledged, "Recovery-backed private reinstall failed or lacks an external cutover checkpoint")
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=10)


def deploy(args, inputs):
    config, aws, regional, cluster, dep, build, build_run, descriptor, metadata = inputs
    install = load_config(args.install_config)
    change, operation = validate_deployment(args, dep, cluster, descriptor, install)
    receipt = json.loads(Path(dep["receipt_file"]).expanduser().read_text())
    api = AWS(regional["region"])
    api.verify_account(regional["account_id"])
    validate_live_inventory(api, regional, cluster, receipt)
    workspace = Path(os.environ.get("ZON_WS", ""))
    require(workspace.is_absolute() and (workspace / "appliance-release").resolve() == ROOT, "Set ZON_WS to the four-repository workspace")
    # The runner source kit and verifier must come from reviewed, committed
    # checkouts. The approved platform input may be an earlier signed release.
    for repo in (ROOT, workspace / "appliance-ctl"):
        require(not run(["git", "-C", repo, "status", "--porcelain"], stdout=subprocess.PIPE).stdout.strip(), f"Commit and review source changes in {repo.name} before private deployment")
    if args.verify_local:
        run(["make", "verify-api"], cwd=ROOT)
    runner_key = private_file(dep["runner_identity_file"])
    private_file(dep["node_identity_file"])
    key_dir = recovery_key_directory(dep, regional["account_id"], cluster["name"]) if operation != "fresh" else None
    result_root = Path.home() / ".run/zon-aws-jobs" / regional["account_id"] / cluster["name"] / change
    result_root.mkdir(mode=0o700, parents=True, exist_ok=False)
    if operation != "fresh":
        minimum = dep.get("backup_staging_min_free_gib", 0)
        require(type(minimum) is int and minimum >= 0 and shutil.disk_usage(result_root).free >= minimum * 1024**3,
                "Insufficient protected workstation recovery staging capacity")
    request = {"change_id": change, "cluster_id": cluster["name"], "operation": operation, "release_id": descriptor["release_id"],
               "export_sha256": canonical_digest(descriptor), "started_at": dt.datetime.now(dt.timezone.utc).isoformat()}
    write_json(result_root / "request.json", request)
    prefix = f"clusters/{cluster['name']}"
    report_bucket, account = receipt["report_bucket"], receipt["account_id"]
    # A change ID is consumable once. A separate conditional lease serializes
    # different change IDs for the same cluster across all workstations.
    api.put_immutable(report_bucket, f"{prefix}/jobs/{change}/request.json", result_root / "request.json", account)
    lease = api.put_immutable(report_bucket, f"{prefix}/leases/active.json", result_root / "request.json", account)
    write_json(result_root / "lease.json", lease)
    runner = None
    worker_started = False
    try:
        if operation == "backup":
            manifest = existing_publication(api, receipt, cluster["name"], dep["backup_source_change_id"], descriptor, result_root)
            print("Backup reuses the original signed S3 publication and exact object versions", flush=True)
        else:
            export = build_run / "artifacts/export"
            versions = {}
            for name, info in descriptor["files"].items():
                versions[name] = api.put_immutable(receipt["release_bucket"], f"{prefix}/releases/{change}/{name}", export / name, account, info["sha256"])
            manifest = {"descriptor": descriptor, "versions": versions}
            write_json(result_root / "published-export.json", manifest)
            api.put_immutable(receipt["release_bucket"], f"{prefix}/releases/{change}/publication.json", result_root / "published-export.json", account)
            print("Approved signed export published with exact S3 object versions", flush=True)
        node_fingerprints = {slot: trusted_fingerprints(api, node["instance_id"], dep.get("node_host_fingerprints", {}).get(slot)) for slot, node in receipt["nodes"].items()}
        all_fingerprints = [item for entries in node_fingerprints.values() for item in entries]
        require(len(all_fingerprints) == len(set(all_fingerprints)), "EC2 node host keys must be unique")
        tag_spec = json.dumps([{"ResourceType": "instance", "Tags": [{"Key": "ZonChange", "Value": change}]}])
        launched = api.json("ec2", "run-instances", "--count", "1", "--client-token", canonical_digest(request)[:64],
                            "--launch-template", f"LaunchTemplateId={receipt['runner_template_id']},Version={receipt['runner_template_version']}",
                            "--tag-specifications", tag_spec)
        runner = launched["Instances"][0]["InstanceId"]
        require(re.fullmatch(r"i-[0-9a-f]+", runner), "Invalid deployment runner instance ID")
        write_json(result_root / "runner.json", {"instance_id": runner, "change_id": change})
        print(f"Started private deployment runner for {change}", flush=True)
        api.json("ec2", "wait", "instance-running", "--instance-ids", runner)
        fingerprint = trusted_fingerprints(api, runner)
        with tempfile.TemporaryDirectory(prefix="zon-aws-job-") as temp:
            staging = Path(temp)
            connection = staging / "ssh-config"
            known_hosts = staging / "known_hosts"
            ssh_config(connection, api, receipt, runner, runner_key, known_hosts)
            for _ in range(30):
                probe = subprocess.run(["ssh", "-F", str(connection), "zon-runner", "true"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if probe.returncode == 0:
                    break
                time.sleep(4)
            else:
                raise ValueError("Cannot reach private deployment runner through EICE")
            check_host_key(known_hosts, runner, fingerprint)
            # Pin all subsequent transfers to the independently verified EC2
            # host key. The first SSH round-trip carried no protected inputs.
            connection.write_text(connection.read_text().replace("StrictHostKeyChecking accept-new", "StrictHostKeyChecking yes"))
            capsule = stage_job_capsule(workspace, staging, install, build, dep, manifest, receipt, node_fingerprints, operation)
            remote = f"/home/ubuntu/zon-job-{change}"
            run(["ssh", "-F", connection, "zon-runner", f"umask 077; mkdir {remote}"])
            run(["scp", "-q", "-F", connection, capsule, f"zon-runner:{remote}/job.tar"])
            worker = f"cd {remote} && python3 workspace/appliance-release/scripts/aws-private-worker.py"
            worker_started = True
            run(["ssh", "-F", connection, "zon-runner", f"cd {remote} && tar -xf job.tar && rm job.tar && python3 workspace/appliance-release/scripts/aws-private-worker.py prepare"])
            # The preparation phase is provider/readiness checking and an
            # encrypted backup on an existing appliance. No workload upgrade
            # can begin before the off-host backup gate succeeds.
            prepared = result_root / "prepared.json"
            run(["scp", "-q", "-F", connection, f"zon-runner:{remote}/prepared.json", prepared])
            prepared_data = json.loads(prepared.read_text())
            require(prepared_data["export_sha256"] == canonical_digest(descriptor) and prepared_data["operation"] == operation, "Worker preparation evidence mismatch")
            approval = {"operation": operation, "export_sha256": canonical_digest(descriptor)}
            if operation != "fresh":
                recovery = result_root / "recovery-set"
                recovery.mkdir(mode=0o700)
                key_path = key_dir / f"{change}.key"
                require(not key_path.exists(), "Recovery key path already exists")
                for name in ("manifest.json", "recovery.tar.zon"):
                    run(["scp", "-q", "-F", connection, f"zon-runner:{remote}/recovery-set/{name}", recovery / name])
                metadata_path = result_root / "recovery-metadata.tar.zst"
                run(["scp", "-q", "-F", connection, f"zon-runner:{remote}/recovery-metadata.tar.zst", metadata_path])
                metadata_path.chmod(0o600)
                run(["scp", "-q", "-F", connection, f"zon-runner:{remote}/protected/recovery.key", key_path])
                key_path.chmod(0o600)
                for file in recovery.iterdir():
                    file.chmod(0o600)
                local_verifier = staging / "zonctl-local"
                build_verifier(workspace, local_verifier)
                verified = run([local_verifier, "verify-recovery-set", "--output", "json", "--recovery-set", recovery,
                                "--configuration-archive-key-file", key_path, "--recovery-metadata-archive", metadata_path], stdout=subprocess.PIPE, text=True)
                verified_data = json.loads(verified.stdout)["data"]
                require(key_path.stat().st_size == 32, "Verified recovery key is not the expected 32-byte key")
                recovery_key_sha256 = digest(key_path)
                require(verified_data["releaseId"] == prepared_data["installed_release_id"] and verified_data["clusterId"] == prepared_data["installed_cluster_id"], "Recovery set does not match the original installed cluster and release")
                recovery_files = [*recovery.iterdir(), metadata_path]
                require({file.name: digest(file) for file in recovery_files} == prepared_data["backup_checksums"], "Off-host backup copy differs from the verified source checkpoint")
                versions = {file.name: api.put_immutable(receipt["backup_bucket"], f"{prefix}/recovery/{change}/{file.name}", file, account) for file in recovery_files}
                approval["recovery"] = {"verified": verified_data, "objects": versions}
                write_json(result_root / "recovery-verified.json", approval["recovery"])
                print("Original encrypted recovery set independently verified and stored off-cluster; key held separately", flush=True)
            approval_file = staging / "apply-approval.json"
            write_json(approval_file, approval)
            run(["scp", "-q", "-F", connection, approval_file, f"zon-runner:{remote}/apply-approval.json"])
            checkpoint = None
            if operation == "reinstall_preserve":
                checkpoint = dict(api=api, receipt=receipt, connection=connection, remote=remote,
                                  result_root=result_root, key_dir=key_dir, change=change, local_verifier=local_verifier,
                                  metadata_path=metadata_path, prepared=prepared_data)
            if operation == "backup":
                apply_worker(connection, worker, operation, checkpoint)
                run(["scp", "-q", "-F", connection, f"zon-runner:{remote}/backup-finished.json", result_root / "backup-finished.json"])
                completed = json.loads((result_root / "backup-finished.json").read_text())
                require(completed["status"] == "passed" and completed["recovery"] == approval["recovery"]["verified"], "Backup completion evidence differs from independent verification")
            else:
                try:
                    apply_worker(connection, worker, operation, checkpoint)
                finally:
                    collect_private_results(connection, remote, result_root)
            # The AWS private worker does not bypass the external API gate.
            if operation != "backup":
                public_install = result_root / "public-install.json"
                public_config = load_config(args.install_config)
                public_config["client_verification"]["strict_tls"] = True
                # Only client verification settings and non-secret product identity
                # are used here; no runner private address is passed to the probe.
                write_json(public_install, public_config)
                journal = result_root / "metadata/stages-aws-observer.jsonl"
                stage_tool = RELEASE_SCRIPTS / "release_stage.py"
                observe = run([sys.executable, stage_tool, journal, "begin", "clientVerify", "public DNS and strict TLS through Cloudflare and ALB"],
                              stdout=subprocess.PIPE, text=True).stdout.strip()
                run(["bash", RELEASE_SCRIPTS / "verify-client-access.sh", "--install-config", public_install,
                     "--run-dir", result_root, "--appliance-profile", "application-core"])
                run([sys.executable, stage_tool, journal, "finish", observe, "0"])
            for _ in range(36):
                target_health = api.json("elbv2", "describe-target-health", "--target-group-arn", receipt["target_group_arn"])["TargetHealthDescriptions"]
                if {target["Target"]["Id"] for target in target_health} == {node["instance_id"] for node in receipt["nodes"].values()} and all(target["TargetHealth"]["State"] == "healthy" for target in target_health):
                    break
                time.sleep(5)
            else:
                raise ValueError("All three ALB targets must be healthy before completing deployment")
            write_json(result_root / "target-health.json", target_health)
            if operation == "backup":
                public = run(["curl", "--proto", "=https", "--fail", "--silent", "--show-error", "--max-time", "10",
                              "--output", "/dev/null", "--write-out", "%{http_code}", f"https://{cluster['app_hostname']}/"], stdout=subprocess.PIPE, text=True)
                require(public.stdout == "200", "Public HTTPS did not recover after the backup writer fence")
                (result_root / "release-report.md").write_text("# Verified portable backup\n\n"
                    f"Recovery set `{approval['recovery']['verified']['recoverySetId']}` was independently authenticated, stored in immutable S3 versions, and the shared writer fence was released. All three ALB targets and public HTTPS are healthy.\n")
            else:
                run([sys.executable, RELEASE_SCRIPTS / "summarize-release-run.py", "--run-dir", result_root, "--exit-code", "0"])
                report = json.loads((result_root / "metadata/release-report.json").read_text())
                require(report["overallStatus"] == "passed" and report["steps"]["clientVerify"]["status"] == "passed",
                        "Release report did not confirm successful installed and public client verification")
            run(["ssh", "-F", connection, "zon-runner", f"cd {remote} && rm -rf -- protected"])
        api.json("ec2", "terminate-instances", "--instance-ids", runner)
        api.json("ec2", "wait", "instance-terminated", "--instance-ids", runner)
        result = {**request, "status": "passed", "runner": runner, "runner_terminated": True,
                  "finished_at": dt.datetime.now(dt.timezone.utc).isoformat()}
        if operation != "fresh":
            result["recovery"] = approval["recovery"]
        if operation == "backup":
            # The key is randomly generated with 256 bits of entropy. A
            # digest lets independent monitoring detect key substitution
            # without uploading the key or exposing its bytes.
            result["recovery_key_sha256"] = recovery_key_sha256
            result["source_publication"] = json.loads((result_root / "source-publication.json").read_text())
        write_json(result_root / "result.json", result)
        for name in ("result.json", "release-report.md"):
            api.put_immutable(report_bucket, f"{prefix}/jobs/{change}/{name}", result_root / name, account)
        api.delete_owned_lease(report_bucket, lease, account)
        print(f"OK AWS deployment {change}. Evidence: {result_root}")
    except BaseException:
        # A job may be interrupted after a cluster mutation. Never auto-retry,
        # release its lease, or terminate a possibly active private worker.
        if runner and not worker_started:
            try:
                api.json("ec2", "terminate-instances", "--instance-ids", runner)
            except Exception:
                pass
        write_json(result_root / "result.json", {**request, "status": "failed", "runner": runner,
                                                  "worker_may_have_mutated": worker_started, "lease_retained": True})
        try:
            api.put_immutable(report_bucket, f"{prefix}/jobs/{change}/failure.json", result_root / "result.json", account)
        except Exception:
            pass
        print(f"AWS deployment stopped. Lease retained for reviewed recovery. Evidence: {result_root}", file=sys.stderr)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("inspect-export", "deploy"))
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--build-publish-config", required=True, type=Path)
    parser.add_argument("--install-config", type=Path)
    parser.add_argument("--verify-local", action="store_true")
    parser.add_argument("--force-application-refresh", action="store_true")
    parser.add_argument("--clean-reinstall-preserve-data", action="store_true")
    parser.add_argument("--clean-reinstall-discard-data", action="store_true")
    args = parser.parse_args()
    inputs = deployment_inputs(args)
    if args.action == "inspect-export":
        descriptor = inputs[-2]
        print(json.dumps({"approved_release_id": descriptor["release_id"], "approved_export_sha256": canonical_digest(descriptor)}, indent=2))
        return
    require(args.install_config is not None, "deploy requires the existing install role config")
    deploy(args, inputs)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"aws-private-release: {error}")
