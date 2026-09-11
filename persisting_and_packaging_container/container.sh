#!/bin/bash
set -eo pipefail

# Usage:
#   sudo ./container.sh start
#   sudo ./container.sh exec
#   sudo ./container.sh stop
#   sudo ./container.sh save -o <output.tar.gz>

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ROOTFS="$PWD/ubuntu-fs"
OVERLAY_DIR="$PWD/overlay"
LOWER_DIR="$OVERLAY_DIR/lower"
UPPER_DIR="$OVERLAY_DIR/upper"
WORK_DIR="$OVERLAY_DIR/work"
MERGED_DIR="$OVERLAY_DIR/merged"
OCI_DIR="$PWD/oci-layout"
OCI_BLOBS="$OCI_DIR/blobs/sha256"
STATE_FILE="$SCRIPT_DIR/state.json"

NETNS="my-container-net"
BRIDGE="cbr0"
HOST_VETH="veth-host"
CONT_VETH="veth-cont"
SUBNET="10.0.0.0/24"
BRIDGE_IP="10.0.0.1/24"
CONT_IP="10.0.0.5/24"
GATEWAY="10.0.0.1"

CGROUP="/sys/fs/cgroup/my-container"
PIDS_MAX=200
MEMORY_MAX="512M"
MEMORY_SWAP_MAX=0
CPU_MAX="50000 100000"

# ── Helpers ───────────────────────────────────────────────────────────────────

require_root() { [ "$EUID" -eq 0 ] || { echo "run with sudo"; exit 1; }; }
require_jq()   { command -v jq &>/dev/null || { echo "apt install jq"; exit 1; }; }

write_state() {
    jq -n --arg status "$1" --arg pid "$2" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{status:$status,pid:($pid|if .=="" then null else tonumber end),started_at:$ts}' \
        > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

read_pid() {
    [ -f "$STATE_FILE" ] || { echo "state.json not found" >&2; exit 1; }
    local pid; pid=$(jq -r '.pid // empty' "$STATE_FILE")
    [ -n "$pid" ] || { echo "no pid in state.json" >&2; exit 1; }
    echo "$pid"
}

# write a file as an OCI blob (filename = its sha256), set BLOB_DIGEST and BLOB_SIZE
blob() {
    BLOB_DIGEST="sha256:$(sha256sum "$1" | awk '{print $1}')"
    BLOB_SIZE=$(wc -c < "$1")
    cp "$1" "$OCI_BLOBS/${BLOB_DIGEST#sha256:}"
}

# ── Networking ────────────────────────────────────────────────────────────────

enable_forwarding() { sysctl -w net.ipv4.ip_forward=1 >/dev/null; }

setup_bridge() {
    ip link show "$BRIDGE" &>/dev/null || ip link add "$BRIDGE" type bridge
    ip link set "$BRIDGE" up
    ip addr show "$BRIDGE" | grep -qw "${BRIDGE_IP%/*}" || {
        ip addr flush dev "$BRIDGE"
        ip addr add "$BRIDGE_IP" dev "$BRIDGE"
    }
}

setup_nat() {
    local uplink; uplink="$(ip route show default | awk '/^default/{print $5;exit}')"
    local match
    if [ -n "$uplink" ]; then match=(-o "$uplink"); else match=(! -o "$BRIDGE"); fi

    iptables -t nat -C POSTROUTING -s "$SUBNET" "${match[@]}" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -I POSTROUTING 1 -s "$SUBNET" "${match[@]}" -j MASQUERADE
    iptables -C FORWARD -i "$BRIDGE" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i "$BRIDGE" -j ACCEPT
    iptables -C FORWARD -o "$BRIDGE" -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -o "$BRIDGE" -j ACCEPT
}

setup_netns() {
    ip netns delete "$NETNS" 2>/dev/null || true
    ip link del "$HOST_VETH" 2>/dev/null || true
    ip netns add "$NETNS"
    ip link add "$HOST_VETH" type veth peer name "$CONT_VETH"
    ip link set "$HOST_VETH" master "$BRIDGE"
    ip link set "$HOST_VETH" up
    ip link set "$CONT_VETH" netns "$NETNS"
}

configure_container_network() {
    ip netns exec "$NETNS" ip addr add "$CONT_IP" dev "$CONT_VETH"
    ip netns exec "$NETNS" ip link set lo up
    ip netns exec "$NETNS" ip link set "$CONT_VETH" up
    ip netns exec "$NETNS" ip route add default via "$GATEWAY"
    ip netns exec "$NETNS" sysctl -w net.ipv6.conf.all.disable_ipv6=1     >/dev/null
    ip netns exec "$NETNS" sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null
}

# ── Overlay ───────────────────────────────────────────────────────────────────

setup_overlayfs() {
    mkdir -p "$LOWER_DIR" "$UPPER_DIR" "$WORK_DIR" "$MERGED_DIR"
    if ! mountpoint -q "$LOWER_DIR"; then
        mount --bind "$ROOTFS" "$LOWER_DIR"
        mount --make-rslave "$LOWER_DIR"
        touch "$LOWER_DIR/committed"
        mount -o remount,ro,bind "$LOWER_DIR"
    fi
    mountpoint -q "$MERGED_DIR" || \
        mount -t overlay overlay \
            -o "lowerdir=${LOWER_DIR},upperdir=${UPPER_DIR},workdir=${WORK_DIR}" \
            "$MERGED_DIR"
}

mount_rootfs() {
    mkdir -p "$MERGED_DIR/proc" "$MERGED_DIR/sys" "$MERGED_DIR/dev" "$MERGED_DIR/dev/pts" "$MERGED_DIR/tmp"
    mountpoint -q "$MERGED_DIR/proc" || mount -t proc proc "$MERGED_DIR/proc"
    mountpoint -q "$MERGED_DIR/sys"  || { mount --rbind /sys "$MERGED_DIR/sys"; mount --make-rslave "$MERGED_DIR/sys"; }
    mountpoint -q "$MERGED_DIR/dev"  || { mount --rbind /dev "$MERGED_DIR/dev"; mount --make-rslave "$MERGED_DIR/dev"; }
    mountpoint -q "$MERGED_DIR/tmp"  || mount -t tmpfs tmpfs "$MERGED_DIR/tmp"
    chmod 1777 "$MERGED_DIR/tmp"
}

setup_dns() {
    mkdir -p "$MERGED_DIR/etc"
    if [ -f /run/systemd/resolve/resolv.conf ] && ! grep -q "127.0.0.53" /run/systemd/resolve/resolv.conf; then
        cp /run/systemd/resolve/resolv.conf "$MERGED_DIR/etc/resolv.conf"
    else
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$MERGED_DIR/etc/resolv.conf"
    fi
}

setup_certs() {
    mkdir -p "$MERGED_DIR/etc/ssl/certs"
    cp /etc/ssl/certs/ca-certificates.crt "$MERGED_DIR/etc/ssl/certs/ca-certificates.crt"
}

setup_cgroup() {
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
    echo $$                 > "$CGROUP/cgroup.procs"
}

# ── Commands ──────────────────────────────────────────────────────────────────

cmd_start() {
    enable_forwarding
    setup_bridge
    setup_nat
    setup_netns
    configure_container_network
    setup_overlayfs
    mount_rootfs
    setup_dns
    setup_certs
    setup_cgroup

    # sleep infinity is the anchor process — keeps all namespaces alive.
    # exec attaches to it via nsenter, stop kills it.
    ip netns exec "$NETNS" \
        unshare --fork --pid --uts --mount-proc="$MERGED_DIR/proc" \
        chroot "$MERGED_DIR" /bin/sleep infinity &

    local pid=$!
    sleep 0.3
    kill -0 "$pid" 2>/dev/null || { echo "container failed to start"; exit 1; }
    write_state "running" "$pid"
    echo "started — pid $pid"
}

cmd_exec() {
    local pid; pid=$(read_pid)
    kill -0 "$pid" 2>/dev/null || { echo "container not running"; exit 1; }
    # nsenter joins the anchor's namespaces by pid, then chroot for the fs view
    nsenter -t "$pid" --pid --uts --mount chroot "$MERGED_DIR" /bin/bash
}

cmd_stop() {
    local pid; pid=$(read_pid)
    # kill children before parent to avoid orphans, then kill the anchor
    pkill -SIGKILL -P "$pid" 2>/dev/null || true
    kill  -SIGKILL    "$pid" 2>/dev/null || true

    umount -R "$MERGED_DIR/dev"  2>/dev/null || true
    umount -R "$MERGED_DIR/sys"  2>/dev/null || true
    umount    "$MERGED_DIR/proc" 2>/dev/null || true
    umount    "$MERGED_DIR/tmp"  2>/dev/null || true
    umount    "$MERGED_DIR"      2>/dev/null || true
    umount    "$LOWER_DIR"       2>/dev/null || true

    ip netns delete "$NETNS"     2>/dev/null || true
    ip link del     "$HOST_VETH" 2>/dev/null || true
    rmdir "$CGROUP"              2>/dev/null || true

    jq '.status="stopped"|.pid=null' "$STATE_FILE" \
        > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
    echo "stopped"
}

cmd_save() {
    require_jq

    local output_file=""
    while [ $# -gt 0 ]; do
        [ "$1" = "-o" ] && { output_file="$2"; shift 2; } || shift
    done
    [ -n "$output_file" ] || { echo "usage: save -o <output.tar.gz>"; exit 1; }

    [ "$(jq -r '.status' "$STATE_FILE" 2>/dev/null)" != "running" ] || \
        { echo "stop the container first"; exit 1; }

    mkdir -p "$OCI_BLOBS"
    echo '{"imageLayoutVersion":"1.0.0"}' > "$OCI_DIR/oci-layout.json"

    local tmp; tmp=$(mktemp -d /tmp/container-save-XXXXXX)
    trap "rm -rf $tmp" RETURN

    # tar a directory, compute uncompressed digest (for diff_ids in config)
    # and compressed digest (for layers[] in manifest), write blob to oci store.
    # called directly, not via $(), so UNCOMP_DIGEST/BLOB_DIGEST/BLOB_SIZE survive.
    pack_layer() {
        local src="$1" out="$2" exclude="${3:-}"
        if [ -n "$exclude" ]; then
            tar -C "$src" --exclude="$exclude" -c . > "$tmp/$out.tar"
        else
            tar -C "$src" -c . > "$tmp/$out.tar"
        fi
        UNCOMP_DIGEST="sha256:$(sha256sum "$tmp/$out.tar" | awk '{print $1}')"
        gzip -c "$tmp/$out.tar" > "$tmp/$out.tar.gz"
        blob "$tmp/$out.tar.gz"
    }

    pack_layer "$LOWER_DIR" "lower" "./committed"
    local lower_uncomp=$UNCOMP_DIGEST lower_comp=$BLOB_DIGEST lower_size=$BLOB_SIZE

    pack_layer "$UPPER_DIR" "upper"
    local upper_uncomp=$UNCOMP_DIGEST upper_comp=$BLOB_DIGEST upper_size=$BLOB_SIZE

    # config.json — diff_ids are uncompressed digests
    local created; created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    jq -n \
        --arg created "$created" \
        --arg lower   "$lower_uncomp" \
        --arg upper   "$upper_uncomp" \
        '{architecture:"amd64",os:"linux",created:$created,config:{},
          rootfs:{type:"layers",diff_ids:[$lower,$upper]},
          history:[
            {created:$created,comment:"base"},
            {created:$created,comment:"container writes"}
          ]}' > "$tmp/config.json"
    blob "$tmp/config.json"
    local config_digest=$BLOB_DIGEST config_size=$BLOB_SIZE

    # manifest.json — layers[].digest are compressed digests
    jq -n \
        --arg  cd "$config_digest" \
        --arg  ld "$lower_comp" \
        --arg  ud "$upper_comp" \
        --argjson cs "$config_size" \
        --argjson ls "$lower_size" \
        --argjson us "$upper_size" \
        '{schemaVersion:2,
          mediaType:"application/vnd.oci.image.manifest.v1+json",
          config:{mediaType:"application/vnd.oci.image.config.v1+json",digest:$cd,size:$cs},
          layers:[
            {mediaType:"application/vnd.oci.image.layer.v1.tar+gzip",digest:$ld,size:$ls},
            {mediaType:"application/vnd.oci.image.layer.v1.tar+gzip",digest:$ud,size:$us}
          ]}' > "$tmp/manifest.json"
    blob "$tmp/manifest.json"
    local manifest_digest=$BLOB_DIGEST manifest_size=$BLOB_SIZE

    # index.json — entry point of the OCI layout, carries the image tag
    jq -n \
        --arg  d "$manifest_digest" \
        --argjson s "$manifest_size" \
        '{schemaVersion:2,
          mediaType:"application/vnd.oci.image.index.v1+json",
          manifests:[{
            mediaType:"application/vnd.oci.image.manifest.v1+json",
            digest:$d,size:$s,
            annotations:{"org.opencontainers.image.ref.name":"my-container:latest"}
          }]}' > "$OCI_DIR/index.json"

    tar -C "$(dirname "$OCI_DIR")" -czf "$output_file" "$(basename "$OCI_DIR")"
    echo "saved -> $output_file"
}

# ── Entrypoint ────────────────────────────────────────────────────────────────

require_root
case "${1:-}" in
    start) cmd_start         ;;
    exec)  cmd_exec          ;;
    stop)  cmd_stop          ;;
    save)  cmd_save "${@:2}" ;;
    *)     echo "usage: sudo ./container.sh {start|exec|stop|save -o <file.tar.gz>}"; exit 1 ;;
esac
