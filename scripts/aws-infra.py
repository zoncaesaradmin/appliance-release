#!/usr/bin/env python3
"""Plan and explicitly apply one isolated AWS infrastructure state."""

import argparse
from fnmatch import fnmatchcase
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from aws_private import (AWS, ROOT, canonical_digest, digest, load_aws_config,
                         require, run, state_location, write_json)


def terraform(root, data, *args, capture=False):
    env = {**os.environ, "TF_DATA_DIR": str(data), "TF_IN_AUTOMATION": "1"}
    return run(["terraform", f"-chdir={root}", *args], env=env, text=True,
               stdout=subprocess.PIPE if capture else None)


def initialize(root, data, aws, regional, scope, cluster_id):
    data.mkdir(mode=0o700, parents=True, exist_ok=True)
    key = state_location(aws, regional, scope, cluster_id)
    terraform(root, data, "init", "-input=false", "-reconfigure", "-lockfile=readonly",
              f"-backend-config=bucket={aws['state_bucket']}", f"-backend-config=key={key}",
              f"-backend-config=region={regional['region']}", "-backend-config=encrypt=true",
              "-backend-config=use_lockfile=true")
    return key


def plan_is_safe(document):
    changes = document.get("resource_changes", [])
    destructive = [change["address"] for change in changes if "delete" in change.get("change", {}).get("actions", [])]
    require(not destructive, "Destructive infrastructure plan rejected: " + ", ".join(destructive))
    live_members = [change["address"] for change in changes
                    if change.get("type") in ("aws_instance", "aws_volume_attachment", "aws_ebs_volume")
                    and "update" in change.get("change", {}).get("actions", [])]
    require(not live_members, "Member or retained-volume changes need an explicit coordinated maintenance workflow: " + ", ".join(live_members))


def validate_resize_plan(document, slot):
    """Review a single in-place t3.small to t3.medium change without applying it."""
    address = f'aws_instance.node["{slot}"]'
    changes = [resource for resource in document.get("resource_changes", [])
               if resource["change"]["actions"] != ["no-op"]
               and not (resource.get("mode") == "data" and resource["change"]["actions"] == ["read"])]
    require(len(changes) == 1 and changes[0]["address"] == address and
            changes[0]["type"] == "aws_instance" and changes[0]["change"]["actions"] == ["update"],
            "Resize review must contain exactly one in-place update to the selected member")
    change = changes[0]["change"]
    before, after = change["before"], change["after"]
    require(before.get("instance_type") == "t3.small" and after.get("instance_type") == "t3.medium",
            "Initial resize review supports only t3.small to t3.medium")
    require({key for key in before.keys() | after.keys() if before.get(key) != after.get(key)} == {"instance_type"},
            "Resize review must preserve every other instance attribute, including its private address and retained disks")
    def has_unknown(value):
        if isinstance(value, dict):
            return any(has_unknown(item) for item in value.values())
        if isinstance(value, list):
            return any(has_unknown(item) for item in value)
        return value is True
    require(not has_unknown(change.get("after_unknown", {})), "Resize review cannot contain unknown instance attributes")
    require(before.get("root_block_device") and all(not disk["delete_on_termination"] for disk in before["root_block_device"]),
            "Resize review requires a retained EBS root volume")
    require(before.get("id") and before.get("private_ip"), "Resize review requires an existing instance and private address")


def validate_listener_claim(rules, cluster):
    hosts = set(cluster["hostnames"])
    priority = str(cluster["listener_priority"])
    for rule in rules:
        if rule["Priority"] == "default":
            continue
        conditions = [condition for condition in rule["Conditions"] if condition["Field"] == "host-header"]
        values = set()
        for condition in conditions:
            config = condition.get("HostHeaderConfig", {})
            require(not config.get("RegexValues"), "Existing ALB regex hostname rule needs explicit conflict review")
            values.update(value.lower() for value in config.get("Values", condition.get("Values", [])))
        if rule["Priority"] == priority:
            require(values == hosts, f"ALB priority {priority} is occupied by a different hostname rule")
        else:
            require(values and not any(fnmatchcase(host, pattern) for host in hosts for pattern in values),
                    f"Existing ALB priority {rule['Priority']} can match this cluster's hostnames")


def source_fingerprint(root):
    return canonical_digest({str(path.relative_to(root)): digest(path)
                             for path in sorted(root.rglob("*"))
                             if path.is_file() and path.suffix in {".tf", ".tftpl", ".py", ".sh", ".hcl"}
                             and ".terraform" not in path.parts})


def terraform_receipt(root, data, name):
    return json.loads(terraform(root, data, "output", "-json", name, capture=True).stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--scope", required=True, choices=("state", "regional", "cluster"))
    parser.add_argument("action", choices=("plan", "apply", "receipt"))
    parser.add_argument("--plan", type=Path, help="Saved Terraform plan to approve and apply")
    parser.add_argument("--approve-digest", help="SHA256 of the reviewed saved plan")
    parser.add_argument("--resize-slot", help="Review-only single-member t3.small to t3.medium resize (cluster plan only)")
    args = parser.parse_args()
    config, aws, regional, cluster = load_aws_config(args.config)
    if args.resize_slot:
        require(args.scope == "cluster" and args.action == "plan" and args.resize_slot in cluster["nodes"],
                "--resize-slot requires a known cluster member and the cluster plan action")
        require(cluster["nodes"][args.resize_slot]["instance_type"] == "t3.medium",
                "Set only the selected member's desired instance_type to t3.medium before creating its resize review")
    awsc = AWS(regional["region"])
    awsc.verify_account(regional["account_id"])
    # State is bootstrapped separately with versioning and TLS encryption. No
    # infrastructure action is ever invoked by the release runner.
    work = Path(aws.get("work_dir", str(Path.home() / ".run/zon-aws-infra"))).expanduser().resolve()
    work = work / regional["account_id"] / regional["region"] / regional["name"]
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    regional_root = ROOT / "infra/aws/regional"
    regional_data = work / "regional/tfdata"
    if args.scope == "state":
        root = ROOT / "infra/aws/state"
        data = work / "state/tfdata"
        data.mkdir(mode=0o700, parents=True, exist_ok=True)
        key = str(data.parent / "bootstrap.tfstate")
        terraform(root, data, "init", "-input=false", "-reconfigure", "-lockfile=readonly", f"-backend-config=path={key}")
        name, variables = "state_receipt", {"account_id": regional["account_id"], "region": regional["region"], "bucket": aws["state_bucket"]}
    elif args.scope == "regional":
        key = initialize(regional_root, regional_data, aws, regional, "regional", cluster["name"])
        root, data, name, variables = regional_root, regional_data, "regional_receipt", {"config": regional}
    else:
        initialize(regional_root, regional_data, aws, regional, "regional", cluster["name"])
        receipt = terraform_receipt(regional_root, regional_data, "regional_receipt")
        require(receipt["account_id"] == regional["account_id"] and receipt["environment"] == regional["name"] and receipt["region"] == regional["region"], "Mismatched regional infrastructure receipt")
        root = ROOT / "infra/aws/cluster"
        data = work / "clusters" / cluster["name"] / "tfdata"
        key = initialize(root, data, aws, regional, "cluster", cluster["name"])
        name, variables = "cluster_receipt", {"config": cluster, "regional": receipt}
        if args.action in ("plan", "apply"):
            listener = awsc.json("elbv2", "describe-rules", "--listener-arn", receipt["listener_arn"])
            validate_listener_claim(listener["Rules"], cluster)
    facts = {"scope": args.scope, "state_key": key, "inputs": canonical_digest(variables),
             "source": source_fingerprint(root), "account_id": regional["account_id"], "bucket": aws["state_bucket"]}
    if args.action == "plan":
        require(args.plan is None and args.approve_digest is None, "plan creates its own review artifact")
        destination = Path(tempfile.mkdtemp(prefix="plan-", dir=data.parent))
        var_file = destination / "inputs.json"
        write_json(var_file, variables)
        saved = destination / "review.tfplan"
        terraform(root, data, "plan", "-input=false", f"-var-file={var_file}", f"-out={saved}")
        saved.chmod(0o600)
        document = json.loads(terraform(root, data, "show", "-json", str(saved), capture=True).stdout)
        if args.resize_slot:
            validate_resize_plan(document, args.resize_slot)
            facts["resize_slot"] = args.resize_slot
        else:
            plan_is_safe(document)
        facts["sha256"] = digest(saved)
        write_json(saved.with_suffix(".json"), facts)
        print(f"Reviewed plan: {saved}\nSHA256: {facts['sha256']}")
        if args.resize_slot:
            print("Resize review only: execution requires the coordinated member-maintenance and storage-convergence gates.")
        else:
            print("Apply the saved plan only after reviewing its resource changes.")
        return
    if args.action == "apply":
        require(args.plan and args.approve_digest, "apply requires --plan and --approve-digest from the reviewed plan")
        saved = args.plan.resolve()
        recorded = json.loads(saved.with_suffix(".json").read_text())
        require("resize_slot" not in recorded, "A resize review cannot be applied by ordinary infrastructure apply; use the qualified member-maintenance workflow")
        require(all(recorded.get(k) == v for k, v in facts.items()), "Plan configuration, source, account or state changed; create a new plan")
        require(digest(saved) == recorded["sha256"] == args.approve_digest, "Plan digest does not match approval")
        plan_is_safe(json.loads(terraform(root, data, "show", "-json", str(saved), capture=True).stdout))
        terraform(root, data, "apply", "-input=false", str(saved))
    else:
        require(args.plan is None and args.approve_digest is None, "receipt does not accept a plan")
    receipt = terraform_receipt(root, data, name)
    output = data.parent / f"{name}.json"
    write_json(output, receipt)
    print(f"Infrastructure receipt: {output}")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(f"aws-infra: {exc}")
