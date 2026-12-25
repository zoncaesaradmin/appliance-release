#!/usr/bin/env python3
"""Append bounded stage facts, never command text or environment secrets."""

from datetime import datetime, timezone
import json
from pathlib import Path
import sys
import time
import uuid

BUILD_STAGES = {"bootstrap", "build", "publish", "artifactCollection", "artifactValidation"}
FAILURE_MARKER = "RELEASE_BUILD_STAGE_EVIDENCE="


def bounded_build_stages(stages):
    """Keep stage facts only; never transport freeform worker log content."""
    if not isinstance(stages, list) or len(stages) > 64:
        raise ValueError("invalid build stage evidence")
    result = []
    for stage in stages:
        if not isinstance(stage, dict) or stage.get("name") not in BUILD_STAGES:
            continue
        status = stage.get("status")
        elapsed = stage.get("elapsedSeconds")
        code = stage.get("exitCode")
        if (status not in {"passed", "failed"} or type(elapsed) not in {int, float}
                or not 0 <= elapsed < 365 * 86400 or type(code) is not int or not 0 <= code <= 255):
            raise ValueError("invalid build stage result")
        item = {"id": uuid.uuid4().hex, "name": stage["name"], "status": status,
                "reason": "build-host stage before worker failure", "elapsedSeconds": elapsed,
                "exitCode": code}
        if status == "failed":
            item["recoveryState"] = "build-incomplete-preserve-logs"
        result.append(item)
    return result


def read_stages(path):
    stages = {}
    if path.is_file():
        for line in path.read_text().splitlines():
            event = json.loads(line)
            if event.get("type") == "attempt":
                stages = {}
                continue
            stages.setdefault(event["id"], {}).update(event)
    return list(stages.values())


def main():
    path, action, name, value = sys.argv[1:]
    path = Path(path)
    if action == "snapshot":
        # Failed commands may leave stdout mid-line; keep the frame discoverable.
        print("\n" + FAILURE_MARKER + json.dumps(bounded_build_stages(read_stages(path)), sort_keys=True))
        return
    if action == "capture":
        snapshot = None
        with Path(name).open() as handle:
            for line in handle:
                if line.startswith(FAILURE_MARKER) and len(line) <= 65536:
                    snapshot = bounded_build_stages(json.loads(line[len(FAILURE_MARKER):]))
        if not snapshot or not any(stage["status"] == "failed" for stage in snapshot):
            raise ValueError("failed worker supplied no valid stage evidence")
        path.write_text("".join(json.dumps(stage, sort_keys=True) + "\n" for stage in snapshot))
        return
    now = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    if action == "init":
        event = {"type": "attempt", "id": uuid.uuid4().hex, "startedAt": now}
    elif action in {"begin", "skip", "note"}:
        event = {"id": uuid.uuid4().hex, "name": name, "reason": value,
                 "status": {"begin": "running", "skip": "skipped", "note": "observed"}[action],
                 "startedAt": now, "startedMonotonic": time.monotonic()}
        if action != "begin":
            event["elapsedSeconds"] = 0
    elif action == "finish":
        prior = next(stage for stage in read_stages(path) if stage["id"] == name)
        code = int(value)
        event = {"id": name, "finishedAt": now, "exitCode": code,
                 "status": "passed" if code == 0 else "failed",
                 "elapsedSeconds": round(max(0, time.monotonic() - prior["startedMonotonic"]), 6)}
        if code:
            event["recoveryState"] = {
                "localVerification": "deployment-not-started",
                "applicationRefreshPreflight": "deployment-not-started",
                "buildPublish": "build-incomplete-preserve-logs",
                "install": "install-incomplete-preserve-verified-bundle-and-receipts",
                "clusterStageFinalize": "staged-install-incomplete-inspect-receipts",
                "targetVerify": "installed-preserve-state-no-automatic-reinstall",
                "clientVerify": "installed-preserve-state-no-automatic-reinstall",
            }.get(prior["name"], "preserve-stage-logs-and-inspect-before-rerun")
    else:
        raise ValueError(f"unknown stage action: {action}")
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as handle:
        handle.write(json.dumps(event, sort_keys=True) + "\n")
    if action == "begin":
        print(event["id"])


if __name__ == "__main__":
    main()
