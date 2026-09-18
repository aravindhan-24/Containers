#!/bin/bash
set -eo pipefail

# Usage:
#   sudo ./container.sh start
#   sudo ./container.sh exec
#   sudo ./container.sh stop
#   sudo ./container.sh save -o <output.tar.gz>
#   sudo ./container.sh push <registry-host> <image-name> [<tag>]
#     e.g.  sudo ./container.sh push localhost:5000 my-app latest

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
require_curl() { command -v curl &>/dev/null || { echo "apt install curl"; exit 1; }; }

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

# ── Push ──────────────────────────────────────────────────────────────────────
#
# Implements the OCI Distribution Spec push flow:
#
#   for each blob (layers + config):
#     HEAD  /v2/<name>/blobs/<digest>          → skip if 200
#     POST  /v2/<name>/blobs/uploads/          → get upload session URL
#     PATCH <upload-url>                       → stream blob data
#     PUT   <upload-url>?digest=<digest>       → finalize + integrity check
#     HEAD  /v2/<name>/blobs/<digest>          → verify 200, retry on 404
#   PUT /v2/<name>/manifests/<tag>             → publish manifest + tag
#
# Usage: sudo ./container.sh push <registry> <image-name> [<tag>]
#   e.g. sudo ./container.sh push localhost:5000 my-app latest

cmd_push() {
    require_jq
    require_curl

    local registry="${1:-}"
    local image_name="${2:-}"
    local tag="${3:-latest}"

    [ -n "$registry" ] && [ -n "$image_name" ] || {
        echo "usage: sudo ./container.sh push <registry-host> <image-name> [<tag>]"
        echo "  e.g. sudo ./container.sh push localhost:5000 my-app latest"
        exit 1
    }

    [ -f "$OCI_DIR/index.json" ] || {
        echo "no oci-layout found at $OCI_DIR — run 'save' first"
        exit 1
    }

    local base_url="http://${registry}"

    # ── registry health check ────────────────────────────────────────────────
    echo "→ checking registry at $base_url/v2/"
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" "$base_url/v2/")
    [ "$http_code" = "200" ] || {
        echo "registry not reachable (got HTTP $http_code); is it running?"
        exit 1
    }

    # ── resolve manifest digest from index.json ──────────────────────────────
    local manifest_digest
    manifest_digest=$(jq -r '.manifests[0].digest' "$OCI_DIR/index.json")
    local manifest_blob="$OCI_BLOBS/${manifest_digest#sha256:}"
    [ -f "$manifest_blob" ] || { echo "manifest blob missing: $manifest_blob"; exit 1; }

    # ── collect blobs to push: layers + config (in order) ───────────────────
    # Read digest and mediaType pairs from the manifest
    mapfile -t layer_digests < <(jq -r '.layers[].digest' "$manifest_blob")
    local config_digest
    config_digest=$(jq -r '.config.digest' "$manifest_blob")

    # Push layers first, then config — manifest goes last
    local all_digests=("${layer_digests[@]}" "$config_digest")

    # ── push_blob: HEAD → POST → PATCH → PUT → HEAD verify ──────────────────
    # All curl calls use:
    #   --max-time 30   hard timeout per request (prevents silent hangs)
    #   --connect-timeout 5  fail fast if registry is unreachable
    push_blob() {
        local digest="$1"           # e.g. sha256:abc123...
        local blob_file="$OCI_BLOBS/${digest#sha256:}"

        [ -f "$blob_file" ] || { echo "  blob file missing: $blob_file"; exit 1; }

        local short="${digest:7:12}"   # first 12 hex chars for readable output
        local blob_size; blob_size=$(wc -c < "$blob_file")

        # Step 1 — check if blob already exists in registry
        # HEAD with explicit Content-Length:0 avoids some registry connection hangs
        echo "  HEAD $digest ($short…)"
        http_code=$(curl -s -o /dev/null -w "%{http_code}" \
            --max-time 10 --connect-timeout 5 \
            -X HEAD \
            -H "Content-Length: 0" \
            "$base_url/v2/$image_name/blobs/$digest")

        if [ "$http_code" = "200" ]; then
            echo "  ✓ already exists — skipping"
            return 0
        fi

        echo "  not found ($http_code) — uploading"

        local attempt
        for attempt in 1 2 3; do
            # Step 2 — initiate upload session
            # Registry responds 202 + Location header (not a redirect).
            # Capture headers with -D - and parse Location from them.
            echo "  POST /v2/$image_name/blobs/uploads/ (attempt $attempt)"
            local post_headers; post_headers=$(mktemp)
            http_code=$(curl -s -D "$post_headers" -o /dev/null -w "%{http_code}" \
                --max-time 10 --connect-timeout 5 \
                -X POST \
                -H "Content-Length: 0" \
                "$base_url/v2/$image_name/blobs/uploads/")

            if [ "$http_code" != "202" ]; then
                echo "  POST returned HTTP $http_code — retrying"
                rm -f "$post_headers"
                continue
            fi

            local upload_url
            upload_url=$(grep -i '^Location:' "$post_headers" | tr -d '\r\n' | awk '{print $2}')
            rm -f "$post_headers"

            [ -n "$upload_url" ] || { echo "  no Location header in POST response"; continue; }

            # Make upload_url absolute if registry returned a relative path
            [[ "$upload_url" == http* ]] || upload_url="${base_url}${upload_url}"

            # Step 3 — stream blob data to the upload session
            echo "  PATCH (stream ${blob_size} bytes)"
            http_code=$(curl -s -o /dev/null -w "%{http_code}" \
                --max-time 300 --connect-timeout 5 \
                -X PATCH \
                -H "Content-Type: application/octet-stream" \
                -H "Content-Length: $blob_size" \
                --data-binary "@$blob_file" \
                "$upload_url")

            # Registry returns 202 on a successful PATCH
            if [ "$http_code" != "202" ]; then
                echo "  PATCH returned HTTP $http_code — retrying"
                continue
            fi

            # Step 4 — finalize upload; digest in query param lets registry
            # verify content integrity before committing the blob
            local finalize_url
            if [[ "$upload_url" == *"?"* ]]; then
                finalize_url="${upload_url}&digest=${digest}"
            else
                finalize_url="${upload_url}?digest=${digest}"
            fi

            echo "  PUT (finalize)"
            http_code=$(curl -s -o /dev/null -w "%{http_code}" \
                --max-time 30 --connect-timeout 5 \
                -X PUT \
                -H "Content-Length: 0" \
                "$finalize_url")

            if [ "$http_code" != "201" ]; then
                echo "  PUT returned HTTP $http_code — retrying"
                continue
            fi

            # Step 5 — verify blob is readable in the registry
            echo "  HEAD (verify)"
            http_code=$(curl -s -o /dev/null -w "%{http_code}" \
                --max-time 10 --connect-timeout 5 \
                -X HEAD \
                -H "Content-Length: 0" \
                "$base_url/v2/$image_name/blobs/$digest")

            if [ "$http_code" = "200" ]; then
                echo "  ✓ blob uploaded ($short…)"
                return 0
            fi

            echo "  verify returned $http_code — retrying upload"
        done

        echo "  ✗ failed to upload blob $digest after 3 attempts"
        exit 1
    }

    # ── push all blobs ───────────────────────────────────────────────────────
    echo ""
    echo "→ pushing blobs to $registry/$image_name"
    local i=1
    for digest in "${all_digests[@]}"; do
        echo "[$i/${#all_digests[@]}] blob $digest"
        push_blob "$digest"
        ((i++))
    done

    # ── push manifest ────────────────────────────────────────────────────────
    #
    # Tag → manifest relationship:
    #   A tag (e.g. "latest") is a mutable pointer to a manifest digest.
    #   The manifest lists every layer and the config by digest.
    #   Pushing a manifest under an existing tag moves the pointer — the
    #   old manifest is still reachable by its digest, just no longer by name.
    #
    echo ""
    echo "→ pushing manifest as $image_name:$tag"

    # Check if tag already exists (200 = overwrite, 404 = fresh push)
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 10 --connect-timeout 5 \
        -X HEAD \
        -H "Content-Length: 0" \
        -H "Accept: application/vnd.oci.image.manifest.v1+json" \
        "$base_url/v2/$image_name/manifests/$tag")

    if [ "$http_code" = "200" ]; then
        echo "  tag '$tag' exists — overwriting"
    else
        echo "  tag '$tag' not found — creating"
    fi

    local manifest_size; manifest_size=$(wc -c < "$manifest_blob")
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 30 --connect-timeout 5 \
        -X PUT \
        -H "Content-Type: application/vnd.oci.image.manifest.v1+json" \
        -H "Content-Length: $manifest_size" \
        --data-binary "@$manifest_blob" \
        "$base_url/v2/$image_name/manifests/$tag")

    [ "$http_code" = "201" ] || {
        echo "  ✗ manifest push returned HTTP $http_code"
        exit 1
    }

    echo ""
    echo "✓ pushed successfully → $registry/$image_name:$tag"
    echo "  manifest digest: $manifest_digest"
    echo ""
    echo "  verify with:"
    echo "    curl -s $base_url/v2/$image_name/manifests/$tag | jq ."
}

# ── Entrypoint ────────────────────────────────────────────────────────────────

require_root
case "${1:-}" in
    start) cmd_start         ;;
    exec)  cmd_exec          ;;
    stop)  cmd_stop          ;;
    save)  cmd_save "${@:2}" ;;
    push)  cmd_push "${@:2}" ;;
    *)     echo "usage: sudo ./container.sh {start|exec|stop|save -o <file.tar.gz>|push <registry> <image> [<tag>]}"; exit 1 ;;
esac