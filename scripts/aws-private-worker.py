#!/usr/bin/env python3
"""Private runner half of an approved AWS release job. No build-host access."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from aws_private import (AWS, PACKS, RELEASE_SCRIPTS, canonical_digest, check_host_key,
                         digest, export_descriptor, require, run, write_json)


def verify_signed_packs(job, export, descriptor):
    version = descriptor["release_version"]
    for pack in PACKS:
        # Check the approved immutable ciphertext before extraction. Use the
        # pinned, locally built verifier rather than executing a bundle binary.
        archive = export / f"appliance-{version}-{pack}-amd64.tar.gz"
        with tempfile.TemporaryDirectory(prefix="signed-pack-", dir=job) as temp:
            with tarfile.open(archive, "r:gz") as stream:
                stream.extractall(temp, filter="data")
            bundle = Path(temp) / f"appliance-{version}-{pack}"
            result = run([job / "zonctl-verify", "verify-bundle", "--output", "json", "--bundle-dir", bundle,
                          "--public-key", export / "release-signing.pub"], stdout=subprocess.PIPE, text=True)
            verified = json.loads(result.stdout)
            require(verified["status"] == "succeeded" and verified["data"]["releaseId"] == descriptor["release_id"] and
                    verified["data"]["bundleVersion"] == version, f"Invalid signed pack {pack}")
            signed_manifest = json.loads((bundle / "release-manifest.json").read_text())
            require(signed_manifest["hostBaseline"]["arch"] == "amd64", f"Incorrect signed architecture for {pack}")


def stage_export(job, manifest, receipt):
    descriptor = manifest["descriptor"]
    export = job / "run/artifacts/export"
    export.mkdir(mode=0o700, parents=True)
    api = AWS(receipt["region"])
    require(set(manifest["versions"]) == set(descriptor["files"]), "Partial or unexpected versioned export")
    for name, entry in manifest["versions"].items():
        require(Path(name).name == name and name != "." and name != ".." and
                entry["key"].startswith(f"clusters/{receipt['cluster_id']}/releases/") and entry["key"].endswith("/" + name) and
                all(entry[k] == descriptor["files"][name][k] for k in ("sha256", "size")), "S3 object descriptor is inconsistent with approval")
        api.get_versioned(receipt["release_bucket"], entry, export / name, receipt["account_id"])
    require(export_descriptor(export, descriptor["release_version"], descriptor["trusted_key_sha256"]) == descriptor, "Staged export differs from approval")
    verify_signed_packs(job, export, descriptor)
    metadata = json.loads((export / "build-publish.json").read_text())
    metadata["artifactChecksums"] = [{"path": name, "digest": entry["sha256"]} for name, entry in descriptor["files"].items()
                                     if name not in ("build-publish.json", "sha256sum.txt")]
    write_json(job / "run/metadata/build-publish.json", metadata)


def ssh_setup(job, receipt, fingerprints):
    known = job / "node-known-hosts"
    config = job / "node-ssh-config"
    for slot, node in receipt["nodes"].items():
        require(re.fullmatch(r"[a-z][a-z0-9-]{0,19}", slot), "Invalid private node slot")
        require(re.fullmatch(r"i-[0-9a-f]+", node["instance_id"]), "Invalid node instance ID")
        require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){3}", node["private_ip"]), "Invalid private node IPv4 address")
    lines = ["Host *", f'    IdentityFile "{job / "protected/node-key"}"', "    User ubuntu", "    IdentitiesOnly yes",
             f'    UserKnownHostsFile "{known}"', "    GlobalKnownHostsFile /dev/null", "    HashKnownHosts no",
             "    StrictHostKeyChecking accept-new", "    BatchMode yes", "    ConnectTimeout 10", "    ServerAliveInterval 30"]
    for slot, node in receipt["nodes"].items():
        lines.extend([f"Host zon-{slot}", f"    HostName {node['private_ip']}", f"    HostKeyAlias {node['instance_id']}"])
    # OpenSSH uses the first value for each parameter. Put per-host settings
    # ahead of the common defaults to avoid accidentally shadowing an alias.
    split = lines.index(f"Host zon-{next(iter(receipt['nodes']))}")
    config.write_text("\n".join(lines[split:] + lines[:split]) + "\n")
    config.chmod(0o600)
    for slot, node in receipt["nodes"].items():
        run(["ssh", "-F", config, f"zon-{slot}", "true"])
        check_host_key(known, node["instance_id"], fingerprints[slot])
    config.write_text(config.read_text().replace("StrictHostKeyChecking accept-new", "StrictHostKeyChecking yes"))
    wrappers = job / "bin"
    wrappers.mkdir(mode=0o700, exist_ok=True)
    for executable in ("ssh", "scp"):
        wrapper = wrappers / executable
        wrapper.write_text(f"#!/usr/bin/env bash\nexec /usr/bin/{executable} -F {shlex.quote(str(config))} \"$@\"\n")
        wrapper.chmod(0o700)


def remote(job, slot, command, **kwargs):
    return run(["ssh", "-F", job / "node-ssh-config", f"zon-{slot}", command], **kwargs)


INSPECT_NODE = '''import json, pathlib, subprocess, urllib.request
url = "http://169.254.169.254/latest/"
token = urllib.request.urlopen(urllib.request.Request(url+"api/token",method="PUT",headers={"X-aws-ec2-metadata-token-ttl-seconds":"60"}),timeout=3).read().decode()
def get(key):
    return urllib.request.urlopen(urllib.request.Request(url+"meta-data/"+key,headers={"X-aws-ec2-metadata-token":token}),timeout=3).read().decode()
root=pathlib.Path("/var/lib/zon/state")
def load(name):
    p=root/name
    return json.loads(p.read_bytes()) if p.is_file() else {}
installed=load("installed-state.json"); bootstrap=load("cluster-bootstrap-state.json")
current={}
if bootstrap.get("nodeUID"):
    node=json.loads(subprocess.check_output(["k3s","kubectl","--kubeconfig","/etc/rancher/k3s/k3s.yaml","--server=https://127.0.0.1:6443","--request-timeout=5s","get","node",bootstrap["localNode"],"-o","json"],timeout=10))
    current={"uid":node["metadata"]["uid"],"addresses":[entry["address"] for entry in node["status"].get("addresses",[]) if entry["type"]=="InternalIP"]}
print(json.dumps({"instance_id":get("instance-id"),"private_ip":get("local-ipv4"),"volumes":pathlib.Path("/etc/zon/aws/volume-ids").read_text().splitlines(),
 "version":installed.get("installedVersion",""),"release_id":installed.get("installedReleaseId",""),"cluster":installed.get("cluster",{}),
 "metadata_version":installed.get("components",{}).get("metadataVersion",""),"metadata_digest":installed.get("components",{}).get("metadataDigest",""),
 "local_node":bootstrap.get("localNode",""),"node_uid":bootstrap.get("nodeUID",""),"observed_node":current,
 "staged_cluster_id":bootstrap.get("clusterId",""),"inventory_fingerprint":bootstrap.get("inventoryFingerprint",""),
 "phase":bootstrap.get("phase",""),"k3s":pathlib.Path("/usr/local/bin/k3s").is_file(),"pending":any((root/name).exists() for name in ["ha-backup.json","ha-restore.json","ha-migration.json","portable-cutover.json"]) or pathlib.Path("/var/lib/zon/recovery/clean-reinstall-pending.json").exists()}))
'''


def preflight(job, receipt, operation, descriptor):
    states = {}
    for slot, member in receipt["nodes"].items():
        command = "sudo -n /usr/local/sbin/zon-aws-disks verify && sudo -n python3 -c " + shlex.quote(INSPECT_NODE)
        state = json.loads(remote(job, slot, command, stdout=subprocess.PIPE, text=True, timeout=30).stdout)
        require(state["instance_id"] == member["instance_id"] and state["private_ip"] == member["private_ip"] and
                state["volumes"] == [member["data_volume"], member["blob_volume"]], f"Private member identity mismatch: {slot}")
        require(not state["pending"], f"Pending recovery operation on {slot}; inspect it before deploying")
        states[slot] = state
    bootstrap = states[receipt["bootstrap_slot"]]
    if operation == "fresh":
        require(all(not state["version"] and not state["phase"] and not state["k3s"] for state in states.values()), "Fresh approval cannot modify an installed or partially staged appliance")
    else:
        require(bootstrap["release_id"] and bootstrap["phase"] == "finalized" and all(state["k3s"] for state in states.values()), "An upgrade requires a finalized installed three-node appliance")
        same_version = bootstrap["version"] == descriptor["release_version"]
        require(same_version == (operation in ("refresh", "reinstall_preserve", "backup")), "Approved operation does not match the installed and staged release versions")
        if operation in ("reinstall_preserve", "backup"):
            require(bootstrap["release_id"] == descriptor["release_id"], "Use the exact installed signed source for backup or recovery-backed reinstall")
        cluster = bootstrap["cluster"]
        membership = {node["name"]: node["nodeUID"] for node in cluster["nodes"]}
        require(len(membership) == 3 and cluster["deploymentTopology"] == "embedded-etcd-v1" and cluster["id"], "Installed cluster receipt is incomplete")
        expected_endpoints = {f"https://{member['private_ip']}:6443" for member in receipt["nodes"].values()}
        require(set(cluster["controlEndpoints"]) == expected_endpoints and
                cluster["controlEndpoint"] == f"https://{receipt['nodes'][receipt['bootstrap_slot']]['private_ip']}:6443" and
                cluster["controlPlaneNode"] == bootstrap["local_node"], "Installed cluster API endpoints or bootstrap differ from the approved inventory")
        nodes = []
        for slot, state in states.items():
            observed = state["observed_node"]
            require(state["staged_cluster_id"] == cluster["id"] and state["node_uid"] and
                    membership.get(state["local_node"]) == state["node_uid"] == observed.get("uid") and
                    state["private_ip"] in observed.get("addresses", []), f"Enrolled Kubernetes identity differs for {slot}")
            nodes.append({"name": state["local_node"], "address": state["private_ip"]})
        require(len({node["name"] for node in nodes}) == 3, "Duplicate enrolled server names")
        inventory = {"topology": "embedded-etcd-v1", "bootstrapNode": cluster["controlPlaneNode"], "nodes": sorted(nodes, key=lambda node: node["name"])}
        # The Go inventory fingerprint uses struct field order and compact JSON.
        fingerprint = "sha256:" + hashlib.sha256(json.dumps(inventory, separators=(",", ":")).encode()).hexdigest()
        require(all(state["inventory_fingerprint"] == fingerprint for state in states.values()), "Enrolled inventory fingerprint differs from verified private member identities")
        bootstrap["verified_inventory"] = inventory
    return bootstrap


def backup(job, receipt, installed, minimum_free_gib=0):
    """Capture a no-reset recovery point and copy its encrypted bytes off-node."""
    slot = receipt["bootstrap_slot"]
    require(type(minimum_free_gib) is int and minimum_free_gib >= 0 and shutil.disk_usage(job).free >= minimum_free_gib * 1024**3,
            "Insufficient private runner recovery staging capacity")
    free = remote(job, slot, "df -Pk /var/tmp | awk 'NR==2 {print $4}'", stdout=subprocess.PIPE, text=True).stdout.strip()
    require(free.isdigit() and int(free) * 1024 >= minimum_free_gib * 1024**3, "Insufficient protected source backup staging capacity")
    inventory = installed["verified_inventory"]
    node_dir = remote(job, slot, "umask 077; mktemp -d /var/tmp/zon-aws-backup.XXXXXXXX", stdout=subprocess.PIPE, text=True).stdout.strip()
    require(re.fullmatch(r"/var/tmp/zon-aws-backup\.[A-Za-z0-9]+", node_dir), "Invalid protected backup staging path")
    local_inventory = job / "protected/inventory.json"
    local_key = job / "protected/recovery.key"
    write_json(local_inventory, inventory)
    local_key.write_bytes(secrets.token_bytes(32))
    local_key.chmod(0o600)
    for file in (local_inventory, local_key):
        run(["scp", "-q", "-F", job / "node-ssh-config", file, f"zon-{slot}:{node_dir}/{file.name}"])
    command = shlex.join(["sudo", "-n", "zonctl", "backup", "--output", "json", "--node-name", inventory["bootstrapNode"],
                          "--cluster-inventory", f"{node_dir}/inventory.json", "--recovery-set", f"{node_dir}/recovery-set",
                          "--portable-recovery", "--configuration-archive-key-file", f"{node_dir}/recovery.key"])
    result = json.loads(remote(job, slot, command, stdout=subprocess.PIPE, text=True).stdout)
    require(result.get("status") == "succeeded", "Source portable backup failed")
    archive = job / "encrypted-recovery.tar"
    with archive.open("wb") as output:
        remote(job, slot, shlex.join(["sudo", "-n", "tar", "-cf", "-", "-C", f"{node_dir}/recovery-set", "manifest.json", "recovery.tar.zon"]), stdout=output)
    recovery = job / "recovery-set"
    recovery.mkdir(mode=0o700)
    with tarfile.open(archive) as stream:
        members = stream.getmembers()
        require({member.name for member in members} == {"manifest.json", "recovery.tar.zon"} and len(members) == 2 and all(member.isfile() for member in members), "Invalid recovery copy")
        stream.extractall(recovery, filter="data")
    archive.unlink()
    for file in recovery.iterdir():
        file.chmod(0o600)
    version = installed["metadata_version"]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", version), "Invalid source metadata version")
    metadata = job / "recovery-metadata.tar.zst"
    with metadata.open("wb") as output:
        remote(job, slot, shlex.join(["sudo", "-n", "cat", f"/var/lib/zon/state/metadata-bundles/appliance-metadata-bundle-{version}.tar.zst"]), stdout=output)
    require(digest(metadata) == installed["metadata_digest"].removeprefix("sha256:"), "Original installed metadata archive digest mismatch")
    metadata.chmod(0o600)
    # Keep the protected source copy until the devhost independently verifies
    # the bytes and records off-cluster retention. This state stays on failure.
    return node_dir


def prepare(job, settings):
    receipt, manifest, operation = settings["receipt"], settings["manifest"], settings["operation"]
    stage_export(job, manifest, receipt)
    ssh_setup(job, receipt, settings["node_fingerprints"])
    installed = preflight(job, receipt, operation, manifest["descriptor"])
    prepared = {"export_sha256": canonical_digest(manifest["descriptor"]), "operation": operation,
                "installed_release_id": installed["release_id"], "installed_cluster_id": installed["cluster"].get("id", "")}
    if operation != "fresh":
        prepared["backup_remote_directory"] = backup(job, receipt, installed, settings.get("backup_staging_min_free_gib", 0))
        prepared["backup_checksums"] = {file.name: digest(file) for file in (job / "recovery-set").iterdir()}
        prepared["backup_checksums"]["recovery-metadata.tar.zst"] = digest(job / "recovery-metadata.tar.zst")
    write_json(job / "prepared.json", prepared)


def apply(job, settings):
    receipt, manifest, operation = settings["receipt"], settings["manifest"], settings["operation"]
    prepared = json.loads((job / "prepared.json").read_text())
    approval = json.loads((job / "apply-approval.json").read_text())
    require(prepared["operation"] == approval["operation"] == operation and
            prepared["export_sha256"] == approval["export_sha256"] == canonical_digest(manifest["descriptor"]), "Operation or export approval changed")
    if operation != "fresh":
        recovery = approval["recovery"]
        require(recovery["verified"]["releaseId"] == prepared["installed_release_id"] and recovery["verified"]["clusterId"] == prepared["installed_cluster_id"] and
                {name: entry["sha256"] for name, entry in recovery["objects"].items()} == prepared["backup_checksums"] and
                all(entry["version_id"] not in (None, "", "null") for entry in recovery["objects"].values()), "An independently verified off-cluster recovery set is required before upgrade or refresh")
    current = preflight(job, receipt, operation, manifest["descriptor"])
    require(current["release_id"] == prepared["installed_release_id"] and current["cluster"].get("id", "") == prepared["installed_cluster_id"], "Installed source changed after deployment approval")
    # This local marker and the durable controller lease prevent mutation replay
    # even if the worker command is invoked independently a second time.
    fd = os.open(job / "apply-started", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)
    if operation == "backup":
        # The ordinary backup resumed its recorded writer fence before
        # returning. Check this through the installed CLI before removing
        # protected staging. No installer or workload upgrade is invoked.
        for _ in range(30):
            status = subprocess.run(["ssh", "-F", str(job / "node-ssh-config"), f"zon-{receipt['bootstrap_slot']}",
                                     "sudo -n zonctl status --output json"], capture_output=True, text=True, timeout=30)
            if status.returncode == 0:
                data = json.loads(status.stdout)["data"]
                fences = [entry for entry in data.get("componentHealth", []) if entry["name"] == "backup-writer-fence"]
                if len(fences) == 1 and fences[0]["healthy"]:
                    break
            time.sleep(4)
        else:
            raise ValueError("Backup completed but the installed shared writer fence and health could not be verified")
        cleanup_backup(job, receipt, prepared)
        write_json(job / "backup-finished.json", {"status": "passed", "source_release_id": current["release_id"],
                                                     "cluster_id": current["cluster"]["id"], "recovery": approval["recovery"]["verified"]})
        return
    order = [receipt["bootstrap_slot"], *sorted(set(receipt["nodes"]) - {receipt["bootstrap_slot"]})]
    config = {"target_host": {"mode": "aws_worker", "alias": ",".join(f"zon-{slot}" for slot in order)},
              "report": {"final_ok": False}}
    write_json(job / "devhost.json", config)
    install = json.loads((job / "install.json").read_text())
    for field in ("tls_cert_file", "tls_key_file", "channel_integration_runtime_file"):
        if install["install"].get(field):
            install["install"][field] = str(job / install["install"][field])
    write_json(job / "worker-install.json", install)
    env = {**os.environ, **json.loads((job / "protected/environment.json").read_text()),
           "ZON_WS": str(job / "workspace"), "ZON_AWS_PRIVATE_WORKER": "1", "RELEASE_REUSE_BUILD_RUN_DIR": str(job / "run"),
           "PATH": f"{job / 'bin'}:{os.environ['PATH']}",
           # Ubuntu EC2 SSH accounts are confirmed to have sudo -n access. The
           # existing runner expects a nonempty sudo input, not a real password.
           "APPLIANCE_TARGET_SUDO_PASSWORD": "NOPASSWD"}
    args = ["bash", RELEASE_SCRIPTS / "run-release-from-devhost.sh", "--config", job / "devhost.json",
            "--build-publish-config", job / "build.json", "--install-config", job / "worker-install.json"]
    if operation == "refresh":
        args.append("--force-application-refresh")
    if operation == "reinstall_preserve":
        coordination = job / "cutover"
        coordination.mkdir(mode=0o700)
        env["ZON_AWS_CUTOVER_COORDINATION"] = str(coordination)
        args.append("--clean-reinstall-preserve-data")
    run(args, env=env, cwd=job / "workspace/appliance-release")
    if operation != "fresh":
        cleanup_backup(job, receipt, prepared)


def cleanup_backup(job, receipt, prepared):
    node_dir = prepared["backup_remote_directory"]
    require(re.fullmatch(r"/var/tmp/zon-aws-backup\.[A-Za-z0-9]+", node_dir), "Invalid backup staging path")
    remote(job, receipt["bootstrap_slot"], shlex.join(["sudo", "-n", "rm", "-rf", "--", node_dir]))
    shutil.rmtree(job / "recovery-set")


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "apply"))
    args = parser.parse_args()
    job = Path.cwd()
    settings = json.loads((job / "job.json").read_text())
    require(settings["schema_version"] == 1, "Unsupported worker job schema")
    if args.action == "prepare":
        prepare(job, settings)
    else:
        apply(job, settings)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"aws-private-worker: {error}")
