#!/bin/bash
set -eo pipefail

IMAGE="${1:-ubuntu}"
TAG="${2:-22.04}"
ROOTFS_DIR="${3:-$PWD/ubuntu-fs}"

REGISTRY="registry-1.docker.io"
AUTH_URL="https://auth.docker.io/token"
REPO="library/$IMAGE"

OCI_DIR="$PWD/oci-layout"
OCI_BLOBS="$OCI_DIR/blobs/sha256"

OVERLAY_DIR="$PWD/overlay"
LAYERS_DIR="$OVERLAY_DIR/layers"
LINKS_DIR="$OVERLAY_DIR/l"

CONFIG_DIR="$PWD/container-config"

hex() { echo "${1#sha256:}"; }

gen_short_id() {
    cat /proc/sys/kernel/random/uuid | tr -d '-' | cut -c1-26 | tr 'a-z' 'A-Z'
}

# ── Step 1: Auth ──────────────────────────────────────────────────────────────
get_token() {
    echo "== Authenticating =="
    TOKEN="$(curl -fsSL "$AUTH_URL?service=registry.docker.io&scope=repository:${REPO}:pull" \
        | jq -r '.token')"
}

fetch_manifest() {
    echo "== Fetching manifest =="
    mkdir -p "$OCI_BLOBS"
    echo '{"imageLayoutVersion":"1.0.0"}' > "$OCI_DIR/oci-layout.json"

    DIGEST="$(curl -fsSL -I \
        -H "Authorization: Bearer $TOKEN" \
        "https://${REGISTRY}/v2/${REPO}/manifests/$TAG" \
        | grep -i '^docker-content-digest:' | tr -d '\r' | awk '{print $2}')"
    echo "Digest: $DIGEST"

    RAW="$(curl -fsSL \
        -H "Authorization: Bearer $TOKEN" \
        "https://${REGISTRY}/v2/${REPO}/manifests/$DIGEST")"

    MEDIA_TYPE="$(echo "$RAW" | jq -r '.mediaType // .schemaVersion')"

    if echo "$MEDIA_TYPE" | grep -qE 'manifest\.list|image\.index'; then
        echo "Fat manifest — resolving amd64..."
        echo "$RAW" | jq . > "$OCI_BLOBS/$(hex "$DIGEST")"

        PLATFORM_DIGEST="$(echo "$RAW" | jq -r '
            .manifests[]
            | select(.platform.os == "linux" and .platform.architecture == "amd64")
            | .digest' | head -1)"

        RAW="$(curl -fsSL \
            -H "Authorization: Bearer $TOKEN" \
            "https://${REGISTRY}/v2/${REPO}/manifests/$PLATFORM_DIGEST")"

        echo "$RAW" | jq . > "$OCI_BLOBS/$(hex "$PLATFORM_DIGEST")"
        MANIFEST_DIGEST="$PLATFORM_DIGEST"
    else
        MANIFEST_DIGEST="$DIGEST"
    fi

    echo "$RAW" | jq . > "$OCI_DIR/index.json"
    echo "Manifest saved"
}

download_blobs() {
    echo "== Downloading blobs =="
    local manifest="$OCI_BLOBS/$(hex "$MANIFEST_DIGEST")"

    CONFIG_DIGEST="$(jq -r '.config.digest' "$manifest")"
    local config_file="$OCI_BLOBS/$(hex "$CONFIG_DIGEST")"
    [ -f "$config_file" ] || curl -fsSL \
        -H "Authorization: Bearer $TOKEN" \
        "https://${REGISTRY}/v2/${REPO}/blobs/$CONFIG_DIGEST" \
        -o "$config_file"
    echo "Config: $CONFIG_DIGEST"

    while IFS= read -r digest; do
        local blob="$OCI_BLOBS/$(hex "$digest")"
        if [ -f "$blob" ]; then
            echo "  [cached] $digest"
        else
            echo "  Downloading $digest ..."
            curl -fsSL \
                -H "Authorization: Bearer $TOKEN" \
                "https://${REGISTRY}/v2/${REPO}/blobs/$digest" \
                -o "$blob"
        fi
    done < <(jq -r '.layers[].digest' "$manifest")
}

extract_layers() {
    echo "== Extracting layers =="
    mkdir -p "$LAYERS_DIR" "$LINKS_DIR"

    local manifest="$OCI_BLOBS/$(hex "$MANIFEST_DIGEST")"
    local idx=0
    local lower_chain=""

    while IFS= read -r digest; do
        local layer_name="layer-$(printf '%02d' $idx)"
        local layer_dir="$LAYERS_DIR/$layer_name"
        local blob="$OCI_BLOBS/$(hex "$digest")"

        mkdir -p "$layer_dir/diff" "$layer_dir/work"

        local short_id
        short_id=$(gen_short_id)
        echo -n "$short_id" > "$layer_dir/link"
        ln -sf "../layers/$layer_name/diff" "$LINKS_DIR/$short_id"

        [ -n "$lower_chain" ] && echo -n "$lower_chain" > "$layer_dir/lower"
        touch "$layer_dir/committed"

        if [ "$(ls -A "$layer_dir/diff" 2>/dev/null | wc -l)" -gt 0 ]; then
            echo "  [cached] $layer_name"
        else
            echo "  Extracting $layer_name ..."
            tar -xf "$blob" -C "$layer_dir/diff"
        fi

        if [ $idx -eq 0 ]; then
            lower_chain="$LINKS_DIR/$short_id"
        else
            lower_chain="$LINKS_DIR/$short_id:$lower_chain"
        fi

        idx=$(( idx + 1 ))
    done < <(jq -r '.layers[].digest' "$manifest")

    TOTAL_LAYERS=$idx
    FINAL_LOWER_CHAIN="$lower_chain"
    echo "Extracted $TOTAL_LAYERS layers"
}

verify_layers() {
    echo "== Verifying blobs =="
    local manifest="$OCI_BLOBS/$(hex "$MANIFEST_DIGEST")"
    local idx=0

    while IFS= read -r digest; do
        local blob="$OCI_BLOBS/$(hex "$digest")"
        local actual="sha256:$(sha256sum "$blob" | awk '{print $1}')"
        if [ "$actual" != "$digest" ]; then
            echo "  layer-$(printf '%02d' $idx) FAIL"
            echo "  expected: $digest"
            echo "  actual  : $actual"
            exit 1
        fi
        echo "  layer-$(printf '%02d' $idx) ✓"
        idx=$(( idx + 1 ))
    done < <(jq -r '.layers[].digest' "$manifest")

    echo "All layers verified"
}

save_config() {
    echo "== Saving config =="
    local config="$OCI_BLOBS/$(hex "$CONFIG_DIGEST")"
    mkdir -p "$CONFIG_DIR"

    # Env — one var per line, empty file if none
    jq -r '(.config.Env // [])[]' "$config" > "$CONFIG_DIR/env"

    # Cmd — space joined, fallback to /bin/sh
    jq -r '(.config.Cmd // ["/bin/sh"]) | join(" ")' "$config" > "$CONFIG_DIR/cmd"

    # Entrypoint — space joined, empty if null
    jq -r '(.config.Entrypoint // []) | join(" ")' "$config" > "$CONFIG_DIR/entrypoint"

    # WorkingDir — fallback to /
    jq -r '.config.WorkingDir // "/"' "$config" \
        | sed 's|^$|/|' > "$CONFIG_DIR/workdir"

    # User — fallback to root
    jq -r '.config.User // ""' "$config" \
        | sed 's|^$|root|' > "$CONFIG_DIR/user"

    echo "  Env        : $(cat "$CONFIG_DIR/env" | tr '\n' ' ')"
    echo "  Cmd        : $(cat "$CONFIG_DIR/cmd")"
    echo "  Entrypoint : $(cat "$CONFIG_DIR/entrypoint")"
    echo "  WorkingDir : $(cat "$CONFIG_DIR/workdir")"
    echo "  User       : $(cat "$CONFIG_DIR/user")"
    echo "Config saved → $CONFIG_DIR/"
}

mount_overlay() {
    echo "== Mounting overlayfs → $ROOTFS_DIR =="

    local container_layer="$OVERLAY_DIR/container-layer"
    mkdir -p "$container_layer/diff" "$container_layer/work" "$ROOTFS_DIR"
    echo -n "$FINAL_LOWER_CHAIN" > "$container_layer/lower"

    [ "$TOTAL_LAYERS" -gt 500 ] && { echo "ERROR: too many layers (>500)"; exit 1; }

    local mount_opts="lowerdir=${FINAL_LOWER_CHAIN},upperdir=${container_layer}/diff,workdir=${container_layer}/work"

    [ "${#mount_opts}" -gt 4096 ] && { echo "ERROR: mount options exceed PAGE_SIZE"; exit 1; }

    mountpoint -q "$ROOTFS_DIR" && { echo "  Already mounted — skipping"; return; }

    mount -t overlay overlay -o "$mount_opts" "$ROOTFS_DIR"
    echo "Mounted at $ROOTFS_DIR"
}

main() {
    [ "$EUID" -eq 0 ] || { echo "Run with sudo"; exit 1; }

    get_token
    fetch_manifest
    download_blobs
    extract_layers
    verify_layers
    save_config
    mount_overlay

    echo
    echo "== Done — rootfs ready at $ROOTFS_DIR =="
    echo "Run: sudo ./container.sh"
}

main "$@"