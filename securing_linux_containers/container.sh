#!/bin/bash
set -eo pipefail

APPARMOR_PROFILE="container-launch"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ROOTFS="$PWD/ubuntu-fs"

NETNS="my-container-net"

BRIDGE="cbr0"
HOST_VETH="veth-host"
CONT_VETH="veth-cont"

SUBNET="10.0.0.0/24"
BRIDGE_IP="10.0.0.1/24"
CONT_IP="10.0.0.5/24"
GATEWAY="10.0.0.1"

CGROUP="/sys/fs/cgroup/my-container"

# Resource limits (cgroup v2)
PIDS_MAX=200            # max processes (fork-bomb protection)
MEMORY_MAX="512M"       # hard memory ceiling (OOM-kill above this)
MEMORY_SWAP_MAX=0       # no swap: the memory limit is a real limit
CPU_MAX="50000 100000"  # 50ms per 100ms period = half a CPU core

# Preconditions
require_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "Run with sudo"
        exit 1
    fi
}

# Cleanup
cleanup() {
    echo
    echo "Cleaning up..."

    umount -R "$ROOTFS/dev" 2>/dev/null || true
    umount -R "$ROOTFS/sys" 2>/dev/null || true
    umount "$ROOTFS/proc" 2>/dev/null || true
    umount "$ROOTFS/tmp" 2>/dev/null || true

    ip netns delete "$NETNS" 2>/dev/null || true
    ip link del "$HOST_VETH" 2>/dev/null || true

    # Remove cgroup only after container exits so pids.max isn't inherited
    # by any lingering processes
    rmdir "$CGROUP" 2>/dev/null || true

    echo "Done."
}

# Host networking
enable_forwarding() {
    echo "== Enable IP forwarding =="

    sysctl -w net.ipv4.ip_forward=1 >/dev/null
}

setup_bridge() {
    echo "== Bridge =="

    if ! ip link show "$BRIDGE" >/dev/null 2>&1; then
        ip link add "$BRIDGE" type bridge
    fi

    ip link set "$BRIDGE" up

    if ! ip addr show "$BRIDGE" | grep -qw "${BRIDGE_IP%/*}"; then
        ip addr flush dev "$BRIDGE"
        ip addr add "$BRIDGE_IP" dev "$BRIDGE"
    fi
}

setup_nat() {
    echo "== NAT =="

    local uplink_if
    uplink_if="$(ip route show default | awk '/^default/ {print $5; exit}')"

    local nat_out_match
    if [ -z "$uplink_if" ]; then
        echo "WARNING: could not detect default route interface; falling back to '! -o $BRIDGE'"
        nat_out_match=(! -o "$BRIDGE")
    else
        echo "Uplink interface detected: $uplink_if"
        nat_out_match=(-o "$uplink_if")
    fi

    iptables -t nat -C POSTROUTING \
        -s "$SUBNET" "${nat_out_match[@]}" \
        -j MASQUERADE 2>/dev/null || \
    iptables -t nat -I POSTROUTING 1 \
        -s "$SUBNET" "${nat_out_match[@]}" \
        -j MASQUERADE

    iptables -C FORWARD -i "$BRIDGE" -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -i "$BRIDGE" -j ACCEPT

    iptables -C FORWARD -o "$BRIDGE" -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -o "$BRIDGE" -j ACCEPT
}

# Container networking
setup_netns() {
    echo "== Network Namespace =="

    ip netns delete "$NETNS" 2>/dev/null || true
    ip link del "$HOST_VETH" 2>/dev/null || true

    ip netns add "$NETNS"

    ip link add "$HOST_VETH" type veth peer name "$CONT_VETH"

    ip link set "$HOST_VETH" master "$BRIDGE"
    ip link set "$HOST_VETH" up

    ip link set "$CONT_VETH" netns "$NETNS"
}

configure_container_network() {
    echo "== Configure Container Network =="

    ip netns exec "$NETNS" ip addr add "$CONT_IP" dev "$CONT_VETH"

    ip netns exec "$NETNS" ip link set lo up
    ip netns exec "$NETNS" ip link set "$CONT_VETH" up

    ip netns exec "$NETNS" ip route add default via "$GATEWAY"

    ip netns exec "$NETNS" sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null
    ip netns exec "$NETNS" sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null
}

# Filesystem
mount_rootfs() {
    echo "== Mount rootfs =="

    mkdir -p \
        "$ROOTFS/proc" \
        "$ROOTFS/sys" \
        "$ROOTFS/dev" \
        "$ROOTFS/dev/pts"

    mountpoint -q "$ROOTFS/proc" || \
        mount -t proc proc "$ROOTFS/proc"

    mountpoint -q "$ROOTFS/sys" || {
        mount --rbind /sys "$ROOTFS/sys"
        mount --make-rslave "$ROOTFS/sys"
    }

    mountpoint -q "$ROOTFS/dev" || {
        mount --rbind /dev "$ROOTFS/dev"
        mount --make-rslave "$ROOTFS/dev"
    }

    mkdir -p "$ROOTFS/tmp"
    mountpoint -q "$ROOTFS/tmp" || \
        mount -t tmpfs tmpfs "$ROOTFS/tmp"
    chmod 1777 "$ROOTFS/tmp"
}

setup_dns() {
mkdir -p "$ROOTFS/etc"

# 127.0.0.53 is systemd-resolved's stub — host-only, unreachable from container.
# Use the real upstream nameservers if available, else fall back to public DNS.
# (If you are using from corporate or any private network)
USE_HOST_RESOLV=false
if [ -f /run/systemd/resolve/resolv.conf ] && \
   ! grep -q "127.0.0.53" /run/systemd/resolve/resolv.conf; then
    USE_HOST_RESOLV=true
fi

if [ "$USE_HOST_RESOLV" = true ]; then
    cp /run/systemd/resolve/resolv.conf "$ROOTFS/etc/resolv.conf"
else
    cat > "$ROOTFS/etc/resolv.conf" <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF
fi

# Public DNS fallback — uncomment to always use public DNS (home/public networks)
# cat > "$ROOTFS/etc/resolv.conf" <<EOF
# nameserver 1.1.1.1
# nameserver 8.8.8.8
# EOF
}
# Cgroup (resource limits)
setup_cgroup() {
    echo "== Cgroup =="

    # Controllers must be enabled in the parent before their knob files
    # (pids.max, memory.max, cpu.max) appear in our child cgroup
    local ctrl
    for ctrl in pids memory cpu; do
        grep -qw "$ctrl" /sys/fs/cgroup/cgroup.subtree_control || \
            echo "+$ctrl" > /sys/fs/cgroup/cgroup.subtree_control
    done

    mkdir -p "$CGROUP"

    echo "$PIDS_MAX"        > "$CGROUP/pids.max"
    echo "$MEMORY_MAX"      > "$CGROUP/memory.max"
    echo "$MEMORY_SWAP_MAX" > "$CGROUP/memory.swap.max"
    echo "$CPU_MAX"         > "$CGROUP/cpu.max"

    echo "Limits: pids=$PIDS_MAX mem=$MEMORY_MAX swap=$MEMORY_SWAP_MAX cpu='$CPU_MAX'"

    # Put this shell in the cgroup; the container inherits it on launch
    echo $$ > "$CGROUP/cgroup.procs"
}

SECCOMP_BIN="$SCRIPT_DIR/seccomp-exec"

launch_container() {
    echo
    echo "Launching container..."
    echo

    aa-exec -p "$APPARMOR_PROFILE" -- \
        ip netns exec "$NETNS" \
            unshare --fork --ipc --pid --uts --mount \
                    --mount-proc="$ROOTFS/proc" \
            "$SCRIPT_DIR/seccomp-exec" \
            /usr/lib/cargo/bin/coreutils/chroot "$ROOTFS" /bin/bash
}

main() {
    require_root
    trap cleanup EXIT

    enable_forwarding
    setup_bridge
    setup_nat

    setup_netns
    configure_container_network

    mount_rootfs
    setup_dns

    setup_cgroup

    launch_container
}
main "$@"