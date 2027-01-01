#!/usr/bin/env python3
"""Local-only regression tests for configuration, release staging and fail-closed gates."""

import copy
import datetime as dt
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/lib"))
from aws_private import AWS, PACKS, canonical_digest, cutover_descriptor, digest, export_descriptor, load_aws_config, load_config, write_json
from config_query import parse_simple_yaml


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


infra = load("aws_infra", ROOT / "scripts/aws-infra.py")
release = load("aws_release", ROOT / "scripts/aws-private-release.py")
worker = load("aws_worker", ROOT / "scripts/aws-private-worker.py")
health = load("aws_health", ROOT / "infra/aws/cluster/node-health.py")
cutover = load("aws_cutover", ROOT / "scripts/aws-cutover-checkpoint.py")
backup_jobs = load("aws_backup", ROOT / "scripts/aws-backup.py")
EXAMPLE = ROOT / ".agents/skills/release/references/config.aws-devhost.example.yaml"
THREE_NODE_EXAMPLE = ROOT / "configs/aws-three-node/devhost.yaml"


class PrivateAWS(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.config = load_config(EXAMPLE)

    def config_path(self):
        path = self.root / "devhost.json"
        write_json(path, self.config)
        return path

    def fixture_export(self):
        export = self.root / "release" / "artifacts/export"
        export.mkdir(parents=True)
        version = "1.2.3"
        index = "version: 1.2.3\narchitecture: amd64\npacks:\n"
        for pack in PACKS:
            name = f"appliance-{version}-{pack}-amd64.tar.gz"
            index += f"  - id: {pack}\n    filename: {name}\n"
            (export / name).write_text(pack)
        (export / "release-index.yaml").write_text(index)
        (export / "release-signing.pub").write_text("fixture-public-key")
        checksums = {name.name: digest(name) for name in export.iterdir()}
        (export / "sha256sum.txt").write_text("".join(f"{sha}  {name}\n" for name, sha in checksums.items()))
        receipt = {"releaseVersion": version, "releaseId": "fixture-release", "platformRevision": "a"*40, "uiRevision": "b"*40}
        write_json(export / "build-publish.json", receipt)
        write_json(export.parents[1] / "metadata/build-publish.json", {**receipt, "artifactChecksums": [{"path": n, "digest": v} for n, v in checksums.items()]})
        return export, version, checksums["release-signing.pub"]

    def test_separate_state_and_cluster_slot_configuration(self):
        _, _, regional, cluster = load_aws_config(self.config_path())
        self.assertEqual(set(regional["zones"]), {member["az_id"] for member in cluster["nodes"].values()})
        self.assertEqual(cluster["bootstrap_slot"], "zon-1")
        second = copy.deepcopy(cluster)
        second.update(name="second", hostnames=["app.second.example.com"], app_hostname="app.second.example.com", listener_priority=200)
        self.config["aws"]["clusters"]["second"] = second
        load_aws_config(self.config_path())
        second["hostnames"].append(cluster["app_hostname"])
        with self.assertRaisesRegex(ValueError, "Duplicate cluster hostname"):
            load_aws_config(self.config_path())

    def test_aws_yaml_roles_match_json_reader(self):
        self.assertEqual(load_aws_config(EXAMPLE), load_aws_config(self.config_path()))
        config, _, regional, cluster = load_aws_config(THREE_NODE_EXAMPLE)
        path = self.root / "mumbai.json"
        write_json(path, config)
        self.assertEqual(load_aws_config(THREE_NODE_EXAMPLE), load_aws_config(path))
        self.assertEqual(regional["account_id"], "000000000000")
        self.assertEqual(regional["additional_certificates"], [])
        self.assertEqual(regional["cloudflare_ipv4_cidrs"], [])
        self.assertEqual(len(regional["cloudflare_ipv6_cidrs"]), 7)
        self.assertIn("2400:cb00::/32", regional["cloudflare_ipv6_cidrs"])
        self.assertEqual(cluster["hostnames"], ["app-aws-qual.zonited.com", "channels-aws-qual.zonited.com"])
        result = subprocess.check_output([sys.executable, ROOT / ".agents/skills/release/scripts/config_query.py",
                                          THREE_NODE_EXAMPLE, "aws.regional.cloudflare_ipv6_cidrs"], text=True)
        self.assertEqual(json.loads(result), regional["cloudflare_ipv6_cidrs"])

    def test_yaml_scalar_lists_preserve_types_and_mapping_boundaries(self):
        document = """regional:
  account_id: "012345678901"
  additional_certificates:
    - arn:aws:acm:ap-south-1:012345678901:certificate/fixture
    - "quoted: value"
  empty: []
  literal: "[]"
  flags:
    - true
    - 3
    - "003"
  hostname: app.example.com
report:
  final_ok: true
"""
        self.assertEqual(parse_simple_yaml(document), {
            "regional": {
                "account_id": "012345678901",
                "additional_certificates": ["arn:aws:acm:ap-south-1:012345678901:certificate/fixture", "quoted: value"],
                "empty": [], "literal": "[]", "flags": [True, 3, "003"], "hostname": "app.example.com",
            },
            "report": {"final_ok": True},
        })

    def test_yaml_rejects_nested_or_mixed_list_items(self):
        for document in ("hosts:\n  - name: first\n", "hosts:\n  -\n    name: first\n",
                         "hosts:\n  - first\n  second: value\n", "hosts:\n  - first\n    - second\n",
                         "hosts:\n- first\n"):
            with self.subTest(document=document), self.assertRaises(ValueError):
                parse_simple_yaml(document)

    def test_invalid_topology_and_architecture(self):
        cluster = self.config["aws"]["clusters"]["first"]
        cluster["nodes"]["zon-3"]["az_id"] = "aps1-az2"
        with self.assertRaisesRegex(ValueError, "stable slot"):
            load_aws_config(self.config_path())
        cluster["nodes"]["zon-3"]["az_id"] = "aps1-az3"
        cluster["architecture"] = "arm64"
        with self.assertRaisesRegex(ValueError, "AMD64"):
            load_aws_config(self.config_path())

    def test_plan_rejects_destroy_and_rolling_ec2_mutations(self):
        for actions, resource_type in ((["delete", "create"], "aws_lb"), (["update"], "aws_instance"), (["update"], "aws_ebs_volume")):
            with self.subTest(actions=actions, resource_type=resource_type):
                with self.assertRaises(ValueError):
                    infra.plan_is_safe({"resource_changes": [{"address": resource_type+".example", "type": resource_type, "change": {"actions": actions}}]})
        infra.plan_is_safe({"resource_changes": [{"address": "aws_instance.example", "type": "aws_instance", "change": {"actions": ["create"]}}]})

    def test_resize_review_allows_exactly_one_size_change(self):
        before = {"id": "i-123", "instance_type": "t3.small", "private_ip": "10.0.1.10",
                  "root_block_device": [{"volume_id": "vol-123", "delete_on_termination": False}]}
        after = {**before, "instance_type": "t3.medium"}
        resize = {"address": 'aws_instance.node["zon-1"]', "type": "aws_instance",
                  "change": {"actions": ["update"], "before": before, "after": after, "after_unknown": {"root_block_device": [{}]}}}
        unchanged = {"address": 'aws_ebs_volume.blob["zon-1"]', "type": "aws_ebs_volume", "change": {"actions": ["no-op"]}}
        plan = {"resource_changes": [resize, unchanged]}
        infra.validate_resize_plan(plan, "zon-1")
        with self.assertRaises(ValueError):
            infra.plan_is_safe(plan)
        for name, modify in (
            ("second member", lambda p: p["resource_changes"].append({**resize, "address": 'aws_instance.node["zon-2"]'})),
            ("replacement", lambda p: p["resource_changes"][0]["change"].update(actions=["delete", "create"])),
            ("volume update", lambda p: p["resource_changes"][1]["change"].update(actions=["update"])),
            ("private address change", lambda p: p["resource_changes"][0]["change"]["after"].update(private_ip="10.0.1.11")),
            ("unknown root volume", lambda p: p["resource_changes"][0]["change"]["after_unknown"].update(root_block_device=[{"volume_id": True}])),
        ):
            with self.subTest(name=name):
                changed = copy.deepcopy(plan)
                modify(changed)
                with self.assertRaises(ValueError):
                    infra.validate_resize_plan(changed, "zon-1")

    def test_shared_listener_rejects_existing_conflicts(self):
        cluster = self.config["aws"]["clusters"]["first"]
        def rule(priority, values):
            return {"Priority": str(priority), "Conditions": [{"Field": "host-header", "HostHeaderConfig": {"Values": values}}]}
        current = rule(cluster["listener_priority"], cluster["hostnames"])
        other = rule(cluster["listener_priority"] + 1, ["unrelated.example.net"])
        infra.validate_listener_claim([current, other], cluster)
        for conflict in (rule(cluster["listener_priority"], ["unrelated.example.net"]),
                         rule(cluster["listener_priority"] + 1, cluster["hostnames"]),
                         rule(cluster["listener_priority"] + 1, ["*"])):
            with self.assertRaises(ValueError):
                infra.validate_listener_claim([conflict], cluster)

    def test_exact_release_export_and_corrupt_or_unexpected_files(self):
        export, version, key = self.fixture_export()
        descriptor = export_descriptor(export, version, key)
        self.assertEqual(descriptor["release_id"], "fixture-release")
        self.assertEqual(len(descriptor["files"]), 8)
        self.assertEqual(canonical_digest(descriptor), canonical_digest(export_descriptor(export, version, key)))
        with self.assertRaisesRegex(ValueError, "public key"):
            export_descriptor(export, version, "0"*64)
        (export / "extra").write_text("unexpected")
        with self.assertRaisesRegex(ValueError, "four exact"):
            export_descriptor(export, version, key)
        (export / "extra").unlink()
        (export / "appliance-1.2.3-foundation-amd64.tar.gz").write_text("corrupt")
        with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
            export_descriptor(export, version, key)

    def test_upload_and_lease_are_conditional_and_versioned(self):
        path = self.root / "file"
        path.write_bytes(b"approved release")
        import base64
        checksum = base64.b64encode(hashlib.sha256(path.read_bytes()).digest()).decode()
        with patch.object(AWS, "json", return_value={"ChecksumSHA256": checksum, "VersionId": "version-1", "ETag": '"lease"'}) as calls:
            api = AWS("ap-south-1")
            lease = api.put_immutable("bucket", "lease", path, "123456789012")
            self.assertEqual(lease["version_id"], "version-1")
            self.assertIn("--if-none-match", calls.call_args.args)
            self.assertIn("--expected-bucket-owner", calls.call_args.args)
            api.delete_owned_lease("bucket", lease, "123456789012")
            self.assertIn("--if-match", calls.call_args.args)
        with patch.object(AWS, "json", return_value={"ChecksumSHA256": checksum, "VersionId": "null"}):
            with self.assertRaisesRegex(ValueError, "immutable version"):
                AWS("ap-south-1").put_immutable("bucket", "asset", path, "123456789012")

    def test_backup_schedule_only_accepts_explicit_backup_operation(self):
        self.config["aws"]["backup_schedule"] = {"enabled": True, "max_age_hours": 24}
        deployment = self.config["aws"]["deployment"]
        deployment.update(backup_source_change_id="qualification-initial-001", recovery_key_dir=str(self.root), backup_staging_min_free_gib=10)
        with self.assertRaisesRegex(ValueError, "backup-only"):
            backup_jobs.backup_config(self.config_path())
        deployment["operation"] = "backup"
        _, _, _, _, limit = backup_jobs.backup_config(self.config_path())
        self.assertEqual(limit, 24)
        self.assertEqual(backup_jobs.scheduled_change(dt.datetime(2027, 1, 1, 12, tzinfo=dt.timezone.utc)), "backup-20270101")

    def test_backup_status_requires_exact_versions_and_separate_key(self):
        _, _, regional, cluster = load_aws_config(self.config_path())
        now = dt.datetime(2027, 1, 1, 12, tzinfo=dt.timezone.utc)
        change = "backup-20270101"
        prefix = f"clusters/{cluster['name']}"
        result_key = f"{prefix}/jobs/{change}/result.json"
        pub_key = f"{prefix}/releases/source/publication.json"
        def entry(key):
            return {"key": key, "version_id": "v1", "sha256": "a" * 64, "size": 32}
        recovery = {"verified": {"releaseId": "release-1", "clusterId": "cluster-live", "recoverySetId": "set-1"},
                    "objects": {name: entry(f"{prefix}/recovery/{change}/{name}") for name in ("manifest.json", "recovery.tar.zon", "recovery-metadata.tar.zst")}}
        result = {"change_id": change, "cluster_id": cluster["name"], "operation": "backup", "status": "passed", "runner_terminated": True,
                  "release_id": "release-1", "started_at": (now - dt.timedelta(hours=2)).isoformat(),
                  "recovery": recovery, "source_publication": entry(pub_key), "recovery_key_sha256": hashlib.sha256(b"k" * 32).hexdigest()}
        source_asset = entry(f"{prefix}/releases/source/foundation")
        publication = {"descriptor": {"release_id": "release-1", "files": {"foundation": {"size": 32, "sha256": "a" * 64}}}, "versions": {"foundation": source_asset}}
        class API:
            def json(self, *args):
                return {"Contents": [{"Key": result_key, "LastModified": now.isoformat()}]}
            def object_version(self, bucket, key, account, version_id=None):
                return entry(key)
            def get_versioned(self, bucket, obj, path, account):
                write_json(path, result if obj["key"] == result_key else publication)
        deployment = {"recovery_key_dir": str(self.root / "keys")}
        path = self.root / "keys" / regional["account_id"] / cluster["name"] / f"{change}.key"
        path.parent.mkdir(parents=True, mode=0o700)
        path.write_bytes(b"k" * 32)
        path.chmod(0o600)
        self.assertEqual(backup_jobs.monitor_backup(API(), regional, cluster, deployment, 24, now)["status"], "passed")
        with self.assertRaisesRegex(ValueError, "maximum"):
            backup_jobs.monitor_backup(API(), regional, cluster, deployment, 1, now)
        with patch.object(API, "object_version", side_effect=lambda bucket, key, account, version_id=None: {**entry(key), "sha256": "b" * 64}):
            with self.assertRaisesRegex(ValueError, "immutable version"):
                backup_jobs.monitor_backup(API(), regional, cluster, deployment, 24, now)
        path.write_bytes(b"x" * 32)
        with self.assertRaisesRegex(ValueError, "differs from the independently verified key"):
            backup_jobs.monitor_backup(API(), regional, cluster, deployment, 24, now)
        path.unlink()
        with self.assertRaisesRegex(ValueError, "recovery key"):
            backup_jobs.monitor_backup(API(), regional, cluster, deployment, 24, now)

    def test_corrupt_download_and_unpinned_object_rejected(self):
        path = self.root / "download"
        entry = {"key": "cluster/file", "version_id": "v1", "size": 4, "sha256": "0"*64}
        def downloaded(*args):
            path.write_bytes(b"bad!")
            return {}
        with patch.object(AWS, "json", side_effect=downloaded) as call:
            with self.assertRaisesRegex(ValueError, "approved bytes"):
                AWS("ap-south-1").get_versioned("bucket", entry, path, "123456789012")
            self.assertIn("--version-id", call.call_args.args)
        entry.pop("version_id")
        with self.assertRaisesRegex(ValueError, "version is required"):
            AWS("ap-south-1").get_versioned("bucket", entry, path, "123456789012")

    def test_worker_fresh_approval_cannot_replace_an_existing_appliance(self):
        receipt = {"bootstrap_slot": "zon-1", "nodes": {f"zon-{i}": {
            "instance_id": f"i-{i}", "private_ip": f"10.0.0.{i}", "data_volume": f"vol-{i}a", "blob_volume": f"vol-{i}b"} for i in range(1,4)}}
        def result(_job, slot, _command, **kwargs):
            member = receipt["nodes"][slot]
            return SimpleNamespace(stdout=json.dumps({"instance_id": member["instance_id"], "private_ip": member["private_ip"],
                "volumes": [member["data_volume"], member["blob_volume"]], "pending": False, "version": "1.0", "phase": "finalized", "k3s": True}))
        with patch.object(worker, "remote", side_effect=result):
            with self.assertRaisesRegex(ValueError, "Fresh approval cannot modify"):
                worker.preflight(self.root, receipt, "fresh", {"release_version": "1.2.3"})

    def test_worker_day_two_uses_enrolled_uid_and_live_private_address(self):
        receipt = {"bootstrap_slot": "zon-1", "nodes": {f"zon-{i}": {
            "instance_id": f"i-{i}", "private_ip": f"10.0.0.{i}",
            "data_volume": f"vol-{i}a", "blob_volume": f"vol-{i}b"} for i in range(1, 4)}}
        inventory = {"topology": "embedded-etcd-v1", "bootstrapNode": "server-1",
                     "nodes": [{"name": f"server-{i}", "address": f"10.0.0.{i}"} for i in range(1, 4)]}
        fingerprint = "sha256:" + hashlib.sha256(json.dumps(inventory, separators=(",", ":")).encode()).hexdigest()
        cluster = {"id": "cluster-id", "deploymentTopology": "embedded-etcd-v1", "controlPlaneNode": "server-1",
                   "controlEndpoint": "https://10.0.0.1:6443",
                   "controlEndpoints": [f"https://10.0.0.{i}:6443" for i in range(1, 4)],
                   "nodes": [{"name": f"server-{i}", "nodeUID": f"uid-{i}", "roles": ["server"]} for i in range(1, 4)]}
        states = {}
        for i, (slot, member) in enumerate(receipt["nodes"].items(), 1):
            states[slot] = dict(instance_id=member["instance_id"], private_ip=member["private_ip"],
                                volumes=[member["data_volume"], member["blob_volume"]], pending=False,
                                version="1.0", release_id="release-id", phase="finalized" if i == 1 else "joined",
                                k3s=True, cluster=cluster if i == 1 else {}, staged_cluster_id="cluster-id",
                                inventory_fingerprint=fingerprint, local_node=f"server-{i}", node_uid=f"uid-{i}",
                                observed_node={"uid": f"uid-{i}", "addresses": [member["private_ip"]]})
        descriptor = {"release_version": "1.0", "release_id": "release-id"}
        with patch.object(worker, "remote", side_effect=lambda _job, slot, _cmd, **kw:
                          SimpleNamespace(stdout=json.dumps(states[slot]))):
            result = worker.preflight(self.root, receipt, "backup", descriptor)
            self.assertEqual(result["verified_inventory"], inventory)
            states["zon-2"]["observed_node"]["uid"] = "replacement-uid"
            with self.assertRaisesRegex(ValueError, "Enrolled Kubernetes identity"):
                worker.preflight(self.root, receipt, "backup", descriptor)

    def test_node_local_health_fails_before_retained_disk_or_api_loss(self):
        with patch.object(health, "succeeds", return_value=None):
            self.assertFalse(health.ready("fixture.example.com", "10.0.0.1"))
        with patch.object(health, "succeeds", side_effect=[b"", None]):
            self.assertFalse(health.ready("fixture.example.com", "10.0.0.1"))
        with patch.object(health, "succeeds", side_effect=[b"", b"ok", b"200", b"401"]):
            self.assertTrue(health.ready("fixture.example.com", "10.0.0.1"))
        with patch.object(health, "succeeds", side_effect=[b"", b"ok", b"200", b"503"]):
            self.assertFalse(health.ready("fixture.example.com", "10.0.0.1"))

    def test_cutover_requires_acknowledged_exact_off_runner_recovery_copy(self):
        recovery = self.root / "recovery"
        coordination = self.root / "coordination"
        recovery.mkdir()
        coordination.mkdir()
        payload = recovery / "recovery.tar.zon"
        payload.write_bytes(b"encrypted fixture")
        write_json(recovery / "manifest.json", {"format": "zon.recovery-set/v2", "platformVersion": "1.2.3", "id": "set-a", "payloadSha256": digest(payload)})
        key = self.root / "key"
        key.write_bytes(b"k"*32)
        journal = self.root / "journal"
        identity = {"releaseId": "fixture-release", "releaseVersion": "1.2.3", "inventory": {"nodes": []}}
        write_json(journal, {**identity, "phase": "backed-up"})
        with self.assertRaisesRegex(ValueError, "storage retirement remains blocked"):
            cutover.checkpoint(recovery, key, journal, coordination, 0)
        descriptor = cutover_descriptor(recovery, key, journal)
        evidence = {"checkpoint_sha256": canonical_digest(descriptor), "verified": {"recoverySetId": "set-a", "releaseId": "fixture-release"},
                    "objects": {name: {"sha256": digest(recovery/name), "version_id": "v1"} for name in ("manifest.json", "recovery.tar.zon")}}
        ack = coordination / "acknowledged.json"
        write_json(ack, {**evidence, "checkpoint_sha256": "0"*64})
        with self.assertRaisesRegex(ValueError, "another checkpoint"):
            cutover.checkpoint(recovery, key, journal, coordination, 1)
        write_json(ack, evidence)
        cutover.checkpoint(recovery, key, journal, coordination, 1)
        write_json(journal, {**identity, "phase": "resetting"})
        cutover.checkpoint(recovery, key, journal, coordination, 1)

    def test_retained_mount_identity_even_when_parent_is_xfs(self):
        program = '''source "$1"
        findmnt() {
          [[ "$2" == --mountpoint ]] || return 1
          if [[ "$4" == --output && "$5" == FSTYPE ]]; then echo xfs; return; fi
          [[ "$4" == --output && "$5" == SOURCE ]] || return 1
          echo /dev/wrong-disk
        }
        readlink() { echo "$2"; }
        if verify_mount /dev/expected-disk /data/zon/blob-storage-ha; then exit 1; fi
        verify_mount /dev/wrong-disk /data/zon/blob-storage-ha
        '''
        subprocess.run(["bash", "-c", program, "test", str(ROOT / "infra/aws/cluster/node-disks.sh")], check=True)

    def test_both_existing_entry_points_dispatch_aws_before_any_remote_work(self):
        self.config["aws"]["deployment"]["release_run_dir"] = str(self.root / "absent-export")
        self.config["aws"]["deployment"]["trusted_signing_key_sha256"] = "0"*64
        devhost = self.config_path()
        build = self.root / "build.json"
        write_json(build, {"release": {"version": "1.2.3", "update_source_pins": False}, "build_flow": {"target_arch": "amd64"}})
        install = self.root / "install.json"
        write_json(install, {})
        for script in ("run-release-loop.sh", "run-release-from-devhost.sh"):
            result = subprocess.run(["bash", str(ROOT / ".agents/skills/release/scripts" / script), "--config", str(devhost),
                                     "--build-publish-config", str(build), "--install-config", str(install)],
                                    capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Release export directory is missing", result.stderr)


if __name__ == "__main__":
    unittest.main()
