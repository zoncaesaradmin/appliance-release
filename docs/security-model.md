# Security Model

This page describes the implemented trust, ownership, and safety rules.
For the larger historical execution plan, see
[archive/release-plan.md](archive/release-plan.md).

## Verification Chain

Everything traces back to one pinned Ed25519 public key:

1. `release-manifest.json` is schema-validated and its detached signature
   `release-manifest.sig` is verified against `--public-key`
2. every bundle artifact is verified against the digest and size recorded in
   the manifest
3. backups record per-file digests and are re-verified before restore

All of this fails closed. There is no remote fallback endpoint anywhere in the
chain.

## K3s Ownership

`internal/k3s.DecideOwnership` governs retained legacy local-host receipts.
For a current `embedded-etcd-v1` release, the staged coordinator accepts
only an empty, inventory-matched host, or its own inactive leftover unit;
it does not adopt an existing K3s service.

- no installed-state and no existing K3s service:
  fresh install
- no installed-state, no bootstrap receipt, and the K3s unit is the
  release-owned unit but is not active:
  stop that unit, remove its data directory, then fresh stage. An active
  service, or a unit this release did not write, is left in place.
- installed-state recorded and service present:
  reuse or upgrade
- installed-state recorded but service missing:
  `repair`, not fresh install
- no installed-state, K3s exists, and a prior install attempt is recorded:
  reject and point to `repair`
- no installed-state, K3s exists, and no prior install attempt is recorded:
  consider adoption

Legacy adoption behavior:

- healthy cluster with no foreign workloads:
  adopt automatically
- unhealthy cluster or cluster with foreign workloads:
  refuse unless the legacy caller explicitly uses `--force-adopt`

Zon never silently modifies a cluster it did not create when unrelated
workloads are present. `--force-adopt` is not a one- or three-server release-runner
option; migration/adoption requires its own qualified workflow.

## Redaction

`internal/redact.Redactor` scrubs registered secret values from log output and
support bundles before they are written anywhere. The scrubbing happens in the
logging and support-bundle paths themselves, not as a best-effort filter later.

## Destructive Command Confirmation

`uninstall` and `factory-reset` require explicit non-interactive confirmation
tokens before any host mutation happens.

- `uninstall` requires `--confirm <token>`
- `factory-reset` requires:
  `--confirm <token>`, `--acknowledge-data-loss`, and either a verified
  `--backup-id` or `--force-data-loss`
- The factory-reset PostgreSQL data-loss path removes the appliance database
  directory, which contains both the control-plane and Geo-Zone databases.

## Offline Operation

V1 lifecycle operation never performs a public-network call. Verification,
install, upgrade, backup, and restore all operate on:

- local files
- the local K3s API
- locally-invoked binaries such as `ctr`, `helm`, and `kubectl`
