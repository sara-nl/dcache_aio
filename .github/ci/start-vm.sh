#!/bin/bash
# Start a fresh AlmaLinux, Debian or Ubuntu VM with QEMU/KVM, for testing dcache_aio.sh in CI.
#
# Usage: start-vm.sh <almalinux|debian|ubuntu> <version> <work directory>
# Versions: AlmaLinux 9 and 10, Debian 12 and 13, Ubuntu 24.04 and 26.04.
#
# Downloads the latest official cloud image, checks it against the published
# checksum, and boots it with cloud-init. When this script returns, the VM is
# reachable with: ssh -F <work directory>/ssh_config vm
# The user is the default user of the image, with sudo without password.

set -euo pipefail

os="$1"
version="$2"
workdir="$3"

case "$os $version" in
    "almalinux 9"|"almalinux 10")
        base_url="https://repo.almalinux.org/almalinux/${version}/cloud/x86_64/images"
        image="AlmaLinux-${version}-GenericCloud-latest.x86_64.qcow2"
        checksums=CHECKSUM
        checksum_command=sha256sum
        vm_user=almalinux
        ;;
    "debian 12"|"debian 13")
        case "$version" in
            12) codename=bookworm ;;
            13) codename=trixie ;;
        esac
        base_url="https://cloud.debian.org/images/cloud/${codename}/latest"
        image="debian-${version}-genericcloud-amd64.qcow2"
        checksums=SHA512SUMS
        checksum_command=sha512sum
        vm_user=debian
        ;;
    "ubuntu 24.04"|"ubuntu 26.04")
        base_url="https://cloud-images.ubuntu.com/releases/${version}/release"
        image="ubuntu-${version}-server-cloudimg-amd64.img"
        checksums=SHA256SUMS
        checksum_command=sha256sum
        vm_user=ubuntu
        ;;
    *) echo "Unsupported OS or version: $os $version" >&2; exit 1 ;;
esac

mkdir -p "$workdir"
cd "$workdir"

echo "Downloading $image"
curl --fail --silent --show-error --location --output "$image" "$base_url/$image"
curl --fail --silent --show-error --location --output "$checksums" "$base_url/$checksums"
# AlmaLinux and Debian write "<sum>  <file>", Ubuntu "<sum> *<file>"; the command reads both.
grep -E "^[0-9a-f]+ [ *]${image//./\\.}\$" "$checksums" | "$checksum_command" --check

# A disk on top of the image, with room for dCache, its pools and the packages
qemu-img create -q -f qcow2 -F qcow2 -b "$image" disk.qcow2 30G

ssh-keygen -q -t ed25519 -N "" -f id_ed25519
cat > user-data <<EOF
#cloud-config
ssh_authorized_keys:
  - $(cat id_ed25519.pub)
EOF
cat > meta-data <<EOF
instance-id: dcache-aio-ci
local-hostname: dcache-aio-ci
EOF
cloud-localds seed.iso user-data meta-data

cat > ssh_config <<EOF
Host vm
    HostName 127.0.0.1
    Port 2222
    User $vm_user
    IdentityFile $workdir/id_ed25519
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    LogLevel ERROR
    ConnectTimeout 5
    ServerAliveInterval 30
EOF

# The script needs at least 2 CPUs and 2 GB memory. A GitHub runner has 4 CPUs and 16 GB.
echo "Starting the VM"
qemu-system-x86_64 \
    -enable-kvm -cpu host -smp 2 -m 4096 \
    -drive file=disk.qcow2,if=virtio \
    -drive file=seed.iso,if=virtio,format=raw \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
    -device virtio-net-pci,netdev=net0 \
    -display none -serial file:serial.log \
    -daemonize -pidfile vm.pid

echo "Waiting for ssh"
for ((i = 0; i < 60; i++)); do
    if ssh -F ssh_config vm true 2> /dev/null; then
        break
    fi
    sleep 5
done
if ! ssh -F ssh_config vm true; then
    echo "The VM is not reachable with ssh. Last lines of the console:" >&2
    tail -n 50 serial.log >&2
    exit 1
fi

echo "Waiting for cloud-init to finish"
ssh -F ssh_config vm cloud-init status --wait > /dev/null
ssh -F ssh_config vm grep PRETTY_NAME /etc/os-release
