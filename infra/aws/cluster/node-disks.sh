#!/usr/bin/env bash
set -Eeuo pipefail

volume_device() {
  local volume=$1
  [[ "$volume" =~ ^vol-[0-9a-f]+$ ]] || return 1
  local link="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${volume//-/}"
  [[ -b "$link" ]] || return 1
  readlink -f "$link"
}

# Check the exact EBS disk identity and mountpoint, not only the filesystem
# type. A missing mount over an XFS parent must never pass readiness.
verify_mount() {
  local device=$1 target=$2 mounted fs
  mounted=$(findmnt --noheadings --mountpoint "$target" --output SOURCE) || return 1
  fs=$(findmnt --noheadings --mountpoint "$target" --output FSTYPE) || return 1
  [[ "$fs" == xfs && "$(readlink -f "$mounted")" == "$device" ]]
}

prepare_mount() {
  local device=$1 target=$2 fs size
  if mountpoint -q "$target"; then
    verify_mount "$device" "$target"
    return
  fi
  [[ ! -L "$target" ]] || return 1
  mkdir -p "$target"
  [[ -z "$(find "$target" -mindepth 1 -maxdepth 1 -print -quit)" ]] || return 1

  fs=$(blkid -s TYPE -o value "$device" || true)
  if [[ -z "$fs" ]]; then
    # Only first provisioning of the exact Terraform-selected new blank
    # disk may initialize it. On later boots an unreadable filesystem fails.
    [[ -f /etc/zon/aws/initialize-new-volumes ]] || return 1
    [[ "$(lsblk -nr -o TYPE "$device")" == disk ]] || return 1
    [[ -z "$(wipefs --no-act --noheadings "$device")" ]] || return 1
    size=$(blockdev --getsize64 "$device")
    ((size >= 8388608)) || return 1
    cmp -s -n 4194304 /dev/zero "$device" || return 1
    dd if="$device" iflag=skip_bytes,count_bytes skip="$((size - 4194304))" count=4194304 status=none | cmp -s -n 4194304 /dev/zero - || return 1
    mkfs.xfs "$device"
    fs=$(blkid -s TYPE -o value "$device")
  fi
  [[ "$fs" == xfs ]] || return 1
  mount -t xfs "$device" "$target"
  verify_mount "$device" "$target"
}

main() {
  local mode=${1:-}
  [[ "$mode" == prepare || "$mode" == verify ]] || exit 2
  local -a volumes
  mapfile -t volumes < /etc/zon/aws/volume-ids
  [[ ${#volumes[@]} == 2 ]] || exit 1
  [[ "${volumes[0]}" != "${volumes[1]}" ]] || exit 1
  if [[ "$mode" == prepare ]]; then
    for volume in "${volumes[@]}"; do
      for ((attempt=0; attempt<120; attempt++)); do
        if volume_device "$volume" >/dev/null; then break; fi
        sleep 1
      done
      volume_device "$volume" >/dev/null
    done
    prepare_mount "$(volume_device "${volumes[0]}")" /data/zon
    prepare_mount "$(volume_device "${volumes[1]}")" /data/zon/blob-storage-ha
    rm -f /etc/zon/aws/initialize-new-volumes
  fi

  verify_mount "$(volume_device "${volumes[0]}")" /data/zon
  verify_mount "$(volume_device "${volumes[1]}")" /data/zon/blob-storage-ha
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
