# Developer guide

Use the release loop to build the platform, include the reviewed Zonapps, sign
and publish the appliance packs, and install and verify them on an Ubuntu
target. Use [make verify](#local-verification) for local checks.

## Run an appliance release

Keep `appliance-release`, `appliance-code`, and `appliance-ctl` in adjacent
checkouts on the machine running the release loop. Start with these three
configuration examples:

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

Run from `appliance-release`:

```sh
bash .agents/skills/release/scripts/run-release-loop.sh \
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

## Ship reviewed mini-apps in a regular appliance release

The [Zonapp lock](../configs/zonapps.lock.json) selects Water Can and Monthly
Bills for `amd64`. Its `arm64` list is empty pending qualification. The
[public Zonapp Kit](https://zonity.in/developers/) is the starting point for app
authors.

1. **Build and review the submission.** Keep app source in its own repo. Test
   the declared audiences with the kit fixture, review the source and browser
   code, and check route ownership and runtime UID/GID. Package the image,
   descriptor, and scoped OpenAPI together. Use the same architecture as the
   candidate appliance.
2. **Publish the tested revision.** Tag the tested source commit and publish
   three GitHub release assets named `<app-id>-<arch>.oci.tar`,
   `<app-id>-<arch>.release.json`, and `<app-id>-<arch>.openapi.json`. The
   descriptor's version must match the release tag. Use a new version for
   changed bytes.
3. **Update the lock.** Pin the repo, version, full source commit, and SHA-256
   of each file for the intended architecture. For offline builds run
   `make mirror-zonapps TARGET_ARCH=amd64` from a connected machine with the
   configured LAN files API credentials. Repeat with `TARGET_ARCH=arm64` when
   that selection is qualified. Mirroring checks the pinned bytes.
4. **Run the appliance release.** Select the application packs and omit
   `build_flow.mini_app_input_dir`. The build stages the locked inputs,
   validates them again during product export, signs the app catalog into
   `foundation`, and puts the pinned images in `app-stack`. The installer
   preloads those images and configures Helm from the signed catalog. The target
   needs no access to GitHub or the app repositories.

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
