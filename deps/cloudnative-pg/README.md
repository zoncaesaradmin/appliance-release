# CloudNativePG platform inputs

`TARGET_ARCH=amd64 make seed-build-deps` seeds the pinned operator, PostgreSQL
16.16/PostGIS 3.7.0 operand and original operator Helm archive to the LAN cache.
`TARGET_ARCH=arm64` seeds the arm64 OCI manifests and the same verified chart.
Platform packaging selects the same operator and operand for every fresh
embedded-etcd inventory. The compatible K3s version is seeded by the normal
platform-inputs package.

Online packaging uses the same immutable upstream sources. Offline packaging
fetches only the seeded chart and architecture-specific OCI references. The
chart SHA-256 is verified on both paths. The operand is the PostgreSQL-major,
PostGIS-version and Debian-distribution match for the existing local database.
