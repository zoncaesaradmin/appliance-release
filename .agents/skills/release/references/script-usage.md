# Appliance Release Script Usage

Okay these exports you enable first and then run the script with the three config
files:

```bash
# LAN Artifact Server (offline tooling + publish / install / seed — DEV_*)
export DEV_REGISTRY=artifact-dns-1.appliance.internal
export DEV_REGISTRY_USER=admin
export DEV_REGISTRY_TOKEN='...'
export DEV_REGISTRY_TLS_VERIFY=false
export DEV_IMAGE_REPO=development-container
export DEV_IMAGE_NAME=dev-build
# Bare latest is auto-suffixed to latest-${build_flow.target_arch} (e.g. latest-amd64).
export DEV_IMAGE_TAG=latest
# Online tooling inputs (skill maps ONLINE_* → DEV_* when mode=online)
export ONLINE_REGISTRY=ghcr.io
export ONLINE_IMAGE_REPO=zoncaesaradmin/development-container
export ONLINE_IMAGE_NAME=dev-build
export ONLINE_IMAGE_TAG=latest
export ONLINE_REGISTRY_USER=zoncaesaradmin
export ONLINE_REGISTRY_TOKEN='...'
export ONLINE_REGISTRY_TLS_VERIFY=true
export APPLIANCE_BUILD_SUDO_PASSWORD='<set in your shell>'
export APPLIANCE_TARGET_SUDO_PASSWORD='<set in your shell>'
export APPLIANCE_FIRST_ADMIN_PASSWORD='<set in your shell>'
export APPLIANCE_FIRST_OPERATOR_PASSWORD='change-me-after-install'
```

When the command is run from a non-interactive `bash` process, the release
scripts also look for a direct assignment of the requested secret in
`~/.zshrc`, `~/.bashrc`, and `~/.bash_profile` (in that order). They do not
source those files. Keep secrets in the environment when possible; startup
file lookup supports simple `export NAME=value` or `NAME=value` assignments
without executing arbitrary shell code.

Notes:

- Pass three configs explicitly:
  `--config` (Mac), `--build-publish-config`, `--install-config`.
  Start from `references/config.devhost.example.yaml`,
  `references/config.build-publish.example.yaml`, and
  `references/config.install.example.yaml` (see `references/config.example.yaml`
  for the overview). Scripts do **not** invent operational defaults — required
  keys must appear in their role file (fixed lab values are fine in YAML).
- `build_flow.mode` must be `online` or `offline` (exactly one source policy).
- Production delivery: use `build_flow.appliance_packs: all`. The complete set is
  foundation, app-stack, storage-network, deviceuser, and std-llm
  (architecture is `build_flow.target_arch`, required; no default). Open WebUI
  is a separate opt-in pack (`open-webui`; requires `std-llm` or `acc-llm`) and
  is not part of `all`. Add it for chat-showcase SKUs.
  Installation selects required packs from the chosen profile's capabilities.
- Bundled offline name for the tooling image is fixed as `registry.local/dev-build`.
- Local build-host path inputs such as `*_image_archive_source` are rejected.
  K3s: online from GitHub releases; offline from the LAN files API
  (`https://$DEV_REGISTRY/api/v1/files/k3s/$K3S_VERSION/…`).
- Do **not** put a `build_flow.product_publish` block in config. Signed-bundle
  distribution is the fixed product sequence
  `bootstrap-build-host.sh` → `build-full-bundle.sh` → `publish-release.sh`
  (normally the LAN files API via `bundle_store`). For the first appliance only,
  `bundle_store.mode: static_http` copies into a build-host document root; serve
  it with `python3 -m http.server` and switch back after the appliance files API
  is healthy. Service image push defaults live in appliance-code
  `build/service-image.mk` (`SERVICE_IMAGE_*` / `DEV_REGISTRY`).
- On the build host (product), that is the only sequence. The skill remotes the
  same three scripts. Bootstrap and build always use sudo via the skill
  (`APPLIANCE_BUILD_SUDO_PASSWORD`).
- `APPLIANCE_FIRST_ADMIN_PASSWORD` is used when `install.bootstrap_admin` is
  true (first-admin bootstrap + Mac-side API verification).
- `APPLIANCE_FIRST_OPERATOR_PASSWORD` is used only when
  `install.bootstrap_operator` is true. The freshly bootstrapped administrator
  creates the configured operator through `POST /api/v1/operators`; the
  password is never stored in YAML, Git, release artifacts, logs, or metadata.
- First-admin bootstrap and client verify are **off by default** in minimal
  configs (`install.bootstrap_admin: false`). Set `install.bootstrap_admin: true`
  to run them. Username comes from `install.bootstrap_admin_username`; password
  from `APPLIANCE_FIRST_ADMIN_PASSWORD`.
- Test operator bootstrap is **off by default**. Set
  `install.bootstrap_operator: true` together with
  `install.bootstrap_operator_username` and `install.bootstrap_admin: true` to
  create the operator after administrator bootstrap. The step is idempotent,
  runs only during fresh-install finalization, and keeps an existing username
  unchanged.
- Default/base license accept is also **off by default**. Set
  `install.enable_default_license: true` to accept the base/free entitlement after
  install (stage `bootstrapDefaultLicense`). Without that, licensing stays
  unresolved until an admin imports a license or accepts base entitlement in
  the UI. Install never requires a license file or online entitlement checks.
- Set `install.appliance_profile` in the config, or omit it to default to `core`.
  Profile is **install-time only**: it selects which modules are activated on
  the target. Packaging produces the selected product pack set (Artifact Server,
  DNS, host-packages for mdns+wifi-ap, and build-host tooling).
- Day-to-day entry is `run-release-from-devhost.sh` with only
  `--config`, `--build-publish-config`, and `--install-config`; add
  `--force-application-refresh` only when an already-installed embedded-etcd
  appliance must reapply the signed workload images even though the bundle
  version and release ID are unchanged. Add
  `--clean-reinstall-preserve-data` for an explicit portable clean reinstall:
  it aligns the running appliance with the selected signed release, captures a
  fenced encrypted recovery set, verifies restore compatibility and all server
  reset preflights, then reinstalls and restores the declared appliance data. It takes no additional install configuration and
  is mutually exclusive with application refresh. Stage selection is by which
  paths you pass (no `build_flow.skip` / `install.skip`). After
  public install, `install.bootstrap_admin` / `install.enable_default_license`
  and verify stages run; `report.final_ok` prints `OK run`.
- Host mDNS and Wi-Fi AP packages are always in the signed bundle and staged
  at install; enable them day-2 via Admin UI/API after first admin login (not
  via install config flags).
- Set `install.appliance_name` and `install.dns_zone` (both required) for the
  internal appliance identity. When `channel-integrations` is enabled, also
  set `install.public_origin` to the application HTTPS origin and optionally
  set `install.channel_integration_origin` to the separate channel webhook
  origin. If omitted, the channel origin falls back to `public_origin` for
  compatibility. Optional `install.provider_origin` / `install.operator_origin`
  override audience origins, including HTTPS ports. Empty values are forwarded
  unchanged for zonctl to resolve; release does not derive audience hostnames.
  LAN/IP and the default appliance FQDN share the public host with explicit
  `/provider/login` and `/operator/login` paths. The same inputs apply during
  stage/finalize, application refresh and coordinated upgrade. Set
  `install.tls_termination` to `cloudflare` (local named
  tunnel) or `traefik` (direct TLS). These origins are not derived from the
  internal FQDN.
- Control-plane **namespace** and **deployment name** are product-fixed, not
  install YAML: namespace `ace-control` (`zonctl` `defaultChartNamespace`) and
  deployment `controlplane` (chart `appliance-control-plane` fullname /
  `app.kubernetes.io/name`). Do not set `install.kubernetes_namespace` or
  `install.control_plane_deployment` (rejected). Bootstrap scripts use the
  same constants.
- Release-side install helpers also add the target host's current
  `hostname.local` as an extra TLS SAN automatically, so the existing host
  name can be used for mDNS-friendly lab access without changing
  `install.appliance_name`.
- Optional `install.image_pull_registry` teaches K3s/containerd to pull from a
  private LAN registry (`registries.yaml`). Bundle preload stays primary.
  The public-helper install path (`run-install-via-public-helper-on-target.sh`
  → local `scripts/install-release.sh` scp'd to the target →
  `zonctl install --image-pull-registry*`) applies this when set. Lab installs
  use the local repo helper so this wiring cannot silently lag a stale
  published copy; the signed bundle still downloads from the distributor.
  Typical shape reuses LAN `DEV_*`:
  `registry_env: DEV_REGISTRY`, `username_env: DEV_REGISTRY_USER`,
  `token_env: DEV_REGISTRY_TOKEN`, `tls_verify_env: DEV_REGISTRY_TLS_VERIFY`.
  Export those env vars on the Mac before install. Do not set literal
  `install.image_pull_registry.registry` (rejected). Also applied from install
  YAML: `dns_zone`, `additional_tls_sans_csv`, `tls_cert_file`,
  `tls_key_file`, `tls_secret_name`, and `bundle_download_dir`.
  For a coordinated embedded-etcd upgrade, the target's existing K3s registry
  is preserved; any configured `install.image_pull_registry` override is
  ignored for that operation.
- For a cloud target that cannot reach the LAN Artifact Server, set
  `install.bundle_transport: devhost_scp`. The release runner copies the
  collected, signed export to a run-specific `/tmp` directory on the target,
  uses the same helper through a local `file://` source, and removes that
  temporary copy plus its download/extraction work directory after
  stage/finalize. The default `distributor` transport is unchanged for LAN
  installs.
  The SSH alias may be the EC2 public address; before staging, the runner
  discovers the address assigned to the target's local interface and uses it
  for the embedded-etcd inventory and K3s node identity.
  Omit the block for preload-only.
- Publish always uses the appliance file API on `DEV_REGISTRY`
  (`https://$DEV_REGISTRY/api/v1/files/appliance/<version>/<arch>/`). Token/TLS reuse
  `DEV_REGISTRY_TOKEN` / `DEV_REGISTRY_TLS_VERIFY`. Optional config overrides:
  `registry_env`, `token_env`, `tls_verify_env`, `files_path`, or a `base_url`
  that already ends in the files path. `static_http` / SSH publish was removed.
- For advanced extra SANs beyond the derived FQDN and the automatic
  `hostname.local` SAN, use `install.additional_tls_sans_csv` in the config.
  For a public cloud certificate, use the protected `install.tls_cert_file`
  and `install.tls_key_file` paths (plus optional `install.tls_secret_name`);
  the SAN setting does not modify that public certificate or provide its key,
  so it is not a substitute for those fields.
- Geo-Zone snapshots are enabled at install time with `install.geo_snapshot`. Set `consumer: true` for the existing application-core profile to consume the configured published Geo prefix without local authoring. With consumer mode enabled, `sync_interval` defaults to `24h`; the appliance keeps its last applied local dataset when the source is unavailable.
  Supply the S3-compatible `endpoint`, `bucket`, `region`, optional `prefix`,
  and a protected mode-0600 `credentials_file` containing only
  `{"accessKey":"...","secretKey":"..."}`. The runner transfers that
  descriptor over SSH, creates `geo-snapshot-credentials` in `ace-app-geo`,
  overlays the non-secret Helm values, and removes the temporary file. These
  settings are deliberately absent from the signed bundle, so changing the
  target bucket does not require rebuilding the release.
- The bundle flow always packages the complete offline host package super-set
  (`mdns` + `wifi-ap` capabilities) by exporting debs on the build host for the
  selected OS baseline (`ubuntu/24.04/amd64/*.deb`, etc.). The signed tree is
  `host-packages/`; zonctl stages packages at install; enable mDNS / Wi-Fi AP
  day-2 via Admin UI/API.

## 1. Full Flow

Use this for the normal end-to-end workflow. CLI options are the three config
paths only; stage switches sit next to the stage they control.

```bash
/Users/zoncaesar/ws/appliance-release/.agents/skills/release/scripts/run-release-from-devhost.sh \
  --config /abs/path/to/lab-devhost.yaml \
  --build-publish-config /abs/path/to/lab-build-publish.yaml \
  --install-config /abs/path/to/lab-install.yaml
```

Minimal lab day-to-day switches (spread across the three files):

```yaml
# lab-devhost.yaml
build_host: { alias: zonsys@… }
target_host:
  # One server or three servers; never two.
  alias: zonsys@192.168.1.151
report:
  final_ok: true

# lab-build-publish.yaml (excerpt)
release:
  version: 0.1.0
# …release_workspace, bundle_store, full build_flow…

# lab-install.yaml (excerpt)
install:
  bootstrap_admin: true
  enable_default_license: true
  appliance_profile: storage-landns
```

See the three `references/config.*.example.yaml` files for the full schemas.

The release runner stages the bootstrap K3s server and, for three-server
inventories, two signed server peers, then finalizes product charts only after the Kubernetes
and embedded-etcd gate passes. Interrupted stage/finalize runs are rerunnable
with the same inventory. When a different release is already installed, it
selects the coordinated bootstrap-only workload upgrade: K3s must remain at
the signed installed version, all inventory endpoints/nodes must be healthy,
and Helm applies atomically without deleting namespaces or PVCs.

- **Step 1** `buildPublish` — build and publish on the build host
- **Step 2** `install` — stage the bootstrap target
- **Step 2a** `clusterStageFinalize` — stage both peer servers and finalize
  only after the direct-API/embedded-etcd gate passes
- **Step 2b–2d** bootstrap admin (if `install.bootstrap_admin`), optional test
  operator (if `install.bootstrap_operator`), default license (if
  `install.enable_default_license`), target verify, client/API verify from the Mac
- **Step 3** `report` — summarize the run

The three role configs remain separate; command-line path presence selects
build/publish and install/verify. Local tests and coverage run only when
`--verify-local` is supplied, or through standalone `make verify-api`. The loop
runs the requested suite once per attempt before commit/push and forwards its
completed result to the child runner before any build/install remote operations.

- write a final aggregate report to
  `.run/appliance-release/<timestamp>/metadata/release-report.json` and
  `.run/appliance-release/<timestamp>/release-report.md`

Reports include elapsed stage time, source/cache policy, actual unpacked-tree
reuse versus archive extraction decisions, and failure recovery state. Build-host
timings travel in the existing build receipt. Devhost journals retain prior
attempt boundaries while summaries describe the current attempt. These
measurements do not change cache identity, artifact verification or source policy.

At the start of every fresh build/publish, the skill prunes prior directories under
`.run/appliance-release` on the Mac (cwd) and
`$remote_build_root/.run/appliance-release` on the build host so multi-GB
validation copies from earlier runs cannot fill the disk. The uploaded worker
config and registry authentication are scoped to the build root as well.

After a successful full e2e (`--build-publish-config` and `--install-config`,
install + verify + report all succeeded), `run-release-from-devhost.sh` also
deletes leftover build-host work so disk is freed immediately, not only at the
next build:

- `$remote_build_root/.run/appliance-release` (skill validation copies)
- `$remote_build_root/release/.run/appliance-release` (if the worker used that cwd)
- `$remote_build_root/repos/appliance-code/.run` (packaging OCI intermediates)
- `$remote_build_root/workspace` and `$remote_build_root/artifacts`

The release checkout, git repos, `export/`, and third-party freeze cache stay.
The Mac/devhost `.run` report directory is kept. Failed runs and build-only
invocations do not clean the build host.

The wrapper writes the release-flow metadata and report on success and also
best-effort on phase failure, so failed runs should still leave a useful
handoff report in the run directory.

For development-time target debugging, set `install.preserve_failed_state: true`
to forward zonctl's explicit debug mode to the target. In that mode, failed
install/upgrade attempts are left in place for inspection instead of being
rolled back automatically.

## 2. Build And Publish Only

From the Mac (preferred):

```bash
bash .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config /abs/path/to/lab-devhost.yaml \
  --build-publish-config /abs/path/to/lab-build-publish.yaml
```

On the build host with skill YAML (after repo sync / env export):

```bash
bash .agents/skills/release/scripts/build-and-publish.sh \
  --local \
  --build-publish-config ~/.config/appliance-release/build-publish.yaml \
  --release-version 0.1.0
```

Or run the product scripts directly (no skill YAML):

```bash
bash scripts/bootstrap-build-host.sh
bash scripts/build-full-bundle.sh
bash scripts/publish-release.sh
```

`build-and-publish.sh` is a thin local worker: resolve YAML → three product
scripts → collect/validate artifacts. It does not SSH and does not own
packaging pin defaults (those live in `scripts/build-full-bundle.sh`).

After copied release-input and bundle metadata are available, the worker
validates required product artifacts and `extraOCIImages[]` entries against the
final bundle manifest. Required runtime
checks include the control-plane image, the separate appliance UI image, and
the appliance Helm chart. For runtime OCI images, the copied release-input
`imageReference` must also match the final bundle manifest `imageReference`,
so the image imported on the target is the same image Helm will deploy.
The final bundle's `configuration/values.yaml` is also checked so
`image.repository/tag/digest` and `ui.image.repository/tag/digest` resolve to
those same control-plane and UI image references.
Required release-input evidence checks include the configuration schema,
compatibility metadata, checksums, SBOM, provenance, notices, and tests.
`registry.local/dev-build` must appear in digest-pinned `extraOCIImages[]`
evidence. Digests in config refs are advisory; the build derives the platform
manifest digest from each OCI archive. The validation log is written to
`.run/appliance-release/<timestamp>/logs/release-artifact-validation.json`.

## 3. Install On Target Only

Use this when the release is already published and you want only the install step.

```bash
/Users/zoncaesar/ws/appliance-release/.agents/skills/release/scripts/run-install-via-public-helper-on-target.sh \
  --config /abs/path/to/lab-devhost.yaml \
  --build-publish-config /abs/path/to/lab-build-publish.yaml \
  --install-config /abs/path/to/lab-install.yaml
```

This script:

- reads the target's durable installed receipt before choosing the lifecycle
  operation; it never runs `zonctl uninstall` or `factory-reset` automatically
  unless an explicit `--clean-reinstall-preserve-data` or
  `--clean-reinstall-discard-data` workflow was selected
- starts a fresh stage/install when no installed receipt exists
- resumes stage/finalize idempotently when the installed release version and
  release ID match the incoming bundle
- selects the coordinated `zonctl upgrade` path when the version or release ID
  differs, preserving namespaces and persistent volumes
- fails closed when an existing `zonctl` installation has a missing or invalid
  lifecycle receipt, and requests the qualified migration/recovery workflow
- preflights published helper/bundle/checksum URLs from the **target** (LAN DNS),
  not the Mac
- downloads the published package on the target with HTTP `curl` against
  the resolved bundle-store base URL (Mac only orchestrates SSH)
- fails closed if that URL's host resolves to the target itself
  (usually `/etc/hosts` from a prior install that reused the distributor name)
- verifies checksums
- extracts the bundle on the target host
- runs the selected signed lifecycle operation through the coordinator
- passes `--appliance-name` / `--dns-zone` so zonctl derives the FQDN used for
  TLS, canonical origin, and the registry realm
- automatically includes the target host's current `hostname.local` as an
  extra TLS SAN for mDNS-friendly access
- can include more DNS and IP certificate identities with repeatable
  `--tls-san` flags or `install.additional_tls_sans_csv`
- uses the first-admin password from env only for a fresh install bootstrap

## 4. Verify Target Only

Use this after install if you want only target-side verification.

```bash
/Users/zoncaesar/ws/appliance-release/.agents/skills/release/scripts/verify-target.sh \
  --config /abs/path/to/lab-devhost.yaml \
  --install-config /abs/path/to/lab-install.yaml \
  --build-publish-config /abs/path/to/lab-build-publish.yaml \
  --run-dir /abs/path/to/run-dir
```

This script checks:

- `zonctl status`
- `zonctl verify`
- pod health with `kubectl get pods -A`
- installed-state version info
- a smoke check from the target host itself
- the browser UI home route returning the expected appliance UI shell when `client_verification.base_url` or `verification.ui_home_command` is configured
- support bundle collection on failure


## 5. Verify Client/API Only

Use this from the Mac if the appliance is already installed and reachable.

```bash
/Users/zoncaesar/ws/appliance-release/.agents/skills/release/scripts/verify-client-access.sh \
  --install-config /abs/path/to/lab-install.yaml \
  --run-dir /abs/path/to/run-dir
```

This script checks API access from the Mac against `client_verification.base_url`
(typically `https://<appliance_name>.<dns_zone>` for landns). The Mac usually
does **not** use the appliance as a recursive DNS server, so when
`run-release-from-devhost.sh` provides `target_host.alias` as `user@IPv4`,
client verify maps the FQDN with `curl --resolve` / a forced connect IP. You can
also set `client_verification.connect_ip` or pass `--connect-ip`.

The login username comes from `client_verification.username` when explicitly
configured. Otherwise it follows `install.bootstrap_admin_username`, with
`admin` retained only as the final legacy fallback.

This script checks:

- `POST /api/v1/auth/login`
- `GET /api/v1/auth/session`
- `GET /api/v1/users`
- writes a clear request log for each API call with method, full URL, sanitized headers, and sanitized POST body fields
- keeps the response body and response headers in separate log files

Notes about MCP access:

- `/mcp` is primarily intended for authenticated external MCP clients such as
  CLI tools, desktop clients, agent runtimes, and automation.
- Browser pages served from the appliance UI origin can call `/mcp`
  directly, but cross-origin browser tools are intentionally restricted by the
  control-plane origin check.
- A browser-based tool such as MCP Inspector should normally connect through
  its own local proxy instead of calling the appliance `/mcp` URL directly
  from a `localhost` page.

## 6. Config Files

Start from the three role examples linked from:

```bash
.agents/skills/release/references/config.example.yaml
```

Day-to-day paths are usually home-dir copies such as `~/lab-devhost.yaml`,
`~/lab-build-publish.yaml`, and `~/lab-install.yaml` — not a single merged
repo config file.

Do not use a global skill symlink here. The single place to look is the
repo-local skill path: `.agents/skills/release/scripts`.

## 7. Live Release Local Repo Preflight

Both devhost entrypoints prepare the four checkouts: commit changes, synchronize
the UI contract, advance both signed pins and push the selected branches.
`release.update_source_pins: false` uses the existing committed source pair.

`run-build-and-publish-on-build-host.sh` uses `ZON_WS` to locate the four checkouts. It transfers the committed release
and installer checkouts and the pinned platform and UI revisions over SSH.
The build host receives shallow Git checkouts with the exact selected commits.
The preflight rejects uncommitted build-affecting changes in the release and
installer checkouts.

Local-only changes such as `docs/`, `.cursor/` and `.run/` only log a warning and
does not block. To force-continue with build-affecting dirty files (knowing the
remote will still ignore them):

```bash
# Use release.update_source_pins: false for a pinned replay.
APPLIANCE_RELEASE_ALLOW_DIRTY=1 \
  .agents/skills/release/scripts/run-release-from-devhost.sh \
  --config /abs/path/to/devhost.yaml \
  --build-publish-config /abs/path/to/build-publish.yaml \
  --install-config /abs/path/to/install.yaml
```

Release and installer commits ahead of `origin/<ref>` still fail preflight.
The loop pushes all four selected branches to their Git origins before invoking
this runner. The build host receives the UI commit selected by the signed pin
through the SSH transfer.

## 8. Simplest Day-To-Day Usage

Most days, this is enough:

```bash
export DEV_REGISTRY_USER=zoncaesaradmin
export DEV_REGISTRY_TOKEN='...'
export APPLIANCE_BUILD_SUDO_PASSWORD='<set in your shell>'
export APPLIANCE_TARGET_SUDO_PASSWORD='<set in your shell>'
export APPLIANCE_FIRST_ADMIN_PASSWORD='<set in your shell>'

/Users/zoncaesar/ws/appliance-release/.agents/skills/release/scripts/run-release-from-devhost.sh \
  --config /Users/you/lab-devhost.yaml \
  --build-publish-config /Users/you/lab-build-publish.yaml \
  --install-config /Users/you/lab-install.yaml
```

Secrets stay in the Mac shell; role YAMLs hold only non-secret settings.
`--force-application-refresh` is an explicit in-place workload refresh: it
selects `zonctl upgrade --application-only`, refreshing the `ace-control`
control-plane and every application-owned Deployment in `ace-control`,
`ace-core`, `ace-apps`, and enabled `ace-app-geo`. K3s, infrastructure
Helm releases, host infrastructure, and persistent data are preserved; it never runs
`zonctl uninstall` or `factory-reset`. It requires an existing valid
embedded-etcd installation; a missing or invalid lifecycle receipt still fails
closed. `report.final_ok: true` prints `OK run` after verification succeeds.

`--clean-reinstall-preserve-data` is the explicit portable recovery-backed clean
reinstall path. With no configured version it uses the installed version and
builds the selected signed source inputs. If the signed release ID or version
differs, the normal retained-data upgrade runs first so backup and restore use
the same release. The runner collects the export on the devhost, captures the
full portable recovery set with `--portable-recovery --keep-writers-fenced`,
verifies the off-host copy and the actual signed restore inputs, and preflights
`factory-reset` against every enrolled server before retiring storage. Finalize
restores the verified set and identity keys before application writers start.
The encrypted set, protected key, signed export and journal remain on the
devhost. On interruption rerun the same command to resume the recorded release,
recovery set and reset/finalize phase. Existing provider, customer, admin and
operator identities are restored; normal account/license bootstrap is skipped.

Before packaging, the runner checks that the selected source revisions exist.
The signed-source file determines the platform and UI commits. The
build/publish receipt records the actual platform revision so installed API
checks use the corresponding contract.
