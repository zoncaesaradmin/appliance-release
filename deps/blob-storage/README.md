# blob-storage

The foundation pack uses MinIO RELEASE.2025-05-24T17-08-30Z with the pinned
Zon read-only audit patch. The original server can delete dangling object
metadata before checking `dryRun`. The patch preserves that metadata, reports
the drive state of bucket checks, requires every non-healing drive during a
dry-run walk and includes persistent bucket metadata in the deep audit.

`pins.env` locks the upstream commit and source checksum, patch checksum, Go
compiler, per-architecture binary, OCI manifest and complete archive. The
same source builder is used by online release packaging and LAN seed
preparation. Both architectures produce a non-root scratch image, with the
corresponding upstream source, patch and build recipe in the layer. The
installer consumes the signed OCI archive offline.

To seed the files API:

```bash
TARGET_ARCH=amd64 make -C deps/blob-storage release
TARGET_ARCH=arm64 make -C deps/blob-storage release
```

Each release uploads the exact verified archive to
`blob-storage/${MINIO_RELEASE}/${TARGET_ARCH}/blob-storage-image.tar`.
Offline packaging verifies both the whole archive checksum and manifest digest
before accepting it. Online packaging builds that same archive using the
pinned public source and Go module checksums. Existing frozen archives from the
original version have a different fingerprint.

The installer checks the reviewed patch identity on all three servers before
starting a read-only deep redundancy audit. Upgrade of the existing provider
on retained storage requires a separately coordinated maintenance/recovery
procedure with all shards verified before another member is restarted.
