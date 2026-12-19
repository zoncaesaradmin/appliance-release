# Developer guide

Use the release loop to build the platform, include the reviewed Zonapps, sign
and publish the appliance packs, and install and verify them on an Ubuntu
target. Use [make verify](#local-verification) for local checks.

## Run an appliance release

On the workstation, set `ZON_WS` to the absolute directory containing
`appliance-release`, `appliance-code`, and `appliance-ctl`. Use the build/publish
configuration to select the separate build host workspace. Start with these
three configuration examples:

| Config | Owns |
| --- | --- |
| [Devhost](../.agents/skills/release/references/config.devhost.example.yaml) | Build host, target host, SSH and report locations |
| [Build and publish](../.agents/skills/release/references/config.build-publish.example.yaml) | Release version, target architecture, delivery packs, dependency source and bundle store |
| [Install](../.agents/skills/release/references/config.install.example.yaml) | Appliance profile, instance name, origins, bootstrap and installed verification |

For an AMD64 application appliance with both mini-apps, set
`build_flow.target_arch: amd64`, select
`foundation,app-stack,provider-stack,geo-stack` in
`build_flow.appliance_packs`, and use the `application-core` install profile.
Omit `build_flow.mini_app_input_dir` to use the checked-in release lock. Match
the architecture to the build and target configuration. Use separate remote
build roots for concurrent builds. See the
[application profile install settings](channel-integration-install.md).

Choose one build-host dependency source:

| `build_flow.mode` | Inputs |
| --- | --- |
| `online` | Pinned public upstream dependencies and the Zonapp GitHub release assets |
| `offline` | Pinned dependencies and identical Zonapp assets mirrored to the LAN Artifact Server |

For offline mode, seed the LAN using the configured architecture and mirror
the apps when their lock entries change. The build fails if a pinned input is
missing or fails validation. The build mode only selects input sources. The
same scripts package both modes. See [offline build dependencies](offline-build-deps.md).

Run from the workstation:

```sh
export ZON_WS="$HOME/ws"
bash "$ZON_WS/appliance-release/.agents/skills/release/scripts/run-release-loop.sh" \
  --config "$HOME/lab-devhost.yaml" \
  --build-publish-config "$HOME/lab-build-publish.yaml" \
  --install-config "$HOME/lab-install.yaml"
```

The loop can commit and push changes in the three platform repositories. Review
those diffs before starting. For a clean reinstall on a disposable lab target,
append `--clean-reinstall-discard-data`. This erases the target's appliance
data. On a fresh host, the normal command installs directly. Installed checks
run by default. Add `--verify-local` to run the separate product API tests and
coverage as part of the loop. See [verification](api-release-verification.md)
and the [operator guide](operator-guide.md) for target procedures.

The build exports `appliance-<version>-<pack>-<arch>.tar.gz`, a release index,
and the signing public key under `RELEASE_WORK_ROOT/export/`. Publish normally
uses `bundle_store.mode: appliance_files` and serves releases by version and
architecture under `/api/v1/files/appliance/<version>/<arch>/`. When
bootstrapping the first Artifact Server, use `bundle_store.mode: static_http`
for a temporary LAN-served build-host export. The install profile selects packs
from the release index based on the profile's capabilities.

## Stage a developer kit release

Set `ZON_WS` to the absolute path containing `appliance-code`,
`appliance-release`, and `zonity-website`. The kit release script and the
website staging target both require it. Commit the kit changes and
`mini-apps/kit/VERSION` in `appliance-code`, and use a clean checkout at the
commit to release. Install the kit build dependencies with Node.js 22 or later.

```sh
export ZON_WS="$HOME/ws"
npm ci --prefix "$ZON_WS/appliance-code/services/controlplane-ui"
bash "$ZON_WS/appliance-release/scripts/release-zonapp-kit.sh"
```

Omit `--version` to use the committed version in `appliance-code`. To select
a different release version for that commit, pass `--version MAJOR.MINOR.PATCH`.
The command calls the website's `stage-app-kit` target, verifies the archive
and checksum, updates the Developers page, and refreshes `$ZON_WS/zonapp-kit`
from those exact bytes. Its `RELEASE.json` records the release version, source
commit, and archive checksum. Standalone app builds use `KIT` to point to any
extracted kit. Use the same path as `kit_dir` for app release preparation.

Review and commit the website page, archive, and checksum for the normal
website deployment. The command stages those changes locally.

## Ship reviewed mini-apps in a regular appliance release

Run the app preparation command once when the apps going into your appliance
release have changed. Copy the [mini-app config example](../configs/mini-apps.example.yaml),
set `kit_dir` to the extracted [Zonapp Kit](https://zonity.in/developers/), and
list the local Git checkouts under `apps`, keyed by manifest ID. Set `ZON_WS`
for the command. Kit and checkout paths are relative to that root, or can be
absolute paths or start with `~/`.

```yaml
kit_dir: zonapp-kit
apps:
  water-can: zonapp-water-can
  monthly-fee: zonapp-monthly-bills
```

The command selects the newest stable GitHub release with all three assets for
the configured architecture. It verifies the remote source tag, so you can
reuse a published release while your local checkout is on an older version or
has local edits. It rejects an automatic selection below the current lock for
that architecture.

To publish changes to a single-file app, bump `info.version` in `openapi.json`,
commit the changes, and run the same command from a clean checkout. Use a kit
that supports `x-application`. The kit derives the app manifest from the
OpenAPI title and version and the `x-application` metadata. It exports the
published contract without the extension. For an existing two-file app, bump
`app.json`. The build copies that version into the packaged OpenAPI document.
A committed version newer than the latest complete release for the architecture
is built from `HEAD`.
The script pushes the matching release tag. The app's GitHub
`origin` must allow publishing tags and releases, and the published assets must
be readable by the release tooling. For a one-off pin, an app entry can still
use `path` and `ref` with a local Git tag, branch, or commit hash.

```sh
time bash scripts/prepare-zonapps.sh \
  --mini-app-config "$HOME/ec2-mini-apps.yaml" \
  --build-publish-config "$HOME/ec2-build-publish.yaml"
```

Set `GITHUB_TOKEN` or `GH_TOKEN` in the workstation environment. The command
uses the configured architecture and runs `make package` from committed source
when an app needs a build. Building the Go apps requires Go, Node.js, and a
running Linux Podman engine. Day-to-day testing still uses the app's fixture
gateway and `make test`.

The command publishes the app source tag and the OCI archive, OpenAPI contract,
and release descriptor as release assets in each app's GitHub repository.
Existing assets are reused after verifying their bytes. For an offline
appliance build, the command also mirrors and verifies the selected assets
using the LAN registry environment variables named in the build/publish
config. It then updates [`configs/zonapps.lock.json`](../configs/zonapps.lock.json)
with the version, full source commit, and all three SHA-256 checksums. The
appliance-release Git repo tracks the lock for these artifacts. Apps you
didn't select and the other architecture keep their current pins. The lock
update stays uncommitted.

Verified copies of the OCI archive, OpenAPI document and release descriptor
are available under `artifacts/zonapps/<app-id>/v<version>/<arch>/` in the
appliance-release checkout. These local copies are ignored by Git.

Review the lock diff before running the regular appliance release. The loop
commits and pushes the lock along with your other platform release changes.
Leave `build_flow.mini_app_input_dir` unset so the build host uses that lock.

```sh
time bash .agents/skills/release/scripts/run-release-loop.sh \
  --config "$HOME/ec2-devhost.yaml" \
  --build-publish-config "$HOME/ec2-build-publish.yaml" \
  --install-config "$HOME/ec2-install.yaml"
```

For **qualification before publishing**, use the same release loop with a
unique candidate release version and `release.publish_latest_alias: false`.
Set `build_flow.mini_app_input_dir` to an absolute directory on the build host
outside the release workspace. Put only the matching
`<app-id>.oci.tar`, `<app-id>.release.json`, and `<app-id>.openapi.json` for
each app there. This directory supplies the entire candidate app selection.
Use a disposable target and test both audience screens. Run `zonctl verify`
for the recorded image pin, readiness, ingress, claim and storage ownership.
Exercise the app's authorized actions, account isolation and persistence as
applicable. The [Water Can](https://github.com/zoncaesaradmin/zonapp-water-can)
and [Monthly Bills](https://github.com/zoncaesaradmin/zonapp-monthly-bills) repos
contain their functional smoke steps.

## Local verification

Run `make verify` in each edited platform repository. Use
[manual bundle assembly](manual-bundle-assembly.md) only when debugging
assembly or checking the product-bundle fixture locally. The normal loop and
the lower-level tools assemble the same signed pack format.
