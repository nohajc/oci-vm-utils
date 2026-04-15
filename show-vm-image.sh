#!/bin/sh
# show-vm-image.sh — Display metadata for an OCI VM image without pulling layers.
#
# Fetches the manifest and config blob only, then prints a human-readable summary.
# Requires: oras (>=1.0), jq

set -e

PROG=$(basename "$0")

DISK_MEDIA_TYPE="application/vnd.oci-vm-utils.disk.v1"
KERNEL_MEDIA_TYPE="application/vnd.oci-vm-utils.kernel.v1"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
Usage: $PROG [OPTIONS] REGISTRY/IMAGE:TAG

Display metadata for an OCI VM image without pulling any disk data.

Options:
  --raw         Also print the raw manifest and config JSON
  -h, --help    Show this help and exit

Examples:
  $PROG ghcr.io/user/vms/ubuntu:22.04
  $PROG --raw registry.example.com/vms/alpine:3.19
EOF
}

die() {
    echo "$PROG: error: $*" >&2
    exit 1
}

check_deps() {
    missing=""
    for dep in oras jq; do
        command -v "$dep" >/dev/null 2>&1 || missing="${missing:+$missing, }$dep"
    done
    [ -z "$missing" ] || die "missing required tool(s): $missing"
}

# Convert bytes to a human-readable string.
human_bytes() {
    awk -v b="$1" 'BEGIN {
        if (b == "" || b+0 == 0) { print "unknown"; exit }
        if (b >= 1073741824) printf "%.2f GB\n", b/1073741824
        else if (b >= 1048576) printf "%.1f MB\n", b/1048576
        else if (b >= 1024) printf "%.1f KB\n", b/1024
        else printf "%d B\n", b
    }'
}

# Print a label/value row with consistent column width.
row() {
    printf "  %-20s %s\n" "$1" "$2"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

RAW=0
REF=""

while [ $# -gt 0 ]; do
    case "$1" in
        --raw)     RAW=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*)        die "unknown option: $1" ;;
        *)         REF="$1"; shift ;;
    esac
done

if [ -z "$REF" ]; then
    usage >&2
    exit 1
fi

check_deps

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/show-vm-XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

MANIFEST_FILE="$WORKDIR/manifest.json"
CONFIG_FILE="$WORKDIR/config.json"

# Strip :tag or @digest from REF to get just the repository reference.
# e.g. ghcr.io:5000/user/image:tag  →  ghcr.io:5000/user/image
REPO=$(printf '%s' "$REF" | sed 's/:[^:/]*$//')

# ---------------------------------------------------------------------------
# Step 1 — Fetch manifest
# ---------------------------------------------------------------------------

oras manifest fetch --pretty "$REF" > "$MANIFEST_FILE" \
    || die "failed to fetch manifest from $REF"

# ---------------------------------------------------------------------------
# Step 2 — Parse manifest with jq
# ---------------------------------------------------------------------------

CONFIG_DIGEST=$(jq -r '.config.digest' "$MANIFEST_FILE")

DISK_SIZE=$(jq -r --arg mt "$DISK_MEDIA_TYPE" \
    '[.layers[] | select(.mediaType == $mt)] | first | .size // empty' \
    "$MANIFEST_FILE")
DISK_DIGEST=$(jq -r --arg mt "$DISK_MEDIA_TYPE" \
    '[.layers[] | select(.mediaType == $mt)] | first | .digest // empty' \
    "$MANIFEST_FILE")
KERNEL_SIZE=$(jq -r --arg mt "$KERNEL_MEDIA_TYPE" \
    '[.layers[] | select(.mediaType == $mt)] | first | .size // empty' \
    "$MANIFEST_FILE")

UPLOAD_TIME=$(jq -r '.annotations["org.oci-vm-utils.upload-time"] // empty' \
    "$MANIFEST_FILE")
UNCOMPRESSED=$(jq -r '.annotations["org.oci-vm-utils.uncompressed-disk-size"] // empty' \
    "$MANIFEST_FILE")

# ---------------------------------------------------------------------------
# Step 3 — Fetch and parse config blob with jq
# ---------------------------------------------------------------------------

ARCH="" OS_ID="" DISK_FMT=""

if [ -n "$CONFIG_DIGEST" ]; then
    if oras blob fetch --output "$CONFIG_FILE" "$REPO@$CONFIG_DIGEST" 2>/dev/null; then
        ARCH=$(jq -r '.architecture // empty' "$CONFIG_FILE")
        OS_ID=$(jq -r '.os // empty' "$CONFIG_FILE")
        DISK_FMT=$(jq -r '.config.Labels["org.oci-vm-utils.disk.format"] // empty' \
            "$CONFIG_FILE")
    fi
fi

# Validate this looks like an oci-vm-utils image.
if [ -z "$DISK_SIZE" ]; then
    printf "Warning: no %s layer found — this may not be an oci-vm-utils image.\n\n" \
        "$DISK_MEDIA_TYPE" >&2
fi

# ---------------------------------------------------------------------------
# Step 4 — Display summary
# ---------------------------------------------------------------------------

printf "Image:  %s\n\n" "$REF"

printf "Platform\n"
row "Architecture:" "${ARCH:-unknown}"
row "OS:"           "${OS_ID:-unknown}"
row "Disk format:"  "${DISK_FMT:-unknown}"

printf "\nLayers\n"
if [ -n "$DISK_SIZE" ]; then
    DISK_HUMAN=$(human_bytes "$DISK_SIZE")
    if [ -n "$UNCOMPRESSED" ]; then
        UNCOMPRESSED_HUMAN=$(human_bytes "$UNCOMPRESSED")
        row "disk:" "$DISK_HUMAN compressed  /  $UNCOMPRESSED_HUMAN uncompressed"
    else
        row "disk:" "$DISK_HUMAN compressed"
    fi
    [ -n "$DISK_DIGEST" ] && row "  digest:" "$DISK_DIGEST"
else
    row "disk:" "(not found)"
fi

if [ -n "$KERNEL_SIZE" ]; then
    KERNEL_HUMAN=$(human_bytes "$KERNEL_SIZE")
    row "kernel:" "$KERNEL_HUMAN compressed"
else
    row "kernel:" "(not present)"
fi

printf "\nMetadata\n"
row "Uploaded:"      "${UPLOAD_TIME:-unknown}"
row "Config digest:" "${CONFIG_DIGEST:-unknown}"

# ---------------------------------------------------------------------------
# Step 5 — Raw JSON dump (optional)
# ---------------------------------------------------------------------------

if [ "$RAW" -eq 1 ]; then
    printf "\n--- Manifest ---\n"
    cat "$MANIFEST_FILE"
    if [ -f "$CONFIG_FILE" ]; then
        printf "\n--- Config ---\n"
        cat "$CONFIG_FILE"
    fi
fi
