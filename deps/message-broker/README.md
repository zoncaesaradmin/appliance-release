# message-broker

The upstream image is pinned with its fully qualified Docker Hub name so
Podman does not depend on host-specific short-name aliases.

Seeds the pinned NATS image used by the always-on appliance JetStream message
broker. LAN tags are **arch-suffixed** so amd64 and arm64 seeds do not overwrite
each other:

`build-cache/nats:2.11.9-alpine-${TARGET_ARCH}`

Offline release builds consume that LAN reference; online builds use the same
upstream pin through the shared packaging path.

```bash
TARGET_ARCH=amd64 make -C deps/message-broker release
TARGET_ARCH=arm64 make -C deps/message-broker release
```

## Snapshot restore qualification

NATS 2.10.26 reports a misleading full-health failure after restoring a
replicated stream from a snapshot. The stream monitor flag is left unset
although its Raft group is active. The upstream fix is
[nats-server#7019](https://github.com/nats-io/nats-server/pull/7019), first
released in 2.11.6.

The appliance selects 2.11.9 following local native-broker qualification with
the exact 2.10.26 source and 2.11.9 destination binaries. The tests verify full
health on every member before any restart, restored messages and the durable
consumer acknowledgement floor, the application key/value stream, sequential
member loss, rolling upgrade and rollback. Later 2.11 patch candidates
(2.11.10, 2.11.12, 2.11.14, 2.11.16 and 2.11.17) failed the restored-stream
inventory check after sequential member restarts, so they must not replace
the qualified pin without a new passing recovery test. The 2.11 release line
is end-of-life; selection here is limited to the qualified recovery fix.

Online export and export through an isolated seeded build-cache registry
produced identical platform image references for each architecture using
the same OCI export script:

| Architecture | Previous 2.10.26 archive manifest | Qualified 2.11.9 archive manifest |
| --- | --- | --- |
| amd64 | `sha256:3efe9d3543d5feadd8f3409d69c2d9ccd65647e01905ff2dc0b3d6759d4affda` | `sha256:79959c52be0054ccd9137d308147a96fe4a87e93b3157f8e8f63c28c53c54fba` |
| arm64 | `sha256:5882acfd13cd44a7d498df470701936c947400b28475665bb9f0e0171cf93e0b` | `sha256:65ec84472d60c20ce7fc93fe50478195241bb291a3d531c382140fb3b81e1b69` |

The old amd64 reference matches the installed signed broker reference.
The new version-scoped cache tags and freeze fingerprint select the new
archives; the signed bundle manifest continues to pin the actual exported
digest consumed by Helm. To repeat the native-broker tests from appliance-ctl:

```bash
ZON_TEST_NATS_SERVER=/path/to/nats-server-2.11.9 \
ZON_TEST_NATS_SOURCE_SERVER=/path/to/nats-server-2.10.26 \
  go test ./internal/recoveryset -run '^TestNativeJetStream(Migration|VersionRollout)$' -count=1 -v
```

The installer uses the same full replication gate after provider restore as
it uses before infrastructure operations, so a misleading success cannot
release the application writer fence.
