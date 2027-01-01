#!/usr/bin/env python3
"""Run and monitor a scheduled, backup-only private AWS deployment job."""

import argparse
import datetime as dt
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from aws_private import AWS, ROOT, digest, load_aws_config, require, run, write_json


def backup_config(config_path):
    config, aws, regional, cluster = load_aws_config(config_path)
    deployment = aws["deployment"]
    schedule = aws.get("backup_schedule", {})
    require(deployment.get("operation") == "backup" and schedule.get("enabled") is True,
            "The scheduled job requires explicit backup-only operation and backup_schedule.enabled: true")
    limit = schedule.get("max_age_hours")
    require(type(limit) is int and 1 <= limit <= 168, "Configure backup_schedule.max_age_hours from 1 through 168 hours")
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", deployment.get("backup_source_change_id", "")) is not None,
            "Specify an original reviewed release publication for backup")
    require(bool(deployment.get("recovery_key_dir")), "Configure separate recovery key custody before scheduling backups")
    minimum = deployment.get("backup_staging_min_free_gib")
    require(type(minimum) is int and minimum > 0, "Specify measured positive backup_staging_min_free_gib")
    return config, regional, cluster, deployment, limit


def scheduled_change(now):
    return "backup-" + now.astimezone(dt.timezone.utc).strftime("%Y%m%d")


def parse_time(value):
    result = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(result.tzinfo is not None, "Backup evidence timestamp must include UTC offset")
    return result


def check_object(api, bucket, entry, account):
    actual = api.object_version(bucket, entry["key"], account, entry["version_id"])
    require(all(actual[field] == entry[field] for field in ("key", "version_id", "sha256", "size")),
            "Retained backup or signed release object differs from the verified immutable version")


def monitor_backup(api, regional, cluster, deployment, limit, now):
    account = regional["account_id"]
    report = regional["report_bucket"]
    prefix = f"clusters/{cluster['name']}/jobs/backup-"
    objects = api.json("s3api", "list-objects-v2", "--bucket", report, "--prefix", prefix,
                       "--expected-bucket-owner", account).get("Contents", [])
    results = [obj for obj in objects if re.fullmatch(re.escape(prefix) + r"\d{8}/result\.json", obj["Key"])]
    require(results, "No successful scheduled backup result exists")
    latest = max(results, key=lambda obj: parse_time(obj["LastModified"]))
    failures = [obj for obj in objects if re.fullmatch(re.escape(prefix) + r"\d{8}/failure\.json", obj["Key"])]
    require(not any(parse_time(obj["LastModified"]) >= parse_time(latest["LastModified"]) for obj in failures),
            "A scheduled backup failed after the latest successful recovery checkpoint")
    with tempfile.TemporaryDirectory(prefix="zon-backup-status-") as temp:
        directory = Path(temp)
        entry = api.object_version(report, latest["Key"], account)
        result_path = directory / "result.json"
        api.get_versioned(report, entry, result_path, account)
        result = json.loads(result_path.read_text())
        change = result["change_id"]
        require(latest["Key"] == f"clusters/{cluster['name']}/jobs/{change}/result.json" and result["operation"] == "backup" and
                result["cluster_id"] == cluster["name"] and result["status"] == "passed" and result["runner_terminated"] is True,
                "Scheduled recovery result does not attest a completed backup job")
        age = (now - parse_time(result["started_at"])).total_seconds() / 3600
        require(0 <= age <= limit, f"Latest independently verified backup began {age:.1f} hours ago; maximum is {limit} hours")
        recovery = result["recovery"]
        require(recovery["verified"]["releaseId"] == result["release_id"] and recovery["verified"]["clusterId"], "Backup source receipt is incomplete")
        require(set(recovery["objects"]) == {"manifest.json", "recovery.tar.zon", "recovery-metadata.tar.zst"}, "Incomplete portable recovery set")
        for name, obj in recovery["objects"].items():
            require(obj["key"] == f"clusters/{cluster['name']}/recovery/{change}/{name}", "Recovery proof references another job")
            check_object(api, regional["backup_bucket"], obj, account)
        publication = result["source_publication"]
        require(publication["key"].startswith(f"clusters/{cluster['name']}/releases/") and publication["key"].endswith("/publication.json"),
                "Original signed source publication is outside this cluster")
        publication_path = directory / "publication.json"
        api.get_versioned(regional["release_bucket"], publication, publication_path, account)
        original = json.loads(publication_path.read_text())
        require(original["descriptor"]["release_id"] == result["release_id"] and set(original["descriptor"]["files"]) == set(original["versions"]),
                "Original signed release publication differs from the verified recovery source")
        for name, obj in original["versions"].items():
            require(obj["key"].startswith(publication["key"].removesuffix("publication.json")) and obj["key"].endswith("/" + name),
                    "Signed source object version is outside the original publication")
            require(all(obj[field] == original["descriptor"]["files"][name][field] for field in ("sha256", "size")), "Original signed object checksum differs")
            check_object(api, regional["release_bucket"], obj, account)
    key = Path(deployment["recovery_key_dir"]).expanduser() / account / cluster["name"] / f"{change}.key"
    require(key.is_file() and not key.is_symlink() and key.stat().st_size == 32 and key.stat().st_mode & 0o077 == 0,
            "Separate recovery key is unavailable or not protected")
    require(digest(key) == result.get("recovery_key_sha256"),
            "Separate recovery key differs from the independently verified key")
    return {"status": "passed", "change_id": change, "recovery_set_id": recovery["verified"]["recoverySetId"], "age_hours": round(age, 2), "max_age_hours": limit}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("run", "status"))
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--build-publish-config", type=Path)
    parser.add_argument("--install-config", type=Path)
    args = parser.parse_args()
    config, regional, cluster, deployment, limit = backup_config(args.config)
    now = dt.datetime.now(dt.timezone.utc)
    if args.action == "run":
        require(args.build_publish_config and args.install_config, "Backup runs require the same three role configurations")
        # One consumable change ID per UTC day. Failed runs retain their lease;
        # a scheduler cannot accidentally replay a writer quiesce operation.
        deployment["change_id"] = scheduled_change(now)
        with tempfile.TemporaryDirectory(prefix="zon-daily-backup-") as temp:
            role = Path(temp) / "devhost.json"
            write_json(role, config)
            run([sys.executable, ROOT / "scripts/aws-private-release.py", "deploy", "--config", role,
                 "--build-publish-config", args.build_publish_config.resolve(), "--install-config", args.install_config.resolve()])
    else:
        require(not args.build_publish_config and not args.install_config, "Status requires only the devhost role")
        api = AWS(regional["region"])
        api.verify_account(regional["account_id"])
        print(json.dumps(monitor_backup(api, regional, cluster, deployment, limit, now), sort_keys=True))


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(f"aws-backup: {exc}")
