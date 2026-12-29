# CloudNativePG candidate inputs

`TARGET_ARCH=amd64 make seed-build-deps` seeds the pinned operator, PostgreSQL
16.16/PostGIS 3.7.0 operand and original operator Helm archive to the LAN cache.
`TARGET_ARCH=arm64` seeds the arm64 OCI manifests and the same verified chart.
The current singleton release does not select these artifacts. The initial
CNPG qualification build selects K3s `v1.36.8+k3s1` explicitly; seed those K3s
inputs with `TARGET_ARCH=amd64 K3S_VERSION_OVERRIDE=v1.36.8+k3s1 make -C deps/platform-inputs release`.

Online packaging uses the same immutable upstream sources. Offline packaging
fetches only the seeded chart and architecture-specific OCI references. The
chart SHA-256 is verified on both paths. The operand is the PostgreSQL-major,
PostGIS-version and Debian-distribution match for the existing local database.
