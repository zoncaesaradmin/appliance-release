# Developer guide

Set one workspace root for both roles. Keep the kit at `$ZON_WS/zonapp-kit`
and each app in its own checkout under the same root. Platform developers
use the same app workflow with the kit they build locally.

```sh
export ZON_WS="$HOME/ws"
```

## Stage a developer kit release

**Platform developer.** Keep `zon-api`, `zonapp-kit-src` (the `zonapp-kit`
Git checkout), `appliance-code`, `appliance-release` and `zonity-website`
under `ZON_WS`. Keep the extracted kit at `$ZON_WS/zonapp-kit`. Import your
reviewed API commit into the kit source with
`python3 scripts/import-api.py ../zon-api REF` from the kit checkout. Commit
the kit changes with the new version in `zonapp-kit-src/VERSION` and leave
that checkout clean.

```sh
bash "$ZON_WS/appliance-release/scripts/release-zonapp-kit.sh"
```

The script builds and verifies the archive, refreshes `$ZON_WS/zonapp-kit`,
and updates the Developers page, archive and checksum in the `zonity-website`
working tree. The refreshed kit is available immediately for local builds.
When you’re ready to publish the download, review and commit the page, archive
and checksum together, then push to `main` for the normal website deployment.

## Develop a Zonapp locally

**App developer, including platform developers working on an app.**
The build command below uses Zonapp Kit 1.0.7 or later.

1. **Set up the kit once.** External developers download the kit and checksum
   from the [Developers page](https://zonity.in/developers/). From the download
   directory, verify and extract the archive into the workspace.

   ```sh
   shasum -a 256 -c zonapp-kit-v1.tar.gz.sha256 &&
     mkdir -p "$ZON_WS/zonapp-kit" &&
     tar -xzf zonapp-kit-v1.tar.gz -C "$ZON_WS/zonapp-kit" --strip-components=1
   ```

   Replace the extracted directory when switching kit versions. A platform
   developer can start with the kit already staged above. For a new Go app,
   copy the kit's `starter/` example code into `$ZON_WS/example-mini-app`.
   The kit's `README.md` has the copy command and fixture tests.

2. **Build from the app repo.** Open the app's checkout and run the same
   command for Water Can, Bills or another Go app using the kit.

   ```sh
   bash "$ZON_WS/zonapp-kit/build-app.sh"
   ```

   The command defaults to AMD64. Use `--target arm64` for an ARM64 appliance.
   It tests the app, compiles against the SDK currently in the local
   kit, and writes the OCI archive, OpenAPI contract and release descriptor
   under `release/<architecture>/`. For an interactive local check, use the
   fixture instructions in the app or kit README.

3. **Commit the app changes and version together.** Bump `info.version` in
   `openapi.json` when shipping new app or SDK changes. For a legacy two-file
   app, bump `app.json`. Share the commit with the platform developer for
   integration. For a prebuilt candidate, share all three files built from
   that commit.

## Ship reviewed mini-apps in a regular appliance release

**Platform developer.** Keep clean app checkouts at the reviewed commits under
`ZON_WS`.
Create `$HOME/ec2-mini-apps.yaml` once from the
[example](../configs/mini-apps.example.yaml). It points to `zonapp-kit` and maps
each app ID to its checkout. Then run:

```sh
bash "$ZON_WS/appliance-release/scripts/prepare-zonapps.sh" \
  --mini-app-config "$HOME/ec2-mini-apps.yaml" \
  --build-publish-config "$HOME/ec2-build-publish.yaml"
```

The script builds and publishes a newer committed app version, or reuses the
latest complete release for the configured architecture. Offline mode mirrors
the assets. The script updates [the release lock](../configs/zonapps.lock.json)
for review. When you prepare a new app ID from the same repository, the new
pin replaces the earlier ID for the selected architecture unless you configured
both IDs. Set `GITHUB_TOKEN` or `GH_TOKEN` with release permission, Git
credentials that can push tags, and the registry variables for your offline build.

## Publish and refresh one Zonapp

From the workstation, select any valid Zonapp ID with its checkout at
`$ZON_WS/zonapp-ID` and give the SSH destination for Hermes and the appliance.
The app must already be installed on the target.

```sh
python3 "$HOME/ws/appliance-release/scripts/update-zonapp.py" \
  --app water-can --hermes hermes --target ubuntu@example-appliance
```

The script defaults to `$HOME/ws` and `$HOME/ec2-build-publish.yaml`. It uses
the architecture and mirror settings from the build/publish config. It creates
the mini-app selection for the selected checkout and deletes it after use.
Use the same GitHub token, Git credentials, and registry environment used by
`prepare-zonapps.sh`.

The script commits any app changes, keeps an unused app version, and increments
the patch version when new source or a new SDK requires a new release. The
publisher tests and packages the exact commit, pushes its release tag, and
updates the selected lock entry. An updated lock is committed locally when it
started clean. Before refreshing the appliance, the script pushes the app
commit to its branch on origin and verifies the remote branch contains that
exact commit. This also runs with `--publish-only` and requires Git credentials
with branch push permission. A retry with the same source and kit reuses the
published package and verifies the branch push again.

SDK changes in `zonapp-kit-src` trigger the kit release workflow.
It commits SDK changes and a patch bump when needed, refreshes the local kit,
and leaves the Developers page, archive and checksum as local changes in
`zonity-website`. `--refresh-kit` explicitly runs this path, including an app
rebuild when needed. You can publish the app using the local kit and commit
and push the website changes separately when you’re ready.

After publication, the script installs the runner on Hermes and uses the
GitHub repository from the release lock to run
`zonapp-refresh` on a single-replica development appliance. For HA, use
`--publish-only` and apply the regular signed release loop. The live update
changes the existing deployment image. The signed bundle receipt keeps its
recorded pin until a signed bundle update.

Water Can customer pricing and order totals use the appliance's offering service
and provider and customer workspaces. Ship those platform changes together in
the appliance bundle. For a component refresh on a test appliance, update
`offering-svc` before `ui`. Publishing Water Can with `zonapp-refresh` updates
only the mini-app deployment.

## Run an appliance release

**Platform developer.** Keep `appliance-ctl` under `ZON_WS` and review the
release lock after preparing the apps.
Set `release.version` in the build/publish config when assigning a new
appliance bundle version. Keep `build_flow.mini_app_input_dir` unset to use the
lock. Then run the signed release loop with your existing configs.

```sh
bash "$ZON_WS/appliance-release/.agents/skills/release/scripts/run-release-loop.sh" \
  --config "$HOME/ec2-devhost.yaml" \
  --build-publish-config "$HOME/ec2-build-publish.yaml" \
  --install-config "$HOME/ec2-install.yaml"
```

Both `run-release-loop.sh` and `run-release-from-devhost.sh` prepare the
four repositories before a fresh build. They commit pending changes in
`appliance-code`, `appliance-ctl`, `appliance-ui`, and `appliance-release`.
The UI contract is synchronized with the committed platform, both signed
source pins advance and the selected branches are pushed. The build host
receives the exact pinned sources over SSH. Review pending files in all four checkouts
before starting the loop. The loop then builds, publishes and verifies the
signed bundle on the configured target. To try the rebuilt apps on an appliance already running the same
bundle version, append `--force-application-refresh` to refresh workloads in
place. If no version is explicitly configured, the runner uses the installed
release version. The devhost checks the locked mini-apps in the configured
LAN files API before offline packaging and mirrors any missing reviewed assets.
See the [operator guide](operator-guide.md) for install modes.

For first-time setup, use the
[devhost](../.agents/skills/release/references/config.devhost.example.yaml),
[build/publish](../.agents/skills/release/references/config.build-publish.example.yaml)
and [install](../.agents/skills/release/references/config.install.example.yaml)
examples. Match the build architecture and delivery packs to the target and
install profile. Production releases use all delivery packs. See
[offline build dependencies](offline-build-deps.md) for LAN seeding.

When promoting a release, update `configs/default-product-version` and
`configs/default-supported-upgrade-sources` together. The latter lists the exact
earlier releases accepted by the default signed bundle. Candidate versions and
explicit signing-key selections continue to declare their own upgrade sources.

### Qualify a candidate on a disposable appliance

1. Set a unique candidate bundle version and `release.publish_latest_alias: false`.
   For an in-place upgrade, set `release.signing_key_dir` to the existing
   disposable key directory on the build host and `release.supported_upgrade_sources`
   to the exact installed release version.
2. Set `build_flow.mini_app_input_dir` to an absolute path outside the build-host
   release workspace. Include the OCI archive, OpenAPI contract and release
   descriptor for every app in the candidate.
3. Run the release loop against the disposable appliance. After installation,
   run `zonctl verify` and smoke-test each app.

These build/publish settings select the existing disposable key on the .151
builder and the release currently installed on .155.

```yaml
release:
  signing_key_dir: /home/zonsys/zon-ui-default.2EvyPL/build/workspace/keys
  supported_upgrade_sources: 0.1.0-signed-ui-pin.20261224022253
  publish_latest_alias: false
```

Use the installed version reported by `zonctl status` for subsequent upgrades.
Keep the key directory outside the new build's work root. The build reads the
private key in place, exports the matching public key, and writes the supported
versions into the signed manifest. Direct builds accept the same values through
`RELEASE_SIGNING_KEY_DIR` and `SUPPORTED_UPGRADE_SOURCES`.

### Update the signed platform and UI pins

Review the platform and standalone UI commits together, then update
`configs/signed-sources.env`. The UI's `openapi/PLATFORM_REVISION` must name the
pinned platform commit, and its public OpenAPI JSON must match that commit's
`docs/openapi/public/api-contract-v1.json` export. The normal release build checks out both pins and builds the
UI from `appliance-ui`. The existing UI archive input is an explicit candidate
option. Use the release revision paired with the original pins to rebuild an
older signed release.

The devhost runner stages the reviewed commits under
`$RELEASE_WORK_ROOT/sources` before packaging. Automatic promotion of the
platform and UI pair is enabled by default for both devhost entrypoints.
If the generated contracts differ, the runner uses the UI contract importer.
If the contracts already match, it only advances the UI's recorded platform
revision. The runner commits the matching pins with the release changes.
Set `release.update_source_pins: false` in the build/publish config to replay
a committed signed release without automatic source preparation.
The earlier `release.update_ui_pin` field is accepted as a compatibility alias
when the new field is absent. The mini-app lock is maintained by the separate
Zonapp publication workflow. To use another pair of synchronized checkouts, set
`build_flow.platform_source_dir` and `build_flow.ui_source_dir` to their
absolute build-host paths. Offline builders also use the LAN-seeded npm
dependency image for the UI lockfile.

## Local verification

Run `make verify` in each edited platform repository. For the separate product
API test lane, use [local API verification](api-release-verification.md).
