"""Shared configuration, receipts and process helpers for private AWS deployment."""

import base64
import hashlib
import ipaddress
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RELEASE_SCRIPTS = ROOT / ".agents/skills/release/scripts"
sys.path.insert(0, str(RELEASE_SCRIPTS))
from config_query import load_config  # reuse the existing YAML/JSON role reader


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with Path(path).open("rb") as stream:
        sha = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def canonical_digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def write_json(path, data):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as stream:
        json.dump(data, stream, indent=2, sort_keys=True)
        stream.write("\n")
    os.replace(temporary, path)


def identifier(value, description):
    require(isinstance(value, str) and re.fullmatch(r"[a-z][a-z0-9-]{0,19}", value), f"Invalid {description}")
    return value


def load_aws_config(path):
    config = load_config(Path(path))
    target = config.get("target_host", {})
    require(target.get("mode") == "aws_private", "target_host.mode must be aws_private")
    aws = config["aws"]
    region = aws["regional"]
    account = region["account_id"]
    require(isinstance(account, str) and re.fullmatch(r"[0-9]{12}", account), "Quote the 12-digit AWS account ID")
    require(region["region"] == "ap-south-1", "Initial private deployment supports Mumbai (ap-south-1)")
    identifier(region["name"], "regional environment name")
    vpc = ipaddress.IPv4Network(region["vpc_cidr"])
    zones = region["zones"]
    require(len(zones) == 3 and all(re.fullmatch(r"aps1-az[0-9]+", az) for az in zones), "Configure three distinct Mumbai AZ IDs")
    require(region["management_az_id"] in zones, "Management AZ must be in the regional inventory")
    networks = []
    for zone in zones.values():
        for kind, limit in (("public_cidr", 27), ("private_cidr", 28)):
            subnet = ipaddress.IPv4Network(zone[kind])
            require(subnet.subnet_of(vpc) and subnet.prefixlen <= limit, f"Invalid {kind} within VPC")
            require(not any(subnet.overlaps(previous) for previous in networks), "Regional subnet CIDRs overlap")
            networks.append(subnet)
    require(len({z["ipv6_index"] for z in zones.values()}) == 3, "Public IPv6 subnet indices must be distinct")
    buckets = [region[k] for k in ("release_bucket", "report_bucket", "backup_bucket")]
    require(len(set(buckets)) == 3 and aws["state_bucket"] not in buckets, "Use separate release, report, backup and Terraform state buckets")
    cluster_id = identifier(target["cluster_id"], "cluster ID")
    clusters = aws["clusters"]
    require(cluster_id in clusters, "Selected cluster is missing from aws.clusters")
    names, priorities = set(), set()
    for name, cluster in clusters.items():
        identifier(name, "cluster ID")
        require(cluster["name"] == name, "Cluster map key and name must agree")
        require(cluster["architecture"] == "amd64", "Initial application-core qualification requires AMD64 Zonapp locks")
        slots = cluster["nodes"]
        require(len(slots) == 3 and {node["az_id"] for node in slots.values()} == set(zones), "Production needs a stable slot in each of the three regional AZs")
        require(cluster["bootstrap_slot"] in slots, "Choose the stable bootstrap member explicitly")
        for slot in slots:
            identifier(slot, "node slot")
        require(cluster["runner_az_id"] in zones, "Runner AZ must be in the regional inventory")
        hosts = cluster["hostnames"]
        require(isinstance(hosts, list) and len(set(hosts)) == len(hosts) and 1 <= len(hosts) <= 5 and cluster["app_hostname"] in hosts,
                "Specify one to five unique exact hostnames including app_hostname (use JSON lists)")
        for host in hosts:
            require(isinstance(host, str) and len(host) <= 253 and re.fullmatch(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+", host), f"Invalid exact hostname {host}")
            require(host not in names, f"Duplicate cluster hostname {host}")
            names.add(host)
        priority = cluster["listener_priority"]
        require(isinstance(priority, int) and 1 <= priority <= 50000 and priority not in priorities, "ALB listener priorities must be distinct integers from 1 to 50000")
        priorities.add(priority)
    return config, aws, region, clusters[cluster_id]


def run(args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs)


class AWS:
    def __init__(self, region):
        self.region = region

    def command(self, *args):
        return ["aws", "--region", self.region, "--no-cli-pager", "--output", "json", *args]

    def json(self, *args):
        result = run(self.command(*args), stdout=subprocess.PIPE, text=True)
        return json.loads(result.stdout) if result.stdout.strip() else {}

    def verify_account(self, account):
        require(self.json("sts", "get-caller-identity")["Account"] == account, "AWS identity does not match the configured account")

    def put_immutable(self, bucket, key, path, account, expected_digest=None):
        path = Path(path)
        checksum = digest(path)
        require(expected_digest is None or checksum == expected_digest, f"File changed after approval: {path.name}")
        require(path.stat().st_size <= 5 * 1024**3, "Single-object conditional publication requires an object no larger than 5 GiB")
        encoded = base64.b64encode(bytes.fromhex(checksum)).decode()
        result = self.json("s3api", "put-object", "--bucket", bucket, "--key", key, "--body", str(path),
                           "--expected-bucket-owner", account, "--if-none-match", "*", "--checksum-sha256", encoded,
                           "--server-side-encryption", "AES256")
        require(result.get("VersionId") not in (None, "", "null") and result.get("ChecksumSHA256") == encoded,
                "S3 must return an immutable version and the approved checksum")
        return {"key": key, "version_id": result["VersionId"], "sha256": checksum, "size": path.stat().st_size,
                "etag": result.get("ETag")}

    def get_versioned(self, bucket, entry, path, account):
        require(entry.get("version_id") not in (None, "", "null"), "S3 object version is required")
        path = Path(path)
        require(not path.exists(), "Refusing to overwrite a staged signed artifact")
        self.json("s3api", "get-object", "--bucket", bucket, "--key", entry["key"],
                  "--version-id", entry["version_id"], "--expected-bucket-owner", account, "--checksum-mode", "ENABLED", str(path))
        require(path.is_file() and path.stat().st_size == entry["size"] and digest(path) == entry["sha256"],
                f"Staged S3 object does not match approved bytes: {path.name}")

    def object_version(self, bucket, key, account, version_id=None):
        args = ["s3api", "head-object", "--bucket", bucket, "--key", key,
                "--expected-bucket-owner", account, "--checksum-mode", "ENABLED"]
        if version_id:
            args.extend(["--version-id", version_id])
        info = self.json(*args)
        version = info.get("VersionId")
        checksum = base64.b64decode(info.get("ChecksumSHA256", ""), validate=True)
        require(version not in (None, "", "null") and (version_id is None or version == version_id) and len(checksum) == 32,
                "S3 object must have a verified immutable version and SHA256")
        return {"key": key, "version_id": version, "sha256": checksum.hex(), "size": info["ContentLength"], "etag": info.get("ETag")}

    def delete_owned_lease(self, bucket, lease, account):
        require(lease.get("etag"), "Missing conditional lease ETag")
        self.json("s3api", "delete-object", "--bucket", bucket, "--key", lease["key"],
                  "--expected-bucket-owner", account, "--if-match", lease["etag"])


def console_fingerprints(output):
    if not output:
        return set()
    try:
        decoded = base64.b64decode("".join(output.split()), validate=True).decode(errors="replace")
    except (ValueError, TypeError):
        decoded = output
    block = re.search(r"BEGIN SSH HOST KEY FINGERPRINTS(.*?)END SSH HOST KEY FINGERPRINTS", decoded, re.DOTALL)
    return set(re.findall(r"SHA256:[A-Za-z0-9+/]{43}", block.group(1))) if block else set()


def check_host_key(known_hosts, alias, expected):
    require(expected, f"No independently obtained SSH host fingerprints for {alias}")
    keys = run(["ssh-keygen", "-F", alias, "-f", known_hosts], stdout=subprocess.PIPE).stdout
    fingerprints = run(["ssh-keygen", "-lf", "-", "-E", "sha256"], input=keys, stdout=subprocess.PIPE).stdout.decode()
    actual = set(re.findall(r"SHA256:[A-Za-z0-9+/]{20,}", fingerprints))
    require(actual and actual <= set(expected), f"SSH host key for {alias} does not match EC2 console evidence")


def cutover_descriptor(recovery, key, journal):
    recovery = Path(recovery)
    state = json.loads(Path(journal).read_text())
    require(state["phase"] in ("backed-up", "resetting"), "Cutover checkpoint must precede storage retirement")
    identity = {name: value for name, value in state.items() if name != "phase"}
    manifest = json.loads((recovery / "manifest.json").read_text())
    require(manifest["format"] == "zon.recovery-set/v2" and manifest["platformVersion"] == identity["releaseVersion"] and
            digest(recovery / "recovery.tar.zon") == manifest["payloadSha256"], "Invalid cutover recovery set")
    return {"schema_version": 1, "journal_identity": identity, "set_id": manifest["id"],
            "manifest_sha256": digest(recovery / "manifest.json"), "payload_sha256": manifest["payloadSha256"],
            "key_sha256": digest(key)}


PACKS = ("foundation", "app-stack", "provider-stack", "geo-stack")
EXPORT_CONTROL_FILES = ("release-index.yaml", "release-signing.pub", "sha256sum.txt", "build-publish.json")


def export_descriptor(directory, expected_version, trusted_key):
    """Bind the exact application-core export, including its build receipt."""
    directory = Path(directory)
    require(directory.is_dir() and not directory.is_symlink(), "Release export directory is missing or is a symlink")
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", expected_version), "Invalid explicit release version")
    require(re.fullmatch(r"[0-9a-f]{64}", trusted_key), "Provide an independently trusted release public key SHA256")
    names = {*EXPORT_CONTROL_FILES, *(f"appliance-{expected_version}-{pack}-amd64.tar.gz" for pack in PACKS)}
    actual = {item.name for item in directory.iterdir()}
    require(actual == names, "Private application-core export must contain the four exact signed AMD64 packs and export metadata")
    for item in directory.iterdir():
        require(item.is_file() and not item.is_symlink() and item.stat().st_size > 0, f"Unsafe or missing export file {item.name}")
        require(item.stat().st_size <= 5 * 1024**3, f"Export object exceeds the conditional S3 PutObject limit: {item.name}")
    checksums = {}
    for line in (directory / "sha256sum.txt").read_text().splitlines():
        fields = line.split()
        require(len(fields) == 2 and re.fullmatch(r"[0-9a-f]{64}", fields[0]) and fields[1] in names and fields[1] not in checksums,
                "Malformed, duplicate or unexpected signed export checksum")
        checksums[fields[1]] = fields[0]
    require(set(checksums) == names - {"sha256sum.txt", "build-publish.json"}, "Incomplete release export checksum list")
    files = {name: {"sha256": digest(directory / name), "size": (directory / name).stat().st_size} for name in sorted(names)}
    for name, checksum in checksums.items():
        require(files[name]["sha256"] == checksum, f"Checksum mismatch for {name}")
    require(files["release-signing.pub"]["sha256"] == trusted_key, "Release public key is not the configured trusted key")
    index = (directory / "release-index.yaml").read_text()
    require(re.search(rf"^version: {re.escape(expected_version)}$", index, re.MULTILINE) is not None and
            re.search(r"^architecture: amd64$", index, re.MULTILINE) is not None, "Release index version or architecture mismatch")
    require(set(re.findall(r"^\s*- id: ([a-z0-9-]+)$", index, re.MULTILINE)) == set(PACKS), "Release index must declare the four application-core packs")
    require(set(re.findall(r"^\s+filename: ([A-Za-z0-9._-]+)$", index, re.MULTILINE)) == names - set(EXPORT_CONTROL_FILES), "Release index archive declarations mismatch")
    receipt = json.loads((directory / "build-publish.json").read_text())
    require(receipt["releaseVersion"] == expected_version, "Build receipt version mismatch")
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", receipt["releaseId"]), "Invalid signed release ID")
    for revision in ("platformRevision", "uiRevision"):
        require(re.fullmatch(r"[0-9a-f]{40}", receipt[revision]), f"Invalid build receipt {revision}")
    return {"schema_version": 1, "release_version": expected_version, "release_id": receipt["releaseId"],
            "architecture": "amd64", "trusted_key_sha256": trusted_key, "files": files}


def state_location(aws, region, scope, cluster_id=None):
    prefix = aws.get("state_prefix", "zon").strip("/")
    require(re.fullmatch(r"[a-zA-Z0-9_/-]+", prefix) and ".." not in prefix, "Invalid Terraform state prefix")
    key = f"{prefix}/{region['account_id']}/{region['region']}/{region['name']}"
    return key + ("/regional.tfstate" if scope == "regional" else f"/clusters/{cluster_id}.tfstate")
