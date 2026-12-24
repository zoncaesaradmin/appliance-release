# appliance-release

Four repositories form the Zon appliance platform.

- `appliance-code` provides backend services, API contracts, charts, catalogs, and legacy UI source.
- `appliance-ui` provides the standalone UI image used by signed releases.
- `appliance-ctl` contains `zonctl`, the installer and lifecycle controller. It validates signed release inputs, manages K3s and Helm, deploys services, handles secrets/storage, and performs health checks, upgrades, rollback, and diagnostics.
- `appliance-release` is the release orchestration and packaging layer. It builds and publishes pinned artifacts, assembles the signed offline bundle, and coordinates build/install verification.

`appliance-release` builds and signs the pinned platform and UI artifacts. `appliance-ctl` installs and operates the signed bundle.

See [PROJECT.md](PROJECT.md) for the shared functional model and working
guidelines across the four repositories.

## Build and install

Set `ZON_WS` to the absolute path containing the platform checkouts before
running cross-repository commands, for example `export ZON_WS="$HOME/ws"`.
Start with the [release loop](docs/developer-guide.md#run-an-appliance-release).
It builds, publishes, installs and verifies the signed appliance packs. An
application release stages its standalone Zonapps from the
[architecture-specific lock](configs/zonapps.lock.json). Run `make verify` for
local repository checks.

## Documentation By Machine / Use Case

- [Docs index](docs/README.md)
- [Developer guide](docs/developer-guide.md)
- [Manual bundle assembly](docs/manual-bundle-assembly.md)
- [Operator guide](docs/operator-guide.md)
- [Artifact registry](docs/artifact-registry.md)
- [LAN DNS](docs/lan-dns.md)
- [Security model](docs/security-model.md)
- [Architecture and boundaries](docs/architecture-and-boundaries.md)
- [Historical release plan](docs/archive/release-plan.md)
- [Third-party notices](NOTICES.md)
- [Changelog](CHANGELOG.md)
