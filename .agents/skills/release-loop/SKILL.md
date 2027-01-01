---
name: appliance-release-loop
description: Run the Zon four-repository commit, dependency-seed, build, publish, install, and verify workflow with bounded repair retries.
---

# Appliance release loop

Use this skill when a release must move from local source changes through all
four repositories and then through the existing build-host/target workflow.
The deterministic entrypoint is the tracked script
`../release/scripts/run-release-loop.sh`; it is usable from a Codex devhost,
the Hermes host, or another machine with the four repositories and SSH access.

The script does not replace the product release path. It calls
`run-release-from-devhost.sh` with the three existing role configs, and only
adds automatic offline dependency seeding and bounded retry behavior.

The shared devhost runner prepares the four source checkouts before a fresh
build. It commits platform changes, imports the matching UI contract if
needed, commits UI changes, advances both signed source pins and pushes the
selected branches. Both entrypoints use that same preparation. A build with
`release.update_source_pins: false` replays the committed source pins. The
legacy `release.update_ui_pin` setting is accepted when the new setting is
absent. Zonapp publication and the mini-app lock use the existing separate
workflow.

## Run it

Pass the same three role configs used by the existing release command. Run
from either the Mac or Hermes host with `ZON_WS` set to that machine's absolute
workspace root:

```bash
export ZON_WS="$HOME/ws"
bash .agents/skills/release/scripts/run-release-loop.sh \
  --config ~/geo-ec2-devhost.yaml \
  --build-publish-config ~/geo-ec2-build-publish.yaml \
  --install-config ~/geo-ec2-install.yaml
```

The three paths are passed unchanged to `run-release-from-devhost.sh` as
`--config`, `--build-publish-config`, and `--install-config`. The build host
and target host remain the `build_host` and `target_host` values in the
existing devhost config, so they may be entirely different machines from the
caller.

The wrapper derives the repository root, build
host, remote checkout path, target architecture, and retry policy itself.
Local tests and coverage are off by default. Append `--verify-local` to run the
full product suite once per attempt before commit/push or any other remote work,
or run `make verify-api` separately from appliance-release. The flag and successful
attempt result are forwarded to the child runner without repeating the suite.
Installed health/API and signed-artifact checks remain enabled.
An application refresh uses the target's installed version when no explicit
version is supplied. The child runner checks and mirrors missing locked
Zonapp artifacts before offline app-stack builds.

For `target_host.mode: aws_private`, use the same three role files with the
[private AWS qualification procedure](../../../infra/aws/README.md). Build and
collect a signed export separately, review its exact release ID and digest,
then select the approved operation and a unique change ID in the devhost
config. The wrapper hands off to the private deployment coordinator before
the development retry/seed loop. Infrastructure plan and apply require their
own explicit approvals. Private deployments retain the failed job lease and
evidence for reconciliation.

## Failure and repair contract

The release runner returns success only after build/publish, installation, and
post-install verification complete. On failure, the script preserves a run
directory containing the commit, dependency, release, and repair logs. If an
offline build fails with a dependency/build-input signature, the wrapper
automatically runs `TARGET_ARCH=<configured-arch> make seed-build-deps` on the
configured build host and retries. The wrapper also recognizes the known
`archive-release-input: unknown argument` failure caused by malformed
continued optional arguments, applies the narrow local source repair, and
retries through the normal commit step. Other failures stop with their logs;
the agent/operator fixes the source and reruns this same command.

An install-stage failure may reuse its verified build/publish artifacts for a
bounded install retry. With `--clean-reinstall-preserve-data`, an interrupted
cutover must reuse its original signed export, encrypted recovery set and
recorded phases. The loop never repairs sources, seeds dependencies or rebuilds
another release after that cutover begins. Once `targetVerify` or `clientVerify` starts, failure
stops the loop with logs and installed state preserved. A post-install check
cannot cause another reset/reinstall or dependency seed automatically.

The loop stores its attempt directories under
`$HOME/.run/appliance-release-loop/<run-id>`, outside all four repositories.
This also keeps the collected signed bundle available when preparation cleans the product checkouts before a fresh build.

Retries are bounded by three attempts in the tracked wrapper. A repair hook
must not push. The tracked `commit-release-repositories.sh` helper handles
commit and push. Retries follow dependency seeding, a verified deterministic
repair, or reuse of verified build artifacts after an install-stage failure.

Do not use this skill to bypass the release skill's signed-bundle checks,
offline policy, or real-setup guardrail. A real run requires the operator to
invoke the script with the intended host configs.
