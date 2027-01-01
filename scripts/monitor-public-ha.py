#!/usr/bin/env python3
"""Sample public HTTP routes for an explicitly started HA qualification."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import time
from urllib.parse import urlsplit


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def sample(origin, resolve, name, path, expected, body_marker):
    started = utc_now()
    row = {"status": 0, "contentOK": False, "startedAt": started, "phase": "probe_error"}
    command = [
        "curl", "-sS", "--connect-timeout", "2", "--max-time", "3",
        "-H", "Cache-Control: no-cache",
        "--write-out", "\n%{json}",
    ]
    for mapping in resolve:
        command.extend(("--resolve", mapping))
    command.append(f"{origin}{path}?ha_probe={time.time_ns()}")
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=4)
        body, _, statistics = result.stdout.rpartition("\n")
        metrics = json.loads(statistics)
        row.update({
            "status": metrics["http_code"],
            "seconds": metrics["time_total"],
            "dnsSeconds": metrics["time_namelookup"],
            "connectSeconds": metrics["time_connect"],
            "tlsSeconds": metrics["time_appconnect"],
            "firstByteSeconds": metrics["time_starttransfer"],
            "remoteIP": metrics["remote_ip"],
            "curlExit": result.returncode,
            "error": result.stderr.strip()[:240],
        })
        row["contentOK"] = (
            result.returncode == 0
            and row["status"] in expected
            and (body_marker is None or body_marker in body)
        )
        if row["status"]:
            row["phase"] = "http"
        elif result.returncode == 6:
            row["phase"] = "dns"
        elif not row["connectSeconds"]:
            row["phase"] = "tcp"
        elif origin.startswith("https://") and not row["tlsSeconds"]:
            row["phase"] = "tls"
        else:
            row["phase"] = "response"
    except (OSError, subprocess.TimeoutExpired, ValueError, KeyError) as exc:
        row["error"] = str(exc)[:240]
    row["finishedAt"] = utc_now()
    return name, row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--origin", required=True, help="public HTTP(S) origin, without a path or credentials")
    parser.add_argument("--duration", type=float, default=180, help="sampling duration in seconds (default: 180)")
    parser.add_argument("--stop-file", type=Path, help="also stop when this file exists")
    parser.add_argument("--resolve", action="append", default=[], help="optional curl host:port:address mapping for a separate direct-origin observation")
    parser.add_argument("--mini-app", action="append", default=[], metavar="ID=TITLE", help="also check this installed mini-app's public page")
    args = parser.parse_args()

    origin = urlsplit(args.origin)
    if (origin.scheme not in ("http", "https") or not origin.hostname or origin.username
            or origin.password or origin.path not in ("", "/") or origin.query or origin.fragment):
        parser.error("--origin must be an HTTP(S) origin without credentials, path, query or fragment")
    if not 0 < args.duration < float("inf"):
        parser.error("--duration must be a positive finite number")
    origin_url = args.origin.rstrip("/")
    routes = {
        "ui": ("/", (200,), None),
        "auth": ("/api/v1/auth/session", (401, 403), None),
        "setup": ("/api/v1/setup/status", (200,), "initialized"),
    }
    for app in args.mini_app:
        identifier, _, title = app.partition("=")
        if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", identifier) or not title or identifier in routes:
            parser.error("--mini-app must contain a distinct mini-app ID and title, for example bills=Bills")
        routes[identifier] = (f"/app/mini-apps/{identifier}/", (200,), f"<title>{title}</title>")

    deadline = time.monotonic() + args.duration
    with ThreadPoolExecutor(max_workers=len(routes)) as executor:
        while time.monotonic() < deadline and not (args.stop_file and args.stop_file.exists()):
            start = time.monotonic()
            at = utc_now()
            futures = [executor.submit(sample, origin_url, args.resolve, name, *route) for name, route in routes.items()]
            row = {"at": at, **dict(future.result() for future in futures)}
            print(json.dumps(row), flush=True)
            remaining = min(1.5 - (time.monotonic() - start), deadline - time.monotonic())
            if remaining > 0:
                time.sleep(remaining)


if __name__ == "__main__":
    main()
