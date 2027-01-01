#!/usr/bin/env python3
"""Hold the existing portable-reinstall fence until the external coordinator
has independently verified and retained the exact cutover recovery inputs."""

import argparse
import json
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from aws_private import canonical_digest, cutover_descriptor, require, write_json


def checkpoint(recovery, key, journal, coordination, timeout):
    descriptor = cutover_descriptor(recovery, key, journal)
    ready = coordination / "ready.json"
    acknowledged = coordination / "acknowledged.json"
    if ready.exists():
        require(json.loads(ready.read_text()) == descriptor, "Original durable cutover checkpoint changed")
    else:
        write_json(ready, descriptor)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if acknowledged.exists():
            evidence = json.loads(acknowledged.read_text())
            require(evidence.get("checkpoint_sha256") == canonical_digest(descriptor), "External acknowledgement is for another checkpoint")
            verified, objects = evidence["verified"], evidence["objects"]
            require(verified["recoverySetId"] == descriptor["set_id"] and verified["releaseId"] == descriptor["journal_identity"]["releaseId"], "External recovery verification is for another set")
            require(objects["manifest.json"]["sha256"] == descriptor["manifest_sha256"] and
                    objects["recovery.tar.zon"]["sha256"] == descriptor["payload_sha256"] and
                    all(object_info.get("version_id") not in (None, "", "null") for object_info in objects.values()),
                    "External encrypted cutover copy is incomplete")
            return
        time.sleep(2)
    raise ValueError("No independently retained cutover checkpoint acknowledgement; storage retirement remains blocked")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--recovery-set", required=True, type=Path)
    parser.add_argument("--key-file", required=True, type=Path)
    parser.add_argument("--journal", required=True, type=Path)
    parser.add_argument("--coordination", required=True, type=Path)
    parser.add_argument("--timeout-seconds", type=int, default=900)
    args = parser.parse_args()
    try:
        checkpoint(args.recovery_set, args.key_file, args.journal, args.coordination, args.timeout_seconds)
    except (ValueError, OSError, KeyError) as error:
        sys.exit(f"aws-cutover-checkpoint: {error}")
