# kube-vip
The pinned kube-vip runtime provides an optional IPv4 LAN ingress address.
The seed exports the original platform manifest and compressed layers into an
OCI archive and publishes the archive to the appliance files API. This avoids
layer recompression through container storage, which changes the digest.
Both online and offline packaging verify the same upstream platform digest.
The appliance deploys kube-vip only when the operator configures a reserved LAN VIP.
