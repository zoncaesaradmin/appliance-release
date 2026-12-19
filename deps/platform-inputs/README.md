# platform-inputs

Seeds the K3s binary, K3s air-gap image archive, and Helm tarball for
`TARGET_ARCH` to the appliance files API. Set `TARGET_ARCH` to `amd64` or `arm64`.

Arch-scoped layout (preferred):

- `/api/v1/files/k3s/v1.30.4+k3s1/${TARGET_ARCH}/k3s`
- `/api/v1/files/k3s/v1.30.4+k3s1/k3s-airgap-images-${TARGET_ARCH}.tar.zst`
- `/api/v1/files/helm/v3.21.1/helm-v3.21.1-linux-${TARGET_ARCH}.tar.gz`
- `/api/v1/files/helm/v3.21.1/helm-v3.21.1-linux-${TARGET_ARCH}.tar.gz.sha256sum`

Legacy amd64 compatibility path (still published when `TARGET_ARCH=amd64`):

- `/api/v1/files/k3s/v1.30.4+k3s1/k3s`
