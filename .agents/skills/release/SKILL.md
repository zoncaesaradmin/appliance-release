---
name: appliance-release
description: Orchestrate the Zon appliance developer-to-target workflow across local repos, a remote build server, the appliance file API on DEV_REGISTRY, and one target host. Use when the user wants Codex to take code changes through local validation, workspace sync, remote build/publish, target install, post-install verification, and a final release report without hardcoding machine-specific details.
---

# Appliance Release

Use this skill when we need to drive the repeatable Zon appliance release path from a macOS development machine through a build server and onto a target host. Normal distribution uses the appliance-managed authenticated file API on `DEV_REGISTRY`; the first appliance may bootstrap from a temporary static HTTP directory on the build host.

## What This Skill Owns

- remote SSH/orchestration and run-directory / log / metadata capture
- install + verify mechanics on the target
- final report inputs: commits, artifacts, digests, install result, verification result

Product packaging and publish **implementation** is only this fixed sequence under repo `scripts/`:

1. `scripts/bootstrap-build-host.sh`
2. `scripts/build-full-bundle.sh`
3. `scripts/publish-release.sh`

This skill remotes that same sequence. It does not add a second product entrypoint.

Private three-node AWS qualification uses the same signed build and installer
through the [AWS configuration and deployment guide](../../../infra/aws/README.md).
Its reviewed export, S3 delivery, short-lived private runner and external
client verification are selected by `target_host.mode: aws_private`. Normal
LAN and public EC2 releases continue to use their existing host configurations.

## Source Of Truth

This skill is intended to live in the `appliance-release` repository and be
tracked in git at one path:

- `.agents/skills/release`

## What This Skill Does Not Own

- repository-specific architecture or coding rules
- the product build/publish implementation (see `scripts/` and `scripts/`)
- secrets, SSH keys, or stored passwords

Read each participating repository's `AGENTS.md` before making code or command decisions. For the current Zon layout, that usually includes:

- `appliance-release`
- `appliance-ctl`
- `appliance-code`
- `appliance-ui`

## Offline build-host dependencies

Third-party inputs for packaging live under **`appliance-release/deps/`**.

Exactly two bundle modes (config `build_flow.mode` / env `OFFLINE_BUILD`):

- **Online:** all third-party pulls from the public internet. Skill maps
  `online_image_pull` (`ONLINE_*`) → unified `DEV_*` for packaging.
- **Offline:** all third-party pulls only from the LAN Artifact Server after
  `TARGET_ARCH=amd64 make seed-build-deps`. `offline_image_pull` already names `DEV_*` (same
  LAN identity as publish/seed — no separate `OFFLINE_*` family).

After that mapping, bootstrap/build use only `DEV_*` + `OFFLINE_BUILD`.
Steady-state publish uses `bundle_store.mode: appliance_files` (also `DEV_*`)
for `publish-release.sh`; first-appliance bootstrap may use `static_http`.

Both modes must work for every packaging dependency (including `deps/inference`
/ Ollama and `deps/blob-storage` / MinIO). Adding a new third-party input requires a matching `deps/<name>`
seed package and an offline `lan_cache_ref` / files remap — see AGENTS.md and
`docs/offline-build-deps.md`.

`deps/development-container` (`dev-build`) is **build-host tooling only** (not a
product pack image). Tags are arch-suffixed (`latest-amd64` / `latest-arm64`).
It is also the tooling image for local `appliance-code` service builds and for
same-arch RUN-heavy seed packages (`scripts/run-in-dev-build.sh`). Cross-arch
RUN-heavy seeds use host `podman build --arch` + binfmt instead (nested podman
under qemu fails).
`TARGET_ARCH=amd64 make seed-build-deps` updates LAN only; after changing that
package, also publish manually to GHCR — see
`deps/development-container/PACKAGE.md` and AGENTS.md “Shared `dev-build`”.

Seed (offline prerequisite):

```bash
cd /path/to/appliance-release
export DEV_REGISTRY=... DEV_REGISTRY_USER=... DEV_REGISTRY_TOKEN=...
export DEV_REGISTRY_TLS_VERIFY=false
export DEV_IMAGE_REPO=development-container
# Publishes …/dev-build:latest-${TARGET_ARCH}; RUN-heavy deps use that tooling.
TARGET_ARCH=amd64 make seed-build-deps
```

Skill config: see `references/config.build-publish.example.yaml`
(`mode: online` + `online_image_pull` / `mode: offline` + `offline_image_pull`).

The devhost runner prepares committed Git checkouts before transferring them
to the build host over SSH. It synchronizes the UI contract with the committed
platform, advances both signed source pins and commits/pushes the selected
branches by default. Set `release.update_source_pins: false` for a replay of the
already committed signed inputs. Zonapp publishing and the mini-app lock
remain in their separate workflow. Packaging uses the synchronized sources
in both build modes.

See [docs/offline-build-deps.md](../../../docs/offline-build-deps.md).


## Configuration

Configs are **three YAML/JSON files** (one role each). Start from:

- [config.devhost.example.yaml](references/config.devhost.example.yaml) — Devhost: `build_host`, `target_host`, `report`
- [config.build-publish.example.yaml](references/config.build-publish.example.yaml) — build/publish
- [config.install.example.yaml](references/config.install.example.yaml) — install + verify

Index: [config.example.yaml](references/config.example.yaml).

Set `ZON_WS` to the absolute workstation root containing `appliance-release`,
`appliance-code`, `appliance-ctl`, and `appliance-ui`. Use the configured remote build root
for the build host.

Day-to-day e2e:

```bash
export ZON_WS="$HOME/ws"
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config ~/lab-devhost.yaml \
  --build-publish-config ~/lab-build-publish.yaml \
  --install-config ~/lab-install.yaml
```

For an explicit destructive clean reinstall, append
`--clean-reinstall-discard-data`. The runner performs the supported target
factory-reset operation with its required confirmations internally, then
reinstalls the signed bundle. This option discards appliance data and is
mutually exclusive with `--clean-reinstall-preserve-data` and
`--force-application-refresh`.
For a planned clean reinstall preserving data, use `--clean-reinstall-preserve-data`.
Both entrypoints select the installed version when no version is configured,
collect the signed export, align the installed source with that exact release
through the normal upgrade, and create a verified encrypted portable recovery
set with writers fenced. Every enrolled server must pass reset preflight before
any reset. The exact export, recovery set and protected key remain on the
devhost, and an interrupted run resumes the same cutover journal. The installed
identities are recovered, so account and license bootstrap are skipped.
For application refresh, when the caller supplies no `PRODUCT_VERSION` or
`release.version`, the devhost uses the installed version from the durable
receipt. A configured mismatched version fails before build/publish.
For offline app-stack builds, the devhost mirrors missing locked Zonapp
assets first; the build host continues to use only the offline sources.

For a bounded agent-assisted loop that can seed offline dependencies, use the separate
`appliance-release-loop` skill and its tracked wrapper:

```bash
bash .agents/skills/release/scripts/run-release-loop.sh \
  --config ~/lab-devhost.yaml \
  --build-publish-config ~/lab-build-publish.yaml \
  --install-config ~/lab-install.yaml
```

That wrapper still calls this script for the product build/install path; its
automatic offline dependency-seed behavior is documented in
`.agents/skills/release-loop/`.

CLI path presence selects stages (no `build_flow.skip` / `install.skip`):

- `--build-publish-config` → build/publish on the build host
- `--install-config` → signed embedded-etcd stage/finalize, or a safe
  coordinated same-K3s workload upgrade when a different release is already
  installed → optional bootstrap on fresh installs → target/client verify →
  report

**Upgrade policy:** the runner reads the target's durable installed receipt.
Missing state starts a fresh stage; the same release resumes idempotently; a
different release invokes `zonctl upgrade` on the inventory bootstrap node.
That coordinated path requires the signed K3s version to remain unchanged,
validates every planned server and direct API endpoint, creates a verified
PostgreSQL logical checkpoint when needed, and applies Helm releases with
atomic wait/rollback semantics. It never deletes namespaces/PVCs, replaces
K3s, or silently adopts an unrelated cluster. K3s-version changes, topology
changes, and unknown ownership remain fail-closed.

Secrets stay in the Mac shell as env vars **named** by config `*_env` keys
(`DEV_*`, online `DOCKERHUB_USER` / `DOCKERHUB_TOKEN`,
`APPLIANCE_BUILD_SUDO_PASSWORD`, `APPLIANCE_TARGET_SUDO_PASSWORD`,
`APPLIANCE_FIRST_ADMIN_PASSWORD` for optional installed authenticated checks and bootstrap,
`APPLIANCE_FIRST_OPERATOR_PASSWORD` for optional operator bootstrap/client login;
an existing `APPLIANCE_OPERATOR_TOKEN` may be
supplied for client checks instead).

Important rules:

- use SSH aliases, not raw IPs when practical
- use absolute remote paths, not `~/...`
- do not store passwords in the config
- appliance state dir is product-fixed `/var/lib/zon/state` (not YAML)
- Production packaging requires `build_flow.appliance_packs: all`: foundation,
  storage-network, deviceuser, and std-llm (architecture via
  `build_flow.target_arch`, required; no default). Select the appliance
  profile at install time; do not omit delivery packs from a production release.

Normal publish/install download uses the appliance file API:

- `https://$DEV_REGISTRY/api/v1/files/appliance/<version>/<arch>/`
- token/TLS: `DEV_REGISTRY_TOKEN` / `DEV_REGISTRY_TLS_VERIFY`

When no appliance file API exists yet, `bundle_store.mode: static_http` copies
the same signed export into `bundle_store.publish_directory` on the build host.
An operator serves that directory over the LAN at `bundle_store.base_url` only
for the first install. After the artifact-server appliance is healthy, seed it
and return to `appliance_files`; static HTTP is not the steady-state store.

## Scripts (e2e call graph)

**Product (repo `scripts/` — only supported build-host sequence)**

1. `scripts/bootstrap-build-host.sh`
2. `scripts/build-full-bundle.sh`
3. `scripts/publish-release.sh`

Also skill-owned post-build check:
`.agents/skills/release/scripts/validate-release-artifacts.py`
(release-input ↔ bundle OCI contract after the three product scripts).
Product-owned install helper: `scripts/install-release.sh`
(published with the release).

**Skill entry / remote wrappers**

- `scripts/run-release-from-devhost.sh` — only day-to-day e2e entry; after a successful install+verify it removes leftover `.run` / workspace trees on the build host
- `scripts/run-build-and-publish-on-build-host.sh` — Mac: preflight, sync repo, scp config, inject env, SSH
- `scripts/build-and-publish.sh --local` — thin build-host worker: YAML → three product scripts → collect/validate

**Install path**

- `scripts/run-install-via-public-helper-on-target.sh` — Mac: curl published helper on target
- `scripts/bootstrap-admin-on-target.sh` / `bootstrap-operator-on-target.sh` /
  `bootstrap-default-license-on-target.sh` — optional product-owned bootstrap
- `scripts/verify-target.sh` / `verify-client-access.sh` / `verify-artifact-access.py`

**Shared + report**

- `scripts/common.sh` / `scripts/config_query.py`
- `scripts/summarize-release-run.py`

## Workflow

Local tests and coverage are separate from deployment. Run `make verify-api`
explicitly from appliance-release (forwards to appliance-code), or append
`--verify-local` to either release command to run that suite before deployment.
The default path does not run it and installed checks require no local test
receipt. Existing source/ref, signed-artifact and installed health/API checks
remain in the deployment path. See [release API verification](../../../docs/api-release-verification.md)
for reporting rules and the installed read-only product-client check. Installed
checks also run on retained-data/upgrade paths. Bootstrap stays optional; absent
credentials produce explicit unrun authenticated checks and warning status.
Requested bootstrap and supplied verification credentials must pass their checks.

1. On the build host with `DEV_*` exported, run the three product scripts above.
2. From the Mac, prefer `run-release-from-devhost.sh` with the three configs (same three product scripts remotely).
3. Do not invent a third packaging path.
