"""Classify structured zonctl evidence without suppressing unrelated failures."""

import json
import re


def command_result(text, command, exit_code):
    """Accept one command envelope, including pretty JSON and SSH log preambles."""
    decoder = json.JSONDecoder()
    results = []
    for line_index, line in enumerate(text.splitlines()):
        if not line.lstrip().startswith("{"):
            continue
        candidate = "\n".join(text.splitlines()[line_index:]).lstrip()
        try:
            value, _ = decoder.raw_decode(candidate)
        except ValueError:
            continue
        if isinstance(value, dict) and value.get("command") == command:
            results.append(value)
    if len(results) != 1:
        return None
    value = results[0]
    if (type(value.get("schemaVersion")) is not int or value.get("schemaVersion") != 1 or value.get("status") != "succeeded"
            or type(value.get("exitCode")) is not int
            or value["exitCode"] != exit_code or not isinstance(value.get("data"), dict)):
        return None
    return value["data"]


def classify(status_text, verify_text, status_code, verify_code, allow_ingress_warning):
    warnings, issues, errors = [], [], []
    status = command_result(status_text, "status", status_code)
    verify = command_result(verify_text, "verify", verify_code)
    unhealthy = []
    status_warning = False
    if status is None:
        errors.append("Invalid or missing status result")
    else:
        components = status.get("componentHealth")
        valid = (isinstance(components, list) and bool(components)
                 and all(isinstance(c, dict) and isinstance(c.get("name"), str)
                         and type(c.get("healthy")) is bool for c in components))
        if not valid or type(status.get("k3sHealthy")) is not bool:
            errors.append("Invalid status health evidence")
        else:
            unhealthy = [c["name"] for c in components if not c["healthy"]]
            ingress = next((c for c in components if c["name"] == "ingress"), {})
            # Only the specifically diagnosed absent-object condition is eligible.
            detail = str(ingress.get("detail", "")).lower()
            status_warning = (allow_ingress_warning and unhealthy == ["ingress"]
                              and status.get("k3sHealthy") is True
                              and re.fullmatch(r"no ingress route found in namespace [a-z0-9-]+", detail) is not None)
            if status_warning:
                warnings.append("zonctl status reports no Kubernetes Ingress object; explicitly allowed as a warning.")
                issues.append("status-ingress-warning")
            elif unhealthy or status_code != 0 or status["k3sHealthy"] is not True:
                errors.append("Status reports unhealthy components or a failed command")
    # The verify payload does not identify individual diagnostic failures.
    # A valid receipt and empty entriesFailed cannot prove an ingress-only failure.
    if (verify is None or verify_code != 0 or verify.get("manifestValid") is not True
            or verify.get("entriesFailed") != []
            or type(verify.get("entriesVerified")) is not int or verify["entriesVerified"] < 1):
        errors.append("Verify failed or returned invalid verification evidence")
    return {"warnings": warnings, "knownIssues": issues, "errors": errors,
            "unhealthyComponents": unhealthy, "statusWarning": status_warning}
