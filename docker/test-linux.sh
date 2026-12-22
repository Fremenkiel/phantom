#!/usr/bin/env bash
set -euo pipefail

# Docker's overlay filesystem (and macOS bind mounts) cannot be relied on for
# reflinks. Keep templates, Zig's test directories, and /tmp on one Btrfs mount.
image=/var/tmp/phantom-btrfs.img
work=/mnt/phantom
cleanup() {
    # The shell must leave the filesystem before it can be unmounted.
    cd /
    mountpoint -q /tmp && umount /tmp
    mountpoint -q "$work" && umount "$work"
    rm -f "$image"
}
trap cleanup EXIT

truncate -s 4G "$image"
mkfs.btrfs -q "$image"
mkdir -p "$work"
mount -o loop "$image" "$work"
mkdir -p "$work/repo" "$work/tmp"
chmod 1777 "$work/tmp"
mount --bind "$work/tmp" /tmp

# Copy the working tree, including uncommitted changes, but never reuse host
# database files or build caches (which may be from another OS/architecture).
tar -C /source \
    --exclude='./.git' --exclude='./.zig-cache' --exclude='./zig-out' \
    --exclude='./test/postgres' --exclude='./test/clickhouse' \
    --exclude='./.clickhouse' --exclude='./data' \
    -cf - . | tar -C "$work/repo" -xf -
chown -R tester:tester "$work/repo"
cd "$work/repo"

# PostgreSQL refuses to initialize or run as root.
runuser -u tester -- bash -euo pipefail -c '
    zig version
    make setup-db
    make test
'
