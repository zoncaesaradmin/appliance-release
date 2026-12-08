#!/usr/bin/env python3
"""Run the product-owned full API gate before any remote build activity."""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import sys


def revision(repo, ref):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()
    head = git("rev-parse", "HEAD")
    if head != git("rev-parse", "--verify", f"origin/{ref}^{{commit}}"):
        raise ValueError(f"appliance-code HEAD must exactly match origin/{ref}")
    if git("status", "--porcelain", "--untracked-files=all"):
        raise ValueError("appliance-code must be clean for revision-bound API evidence")
    return head


def run(repo, ref, run_dir):
    metadata = run_dir / "metadata" / "api-preflight.json"
    log = run_dir / "logs" / "api-preflight.log"
    metadata.parent.mkdir(parents=True, exist_ok=True)
    log.parent.mkdir(parents=True, exist_ok=True)
    evidence = {"status": "failed", "command": ["make", "verify-api"],
                "sourceDirectory": str(repo), "expectedRef": f"origin/{ref}",
                "startedAt": datetime.now(timezone.utc).isoformat(), "log": str(log)}
    # Invalidate any earlier green result even if this invocation is interrupted.
    metadata.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    try:
        evidence["sourceRevision"] = revision(repo, ref)
        with log.open("w", encoding="utf-8") as output:
            result = subprocess.run(["make", "verify-api"], cwd=repo, stdout=output,
                                    stderr=subprocess.STDOUT, timeout=3600, check=False)
        evidence["exitCode"] = result.returncode
        if result.returncode:
            raise ValueError(f"full API gate failed; inspect {log}")
        if revision(repo, ref) != evidence["sourceRevision"]:
            raise ValueError("appliance-code revision changed during API preflight")
        evidence["status"] = "passed"
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        evidence["error"] = str(exc)
    evidence["completedAt"] = datetime.now(timezone.utc).isoformat()
    metadata.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    if evidence["status"] != "passed":
        print(f"api-preflight: {evidence['error']}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--code-dir", required=True, type=Path)
    parser.add_argument("--ref", default="main")
    parser.add_argument("--run-dir", required=True, type=Path)
    args = parser.parse_args()
    raise SystemExit(run(args.code_dir.resolve(), args.ref, args.run_dir.resolve()))
