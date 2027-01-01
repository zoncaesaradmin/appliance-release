# Hermes appliance automation

The Hermes host is the automation runner for small, repeatable appliance
day-2 operations. The runner is deliberately kept on Hermes (`192.168.1.152`)
and streams commands over the existing SSH connections:

```text
Hermes (152) ──SSH──> build host (151) ──push──> artifact server (156)
       └────SSH + streamed sudo script────> appliance target (155)
```

Nothing is installed on the target. A failed target rollout restores the
previous image automatically.

## One-time install on Hermes

From a workstation with this repository checked out, copy only the runner to
the Hermes host:

```bash
scp scripts/hermes/appliance-run \
  zonsys@192.168.1.152:/home/zonsys/.local/bin/appliance-run
ssh zonsys@192.168.1.152 \
  'chmod 0750 /home/zonsys/.local/bin/appliance-run'
```

The protected sudo password file belongs only on Hermes:

```text
/home/zonsys/.config/zon-appliance-automation/secrets/target-default.sudo
```

It must be owned by `zonsys` and mode `600`. The runner reads it only to feed
`sudo -S` on the target; it never puts the password in an argument or log.

## Generic image refresh workflow

Run directly on Hermes:

```bash
/home/zonsys/.local/bin/appliance-run image-refresh --service ui --source-ref main
```

The old `ui-refresh --source-ref main` form remains a compatibility alias.

Multiple services can be refreshed in one ordered run:

```bash
/home/zonsys/.local/bin/appliance-run \
  image-refresh \
  --service ui,channel-integration,offering-svc,provider-svc \
  --source-ref main
```

The runner holds one lock and writes one log for the run. Services are built
and rolled out in the order given; it stops on the first failure, while earlier
successful rollouts remain deployed.

The build host needs clean checkouts of `appliance-code` and `appliance-ui`.
The runner builds `ui` with `make image` in `appliance-ui` using Buildah. It
builds backend services with their existing `image-local` targets in
`appliance-code`. Set `APPLIANCE_BUILD_REPO` on Hermes to override the
build-host platform checkout path. The UI checkout defaults to the sibling
`appliance-ui` directory. Set `APPLIANCE_UI_BUILD_REPO` to override it.
Build inputs for the UI follow the standalone repository's Makefile.

`--source-ref` is resolved in each service's source repository. Use
`--ui-source-ref REF` when the standalone UI is on a different branch or
revision from the backend. The chosen UI ref needs the standalone build
files at its root. Use `--dry-run` to print the checkout and ref for each
service.

The same command supports the currently deployed code-backed services:

```bash
/home/zonsys/.local/bin/appliance-run image-refresh --service controlplane
/home/zonsys/.local/bin/appliance-run image-refresh --service geo-data-api
/home/zonsys/.local/bin/appliance-run image-refresh --service host-agent
/home/zonsys/.local/bin/appliance-run image-refresh --service channel-integration
/home/zonsys/.local/bin/appliance-run image-refresh --service identity
/home/zonsys/.local/bin/appliance-run image-refresh --service offering-svc
/home/zonsys/.local/bin/appliance-run image-refresh --service provider-svc
/home/zonsys/.local/bin/appliance-run image-refresh --service artifact-server
/home/zonsys/.local/bin/appliance-run image-refresh --service dns-server
/home/zonsys/.local/bin/appliance-run image-refresh --service inference-manager
/home/zonsys/.local/bin/appliance-run image-refresh --service open-webui-gateway
```

Each service is an allowlisted mapping to its checkout, source directory, image name,
Kubernetes namespace, deployment, and container. The workflow verifies a clean
build checkout, fetches the requested ref on 151, builds only that service,
pushes an immutable digest to 156, and updates the mapped deployment on 155.
It waits for rollout completion and rolls back the old image if the new pod
does not become ready. Normal signed bundles preload images and use
`imagePullPolicy: Never`; this targeted workflow switches the selected
deployment to `IfNotPresent` so the registry digest can be pulled, while
restoring the previous policy if the rollout fails.

Geo-Zone has two code-backed refresh targets: use `ui` for the Geo editor and
registry pages, and use `geo-data-api` for the Geo API. The API target builds
the `services/controlplane` image because it contains the `/geo-data-api`
binary, then rolls only the `geo-data-api` deployment in `ace-app-geo`; it
does not restart the `controlplane` deployment. The pinned Geo PostGIS image
is intentionally not part of this day-2 refresh.

For an appliance that cannot reach the LAN registry, use archive transport:

```bash
/home/zonsys/.local/bin/appliance-run \
  image-refresh \
  --service geo-data-api \
  --source-ref main \
  --transport archive \
  --target ubuntu@13.201.68.202
```

Archive transport creates an OCI image archive on the build host, streams it
through Hermes over SSH, imports it into the target's K3s/containerd image
store, and deploys the imported image by digest. The build host may use
`skopeo`, `buildah`, or `podman` for this conversion; `skopeo` is not a
separate prerequisite when the image-local toolchain already provides one of
the other two. The runner also creates the exact digest reference in
containerd before setting `imagePullPolicy: Never`, so the target does not
need registry access. Registry transport remains the default for existing LAN
targets.

The same operation can be requested through the Hermes agent, for example:

```bash
hermes -z 'Run exactly /home/zonsys/.local/bin/appliance-run image-refresh --service ui --source-ref main and report the result.'
```

Hermes should be instructed to use this allowlisted command, not to invent a
new `ssh`, `sudo`, or Kubernetes command. The runner writes logs on Hermes at
`~/.local/state/zon-appliance-automation/logs/` and serializes runs with a
lock, so overlapping refreshes are rejected.

Before streaming the deployment script, the runner probes non-interactive
`sudo`. It sends the protected password only when the target actually requires
one; passwordless or cached sudo therefore cannot accidentally interpret the
password as a shell command.

## Refresh a published mini-app package

Run on Hermes with the updated runner. The app must already be installed on
the target. Supply any valid Zonapp ID with `--app` and its published version.
By default the runner uses the GitHub repository `zoncaesaradmin/zonapp-ID`.
Use `--repository OWNER/REPO` when the app is published in a different
GitHub repository. The workstation update script supplies the published
repository automatically.

```bash
/home/zonsys/.local/bin/appliance-run zonapp-refresh \
  --app water-can \
  --version 0.1.7 \
  --target ubuntu@example-appliance
```

Hermes downloads the versioned GitHub release descriptor and OCI archive,
verifies the checksum, architecture and image digest, and streams the archive
to K3s. The appliance uses the imported digest without pulling from GitHub.
The runner refreshes the named single-replica deployment in `ace-apps-mini`
after verifying its storage contract. It restores the previous image if the
rollout fails. Apply the signed release loop for replicated Zonapps so every
eligible server receives the verified image.

The default package architecture is `amd64`. For a published ARM64 package,
set `APPLIANCE_TARGET_ARCH=arm64`. Add `--dry-run` to print the plan without
downloading the package or connecting to the target.

Use this live refresh for testing an image against the installed platform.
The installed signed bundle still records its original pin. Apply a signed
bundle containing the new version when it needs to become the installed pin.

## Configuration overrides

The defaults match the current LAN layout. For another target, set environment
variables on Hermes rather than editing the runner:

```bash
export APPLIANCE_TARGET_HOST=zonsys@192.168.1.155
export APPLIANCE_BUILD_HOST=zonsys@192.168.1.151
export APPLIANCE_REGISTRY_HOST=192.168.1.156
export APPLIANCE_SUDO_PASSWORD_FILE="$HOME/.config/zon-appliance-automation/secrets/target-default.sudo"
```

Use the signed release runner for a complete appliance release. The Hermes
runner handles targeted service and published Zonapp image refreshes.
