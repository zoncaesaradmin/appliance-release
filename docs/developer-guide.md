# Developer Guide

## Ship reviewed mini-apps in a regular appliance release

An appliance build that includes `app-stack` automatically stages the
[locked mini-app selection](../configs/zonapps.lock.json) for its target
architecture. The initial `amd64` selection contains [Water Can v0.1.0](https://github.com/zoncaesaradmin/zonapp-water-can/releases/tag/v0.1.0)
and [Monthly Bills v0.1.0](https://github.com/zoncaesaradmin/zonapp-monthly-bills/releases/tag/v0.1.0).
The `arm64` selection is empty until `arm64` builds are qualified.

1. Publish the tested OCI archive, release descriptor, and scoped OpenAPI as
   versioned GitHub release assets. Use the app ID from its manifest and
   name the assets `<app-id>-<arch>.oci.tar`, `<app-id>-<arch>.release.json`,
   and `<app-id>-<arch>.openapi.json`. Tag the tested source commit.
2. Record the release version, full source commit, and SHA-256 of all three
   files in `configs/zonapps.lock.json`. Use a new release tag for changed bytes.
3. For offline build hosts, mirror the selected releases once per changed lock
   from a connected machine with the LAN `DEV_REGISTRY`, `DEV_REGISTRY_TOKEN`,
   and `DEV_REGISTRY_TLS_VERIFY` settings. The token needs `files.read` and
   `files.write`. Repeating the command verifies existing assets.

   ```sh
   make mirror-zonapps TARGET_ARCH=amd64
   ```

4. Run the regular release workflow with `build_flow.mini_app_input_dir`
   omitted. Online builds fetch from GitHub. Offline builds fetch the same
   files from the LAN Artifact Server and fail if a locked file is missing
   or has a different checksum.

For an in-place upgrade to a new version, set `release.supported_upgrade_sources`
to the comma-separated exact installed versions you intend to support. The
build signs this list into the bundle and `zonctl` checks it before upgrading.

The foundation pack signs the app selection, and `app-stack` carries the
images. `zonctl` installs them from the signed packs. Target appliances need
no GitHub connection or app download. Operators still manage offering
availability through the platform.

## Qualify a new or updated mini-app in a fresh-install candidate

### Give the developer the kit

Send developers to [Zonity Developers](https://zonity.in/developers/) for the
public download, SHA-256 checksum, and quickstart. The archive includes the
complete authoring and fixture test walkthrough. To publish a new version, run
`make stage-app-kit KIT_VERSION=<new-version>` in `zonity-website` with the
intended `appliance-code` revision checked out alongside it. The website README
describes how to publish the archive and checksum through a website PR.

Agree on the app ID, numeric runtime UID/GID and target architecture with the
developer. The developer builds in their own workspace and submits three
files plus the matching source revision, build instructions, and test results.
They can do that without access to any appliance repository.

### Review and stage the submission

Review the app source and browser code, the declared session audiences and
owned routes, the image's runtime requirements, and the fixture test results.
Check for ID and UID collisions with apps already selected for the candidate.
Stage only the reviewed files on the build host. For the app ID
`example-notes`, use a directory like the one shown here.

```text
/home/zonsys/reviewed-mini-apps/example-notes-amd64/
  example-notes.release.json
  example-notes.oci.tar
  example-notes.openapi.json
```

Keep the review notes and app source outside that directory. Packaging expects
matching triples and rejects unpaired or extra files. Use an absolute path
on the build host, outside the release workspace. Submit a new archive and
descriptor together if the reviewed image changes.

### Build, sign and install the candidate

In a copy of the [build/publish config example](../.agents/skills/release/references/config.build-publish.example.yaml),
keep the configured build mode and bundle store. Merge these values for an
`amd64` candidate with the `application-core` profile.

```yaml
release:
  version: 0.1.0-example-notes-test1
  publish_latest_alias: false

build_flow:
  target_arch: amd64
  appliance_packs: foundation,app-stack,provider-stack,geo-stack
  mini_app_input_dir: /home/zonsys/reviewed-mini-apps/example-notes-amd64
```

Use a separate candidate version for each test publication. Use the
`application-core` settings in the
[install config](../.agents/skills/release/references/config.install.example.yaml),
including the lab HTTPS origin and protected Channel Integration runtime file.
If the lab uses a private CA, set `SSL_CERT_FILE` in the devhost shell to the
trusted CA file for the Python client checks. Point the
[devhost config](../.agents/skills/release/references/config.devhost.example.yaml)
at a prepared build host and a disposable Ubuntu target. Run the existing
workflow from the release checkout.

```sh
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config "$HOME/mini-app-devhost.yaml" \
  --build-publish-config "$HOME/mini-app-build-publish.yaml" \
  --install-config "$HOME/mini-app-install.yaml"
```

If reusing the disposable target, append `--clean-reinstall-discard-data` to
factory-reset it before this fresh-install test. The flag discards appliance
data.

The build rechecks the app's OpenAPI namespaces and audience sessions, OCI
manifest digest, archive checksum, architecture and numeric user. It signs
the selection in the foundation pack and carries the pinned image in
`app-stack`. The installer preloads the image from that signed pack. Online
and LAN-seeded builds use the same reviewed inputs. An operator using the
manual build path supplies the same directory as `ZON_MINI_APP_INPUT_DIR` to
`scripts/build-full-bundle.sh`.

On the installed target run `sudo zonctl verify` and inspect the app's recorded
image pin, readiness, ingress, bound claim and directory ownership. Sign in as
each declared audience and open the app from its workspace. Check that the API
rejects anonymous and wrong-audience requests, and confirm account isolation
and persistence after a pod restart for apps with durable data.

### Qualify the standalone Monthly Bills app

Build the OCI archive, release descriptor, and scoped OpenAPI together from
the separate `zonapp-monthly-bills` repository. Add that reviewed submission to
`build_flow.mini_app_input_dir` and leave the compiled app selection empty.
Use the signed application profile on a clean supported Ubuntu appliance.

1. Check that both workspaces show **Monthly Bills** under **Mini apps**.
   Confirm the pinned image, ready workload, bound claim and directory
   ownership with `zonctl verify`.
2. Enable the Monthly Bills offering as an operator. Sign in as an
   administrator of an internal provider linked to the test Zonity and
   request participation. Preview the member roster and issue a bill.
3. Sign in as a billed member in the customer workspace. Check the bill and
   its amount, then record a payment reference in the provider workspace.
   Confirm the customer sees the updated status. Check that an anonymous
   session, the wrong audience and another customer cannot read that bill.
4. Restart the Monthly Bills workload and confirm the bill and payment
   persist. For an omission candidate, override the lock with a review
   directory containing only Water Can. Confirm the Monthly Bills app and
   routes are absent and verify the provider workspace and Water Can.

Audience: developer machine, build machine, or CI runner.

This page is the canonical starting point for working on
`appliance-release`. If you are operating a target Ubuntu host, use
[operator-guide.md](operator-guide.md) instead.

## What This Repo Owns

- bundle assembly
- final release signing
- publish/distribution helpers
- packaging automation that consumes `appliance-code` and `appliance-ctl`

If you need to change the `zonctl` source, work in `appliance-ctl`, not here.

## Repo Boundary

- `appliance-code` owns product artifacts such as the control-plane
  chart, schema, and signed `release-input`
- `appliance-ctl` owns the `zonctl` source, tests, and binary
- `appliance-release` owns packaging automation, bundle assembly
  workspace setup, signing material generation, and final bundle
  composition

## Day-To-Day Loop

```bash
make verify
bash ./scripts/build-full-bundle.sh
make product-bundle CONFIG=/abs/path/to/product-bundle.env
make clean
```

Use `make verify` before committing. It runs the local repo checks that
do not require a real host or a full product bundle, and finishes with
`make clean`.

For a completely local non-production smoke run with generated placeholders:

```bash
make product-bundle CONFIG="$(pwd)/configs/product-bundle.sample.env"
```

## Build-host modes: fully online or fully offline

Exactly **two** modes for third-party / tooling inputs — one policy for *all*
of them. Not a mix of GHCR-here / LAN-there.

| Mode | Config / flag | Inputs |
|---|---|---|
| Online | `build_flow.mode: online` / `OFFLINE_BUILD=0` | Public internet; tooling via unified `DEV_*` (mapped from `ONLINE_*`) |
| Offline | `build_flow.mode: offline` / `OFFLINE_BUILD=1` | LAN only after `TARGET_ARCH=amd64 make seed-build-deps`; tooling is already `DEV_*` |

The skill (or hand-run) **unifies once** into `DEV_*` + `OFFLINE_BUILD`. After
that, `build-full-bundle.sh` / `bootstrap-build-host.sh` / appliance-code
`Makefile` share one path — no `ONLINE_*` branching in packaging. There is no
separate `OFFLINE_*` env family: offline and LAN are the same `DEV_*` values.

Publish resolves `bundle_store` separately: steady-state `appliance_files`
uses LAN `DEV_*`; first-appliance `static_http` copies into a build-host HTTP
document root. Packaging source mode remains independently online or offline.

See [offline-build-deps.md](offline-build-deps.md) and
`references/config.build-publish.example.yaml`.

### Offline seed (prerequisite for offline mode)

Seeds every `deps/*` package into the LAN Artifact Server (including
`dns`/coredns, `inference`/ollama, and `development-container`/`dev-build`).
Both online and offline packaging must work for each of those pins.

**`dev-build` dual publish:** `TARGET_ARCH=amd64 make seed-build-deps` updates the LAN copy only.
After changing `deps/development-container`, also publish manually to GHCR so
online packaging and `appliance-code` local service builds (`make dev-shell`,
control-plane / UI images, …) stay current. Exact commands:
[`deps/development-container/PACKAGE.md`](../deps/development-container/PACKAGE.md).

```bash
export DEV_REGISTRY=artifact-dns-1.appliance.internal
export DEV_REGISTRY_USER=admin
export DEV_REGISTRY_TOKEN=...
export DEV_REGISTRY_TLS_VERIFY=false
export DEV_IMAGE_REPO=development-container
TARGET_ARCH=amd64 make seed-build-deps
```

### Online bundle (hand-run — DEV_* already unified to GHCR)

```bash
TARGET_ARCH=amd64 \
DEV_REGISTRY=ghcr.io \
DEV_IMAGE_REPO=zoncaesaradmin/development-container \
DEV_IMAGE_NAME=dev-build DEV_IMAGE_TAG=latest \
DEV_REGISTRY_USER=... DEV_REGISTRY_TOKEN=... \
bash ./scripts/build-full-bundle.sh
# For publish-release.sh, point DEV_* at the LAN Artifact Server (bundle_store).
```

### Offline bundle (hand-run — DEV_* already unified to LAN)

```bash
TARGET_ARCH=amd64 \
OFFLINE_BUILD=1 \
DEV_REGISTRY=... DEV_IMAGE_REPO=development-container \
DEV_REGISTRY_USER=... DEV_REGISTRY_TOKEN=... DEV_REGISTRY_TLS_VERIFY=false \
bash ./scripts/build-full-bundle.sh
```

## Which Workflow To Use

- Normal CI/build-machine path:
  use the next section of this guide
- Manual low-level bundle debugging:
  [manual-bundle-assembly.md](manual-bundle-assembly.md)
- Target-host install / upgrade / reset:
  [operator-guide.md](operator-guide.md)

## Normal Build / CI Path

This is the supported end-to-end release build flow. Prefer the skill config
`build_flow.mode: online|offline` (see
`.agents/skills/release/references/config.build-publish.example.yaml`).

**Online** (hand-run; unify to DEV_* first):

```bash
DEV_REGISTRY=ghcr.io \
DEV_IMAGE_REPO=zoncaesaradmin/development-container \
DEV_IMAGE_NAME=dev-build DEV_IMAGE_TAG=latest \
DEV_REGISTRY_USER=<github-username> \
DEV_REGISTRY_TOKEN=<PAT with read:packages> \
bash ./scripts/build-full-bundle.sh
```

**Offline** (after seed; DEV_* = LAN):

```bash
OFFLINE_BUILD=1 \
DEV_REGISTRY=artifact-dns-1.appliance.internal \
DEV_IMAGE_REPO=development-container \
DEV_REGISTRY_USER=... \
DEV_REGISTRY_TOKEN=... \
DEV_REGISTRY_TLS_VERIFY=false \
bash ./scripts/build-full-bundle.sh
```

Optional: `PRODUCT_VERSION=…` overrides `configs/default-product-version`.

In offline mode, K3s / Helm / CRDs / host-packages / the pinned cloudflared
host connector come from the LAN files API.
Online mode uses public upstreams for those same pins (K3s from GitHub, Helm
from get.helm.sh). Files API / LAN build-cache stay off when `OFFLINE_BUILD=0`.

The `DEV_*` tooling image (`dev-build`) builds product images on the build host
only. It is **not** packaged into the appliance. Each release exports signed
deliverables under `RELEASE_WORK_ROOT/export/` according to `APPLIANCE_PACKS`
(default `all`):

- `appliance-${PRODUCT_VERSION}-foundation-${TARGET_ARCH}.tar.gz` (foundation; always included)
- `appliance-${PRODUCT_VERSION}-storage-network-${TARGET_ARCH}.tar.gz` (when selected)
- `appliance-${PRODUCT_VERSION}-deviceuser-${TARGET_ARCH}.tar.gz` (when selected)
- `appliance-${PRODUCT_VERSION}-std-llm-${TARGET_ARCH}.tar.gz` (when selected)
- `appliance-${PRODUCT_VERSION}-acc-llm-${TARGET_ARCH}.tar.gz` (when selected instead of std-llm)
- `release-index.yaml` (install contract: `architecture`, packs built this run, full
  `capabilityPacks` map, and a snapshot of `profiles → capabilities` from the
  product profiles catalog). `install-release.sh` derives optional packs as
  `capabilityPacks[cap]` for each capability on the selected profile — it does
  not hardcode profile→pack tables.

```bash
# Default: build and stage every pack
bash ./scripts/build-full-bundle.sh

# Optional: build every delivery pack (the default).
APPLIANCE_PACKS=all bash ./scripts/build-full-bundle.sh
```

Delivery packs describe available software, not enabled functionality:

| Delivery pack | Contents |
|---|---|
| `foundation` | Core appliance services, including file storage |
| `storage-network` | Artifact Server/registry |
| `deviceuser` | Host-agent, device-user components, and LAN DNS |
| `std-llm` | Standard inference (Ollama); architecture from `TARGET_ARCH` |
| `acc-llm` | Accelerated inference (vLLM, GPU required); architecture from `TARGET_ARCH` |

Profiles enable capabilities; the signed index derives delivery requirements
from the package catalog. For example, `storage-landns` needs foundation +
`storage-network` + `deviceuser`. Service image contents and
profile capability lists are unchanged by this packaging split.

That script:

- sources stable defaults from `configs/product-bundle.ci.env`
- uses the current `appliance-release` checkout as the driver repo
- clones or refreshes `appliance-code` and `appliance-ctl`
  (with `OFFLINE_BUILD=1` / `USE_LOCAL_CHECKOUTS=1`, uses synced local trees)
- packages OCI/host payloads under one source policy: public upstreams (online)
  or LAN only (offline; seed with `TARGET_ARCH=amd64 make seed-build-deps` first)
- asks `appliance-code` to build `release-input-${PRODUCT_VERSION}.tar.gz`
- assembles and verifies the final signed bundle
- exports the delivery files into `RELEASE_WORK_ROOT/export`

Outputs:

- `${RELEASE_WORK_ROOT}/workspace/out/appliance-${PRODUCT_VERSION}-foundation` (foundation pack dir)
- `${RELEASE_WORK_ROOT}/workspace/out/appliance-${PRODUCT_VERSION}-app-stack` (application services pack dir)
- `${RELEASE_WORK_ROOT}/export/appliance-${PRODUCT_VERSION}-foundation-${TARGET_ARCH}.tar.gz`
- `${RELEASE_WORK_ROOT}/export/appliance-${PRODUCT_VERSION}-storage-network-${TARGET_ARCH}.tar.gz` (when storage-network pack selected)
- `${RELEASE_WORK_ROOT}/export/appliance-${PRODUCT_VERSION}-deviceuser-${TARGET_ARCH}.tar.gz` (when deviceuser pack selected)
- `${RELEASE_WORK_ROOT}/export/appliance-${PRODUCT_VERSION}-std-llm-${TARGET_ARCH}.tar.gz` (when std-llm pack selected)
- `${RELEASE_WORK_ROOT}/export/appliance-${PRODUCT_VERSION}-acc-llm-${TARGET_ARCH}.tar.gz` (when acc-llm pack selected)
- `${RELEASE_WORK_ROOT}/export/release-index.yaml`
- `${RELEASE_WORK_ROOT}/export/release-signing.pub`

Product packaging always exports the complete host package super-set
(`mdns` + `wifi-client` + `wifi-ap`) for the selected `OS_VERSION` baseline under
`ubuntu/<version>/${TARGET_ARCH}/*.deb` on the build host (apt download during export).
That tree is copied into signed `host-packages/`. Foundation installation
delivers mDNS support for local appliance discovery; the selected appliance
profile enables it through `lan-discovery`. Wi-Fi services remain off until
an administrator enables them through host APIs (with PSK supplied for Wi-Fi
AP).
Optional `COMPONENT_CACHE_DIR` enables fingerprint-based reuse
of component outputs (Phase C); assemble and sign always re-run.

Optional durable **third-party freeze** (`THIRD_PARTY_FREEZE_ROOT` +
`THIRD_PARTY_FREEZE_MODE`, or `build_flow.third_party_freeze` in build-publish
config) stores upstream packaging archives across product rebuilds. Populate with
`TARGET_ARCH=… make freeze-third-party`. See `docs/offline-build-deps.md`.

## One-Time Build Host Bootstrap

Because `appliance-code` builds the control-plane image inside its shared dev
container, the Linux build host needs the Podman / registry bootstrap once:

```bash
export DEV_REGISTRY_USER=<github-username>
export DEV_REGISTRY_TOKEN=<PAT with read:packages>
bash ./scripts/bootstrap-build-host.sh
```

## Config-Driven Build Path

If you already have a fully written env file, run:

```bash
make product-bundle CONFIG=/path/to/product-bundle.env
```

Start from these templates if you want examples:

- `configs/product-bundle.ci.env`
- `configs/product-bundle.sample.env`

## Publish A Built Release

One product sequence on the build host (after `DEV_*` and `RELEASE_WORK_ROOT`
are set). For CI, prefer the Makefile trigger from the repo root:

```bash
make build-and-publish
```

That runs bootstrap → build → publish and aborts on the first failure.
The same leaf scripts, if you prefer to call them by hand:

```bash
bash ./scripts/bootstrap-build-host.sh
bash ./scripts/build-full-bundle.sh
bash ./scripts/publish-release.sh
```

`publish-release.sh` publishes the packs listed in `export/release-index.yaml`.
The `foundation` pack is mandatory; the installer rejects any profile whose
capability packages are absent from that release.

Publish uploads to:

`https://$DEV_REGISTRY/api/v1/files/appliance/<version>/<arch>/`

Optional: `bash ./scripts/publish-release.sh --latest-alias` also
uploads under `appliance/latest/<arch>/`. Each architecture has its own
index, checksums, and signing key. `PRODUCT_VERSION` defaults from
`configs/default-product-version`.

Use the same release-loop command for both architectures. Set
`build_flow.target_arch` to `amd64` or `arm64` to match every target. The
installer checks the target architecture before a reset and selects the matching
bundle directory. For simultaneous builds on one host, use separate
`release_workspace.remote_build_root` directories.

For the first online appliance build, before an appliance files API exists,
publish to a temporary build-host HTTP root:

```bash
export PUBLISH_MODE=static_http
export PUBLISH_PUBLIC_BASE_URL=http://192.168.1.152:28081
export PUBLISH_STATIC_ROOT=/home/zonsys/releases
export RELEASE_WORK_ROOT=/home/zonsys/appliance-build
bash ./scripts/publish-release.sh
python3 -m http.server 28081 --directory /home/zonsys/releases
```

This produces URLs under
`http://192.168.1.152:28081/appliance/<version>/<arch>/`. Keep this temporary server
LAN-restricted. Once the artifact-server appliance is installed and healthy,
seed it and use `bundle_store.mode: appliance_files` for subsequent releases.

The published `install-release.sh` helper takes a required
`--appliance-name` and optional `--appliance-profile` (default `core`). Other
values are product defaults stamped at publish or set near the top of the
script for rare overrides.

For the target-host runbook itself, see
[operator-guide.md](operator-guide.md).

## Real Bundle Targets

`assemble-bundle` and `verify-bundle` use an external `zonctl` binary for
producing and verifying a signed extracted bundle:

```bash
BUNDLE_CONFIG=/abs/path/to/bundle-assembly.json make assemble-bundle
BUNDLE_DIR=/abs/path/to/bundle PUBLIC_KEY=/abs/path/to/release-signing.pub make verify-bundle
```

By default these targets look for `../appliance-ctl/bin/zonctl`. If
your binary lives elsewhere, set `ZONCTL_BINARY=/abs/path/to/zonctl`.

## Lower-Level Targets

If you need to debug a specific stage, these targets still exist:

- `make init-bundle-workspace`
- `make verify-bundle`

## Before Merging Changes

1. Run `make verify`.
2. Run `make product-bundle CONFIG="$(pwd)/configs/product-bundle.sample.env"`
   if you changed packaging flow and want a full local smoke test.
3. If you changed bundle examples or config shape, review the generated
   workspace files and JSON examples.
4. If you changed `zonctl`, validate those changes in `appliance-ctl`.

### Inference package naming

The inference capability is `inference`; a release selects exactly one runtime
package (`std-llm` or `acc-llm`). Product architecture is `TARGET_ARCH` /
`build_flow.target_arch` (one build = one arch), not part of the pack ID.
`all` keeps the standard Ollama package. Explicit selections use
`std-llm` or `acc-llm`, for example
`APPLIANCE_PACKS=foundation,std-llm`; `all` includes `std-llm`. Generated
assembly config is `bundle-assembly.std-llm.json`, and the archive is
`appliance-${PRODUCT_VERSION}-std-llm-${TARGET_ARCH}.tar.gz`. Regenerate old
assembly configs and publish the matching signed metadata and release index
with the renamed packs. Profiles resolve capabilities through the signed
metadata catalog.

The runtime Service, API, and image-reference contract retain their inference
names. Model weights are acquired separately after installation and are not
placed in the appliance pack. `deps/inference` still seeds the same pinned
Ollama and vLLM engine inputs for offline packaging. `acc-llm` wraps the pinned
vLLM image for `TARGET_ARCH` with the appliance model manager; a usable GPU is
required at install. The cross-repository design is in
`appliance-code/docs/inference-capability-phasing.md`.
