#!/bin/sh
# unpack-vm-image.sh — Pull an OCI VM image and extract the disk image
# (and optionally the kernel) to local files.
#
# Counterpart to pack-vm-image.sh.
# Requires: oras (>=1.0), tar, zstd, jq

set -e

PROG=$(basename "$0")

# Layer filenames set by pack-vm-image.sh via org.opencontainers.image.title
DISK_LAYER_FILE="disk.tar.zst"
KERNEL_LAYER_FILE="kernel.tar.zst"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
Usage: $PROG [OPTIONS] REGISTRY/IMAGE:TAG

Pull an OCI VM image and extract the disk image (and optionally the kernel).

Options:
  --disk-out <path>      Write extracted disk image to this path (optional)
  --kernel-out <path>    Write extracted kernel to this path (optional)
  -h, --help             Show this help and exit

If --disk-out or --kernel-out are not provided, files are extracted to the
current working directory using their original filenames from the archive.

Examples:
  $PROG ghcr.io/user/vms/ubuntu:22.04
  $PROG --disk-out ubuntu.img ghcr.io/user/vms/ubuntu:22.04
  $PROG --disk-out debian.img --kernel-out vmlinuz registry.example.com/vms/debian:latest
EOF
}

die() {
    echo "$PROG: error: $*" >&2
    exit 1
}

log() {
    echo "==> $*"
}

# ---------------------------------------------------------------------------
# Dependency check
# ---------------------------------------------------------------------------

check_deps() {
    missing=""
    for dep in oras tar zstd jq; do
        command -v "$dep" >/dev/null 2>&1 || missing="${missing:+$missing, }$dep"
    done
    if [ -n "$missing" ]; then
        die "missing required tool(s): $missing"
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

DISK_OUT=""
KERNEL_OUT=""
REF=""

while [ $# -gt 0 ]; do
    case "$1" in
        --disk-out)   DISK_OUT="$2";   shift 2 ;;
        --kernel-out) KERNEL_OUT="$2"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        --)           shift; REF="$1"; break  ;;
        -*)           die "unknown option: $1" ;;
        *)            REF="$1"; shift ;;
    esac
done

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

if [ -z "$REF" ]; then
    usage >&2
    exit 1
fi

check_deps

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/unpack-vm-XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

PULL_DIR="$WORKDIR/pull"
mkdir -p "$PULL_DIR"

# ---------------------------------------------------------------------------
# Step 1 — Show image metadata (best-effort, non-fatal)
# ---------------------------------------------------------------------------

log "Fetching metadata from $REF ..."

# oras manifest fetch outputs the OCI manifest JSON.
# We grep for our custom annotations without requiring jq.
MANIFEST=$(oras manifest fetch --pretty "$REF" 2>/dev/null) || MANIFEST=""

if [ -n "$MANIFEST" ]; then
    UPLOAD_TIME=$(printf '%s' "$MANIFEST" \
        | jq -r '.annotations["org.oci-vm-utils.upload-time"] // empty')
    UNCOMPRESSED=$(printf '%s' "$MANIFEST" \
        | jq -r '.annotations["org.oci-vm-utils.uncompressed-disk-size"] // empty')
    [ -n "$UPLOAD_TIME" ]  && log "Uploaded:          $UPLOAD_TIME"
    [ -n "$UNCOMPRESSED" ] && log "Uncompressed disk: $UNCOMPRESSED bytes"
fi

# ---------------------------------------------------------------------------
# Step 2 — Pull all layers
# ---------------------------------------------------------------------------
# oras uses the org.opencontainers.image.title annotation (set automatically
# by "oras push" to the source filename) to restore the original filenames.

log "Pulling layers from $REF ..."
oras pull -o "$PULL_DIR" "$REF"

# ---------------------------------------------------------------------------
# Step 3 — Extract disk image
# ---------------------------------------------------------------------------

DISK_LAYER="$PULL_DIR/$DISK_LAYER_FILE"
[ -f "$DISK_LAYER" ] || die "disk layer not found in pulled image (expected $DISK_LAYER_FILE)"

log "Extracting disk image ..."
if [ -n "$DISK_OUT" ]; then
    # Extract to specified path
    DISK_EXTRACT_DIR="$WORKDIR/disk-extract"
    mkdir -p "$DISK_EXTRACT_DIR"
    zstd -dc "$DISK_LAYER" | tar -xf - -C "$DISK_EXTRACT_DIR"
    EXTRACTED_DISK=$(find "$DISK_EXTRACT_DIR" -maxdepth 2 -type f | head -n 1)
    [ -n "$EXTRACTED_DISK" ] || die "no file found after extracting disk layer"
    mkdir -p "$(dirname "$DISK_OUT")"
    mv "$EXTRACTED_DISK" "$DISK_OUT"
    log "Disk image written to: $DISK_OUT"
else
    # Extract to current directory with original filename
    zstd -dc "$DISK_LAYER" | tar -xf - -C .
    log "Disk image extracted to current directory"
fi

# ---------------------------------------------------------------------------
# Step 4 — Extract kernel (optional)
# ---------------------------------------------------------------------------

KERNEL_LAYER="$PULL_DIR/$KERNEL_LAYER_FILE"
if [ -n "$KERNEL_OUT" ]; then
    [ -f "$KERNEL_LAYER" ] || die "kernel layer not found in pulled image (expected $KERNEL_LAYER_FILE)"
    log "Extracting kernel ..."
    KERNEL_EXTRACT_DIR="$WORKDIR/kernel-extract"
    mkdir -p "$KERNEL_EXTRACT_DIR"
    zstd -dc "$KERNEL_LAYER" | tar -xf - -C "$KERNEL_EXTRACT_DIR"
    EXTRACTED_KERNEL=$(find "$KERNEL_EXTRACT_DIR" -maxdepth 2 -type f | head -n 1)
    [ -n "$EXTRACTED_KERNEL" ] || die "no file found after extracting kernel layer"
    mkdir -p "$(dirname "$KERNEL_OUT")"
    mv "$EXTRACTED_KERNEL" "$KERNEL_OUT"
    log "Kernel written to: $KERNEL_OUT"
elif [ -f "$KERNEL_LAYER" ]; then
    log "Extracting kernel ..."
    zstd -dc "$KERNEL_LAYER" | tar -xf - -C .
    log "Kernel extracted to current directory"
fi

log "Done."
