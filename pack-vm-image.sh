#!/bin/sh
# pack-vm-image.sh — Pack a VM disk image (and optionally a kernel) as an OCI
# image and push it to a container registry using oras.
#
# Supported input formats:
#   Compressed images : .img.gz, .img.bz2, .img.xz, .iso.gz, .iso.bz2, .iso.xz
#   Uncompressed images: .iso, .img, .qcow2, .vmdk, .vhd, .vhdx, etc.
#
# OCI layer format: tar+zstd
# Requires: oras (>=1.0), tar, zstd, gzip, bzip2, xz

set -e

PROG=$(basename "$0")

# ---------------------------------------------------------------------------
# OCI media types
# ---------------------------------------------------------------------------
DISK_MEDIA_TYPE="application/vnd.oci-vm-utils.disk.v1"
KERNEL_MEDIA_TYPE="application/vnd.oci-vm-utils.kernel.v1"
OCI_CONFIG_MEDIA_TYPE="application/vnd.oci.image.config.v1+json"

# Annotation keys used in the manifest and OCI config labels
ANN_DISK_FORMAT="org.oci-vm-utils.disk.format"
ANN_UPLOAD_TIME="org.oci-vm-utils.upload-time"
ANN_UNCOMPRESSED_SIZE="org.oci-vm-utils.uncompressed-disk-size"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
Usage: $PROG [OPTIONS] REGISTRY/IMAGE:TAG

Pack a VM disk image as an OCI image and push it to a container registry.

Options:
  --disk <path>          Disk image: can be compressed (.gz, .bz2, .xz) or uncompressed (required)
  --kernel <path>        Optional kernel image to include as a separate layer
  --arch <arch>          Target architecture: amd64 or arm64 (required)
  --os <os>              OS identifier stored in the OCI config (default: linux)
  --disk-format <fmt>    Disk format label: raw, qcow2, iso, etc.
                         Auto-detected from file extension when possible.
  -h, --help             Show this help and exit

Environment:
  ZSTD_LEVEL             zstd compression level 1-19 (default: 3)

Generated OCI image structure:
  config blob  : application/vnd.oci.image.config.v1+json
                 Contains architecture, os, and a disk-format label.
  disk layer   : application/vnd.oci-vm-utils.disk.v1
                 The disk image packed as a tar.zst archive.
  kernel layer : application/vnd.oci-vm-utils.kernel.v1  (when --kernel is given)
                 The kernel image packed as a tar.zst archive.

Manifest annotations:
  org.oci-vm-utils.upload-time            ISO-8601 timestamp of the push
  org.oci-vm-utils.uncompressed-disk-size Uncompressed disk size in bytes

Examples:
  $PROG --disk ubuntu.img.gz --arch amd64 ghcr.io/user/vms/ubuntu:22.04
  $PROG --disk alpine.iso --kernel vmlinuz --arch arm64 registry.example.com/vms/alpine:3.19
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
    for dep in oras tar zstd gzip bzip2 xz; do
        command -v "$dep" >/dev/null 2>&1 || missing="${missing:+$missing, }$dep"
    done
    if [ -n "$missing" ]; then
        die "missing required tool(s): $missing"
    fi
}

# ---------------------------------------------------------------------------
# Format detection
# ---------------------------------------------------------------------------

# Detect compression format from file extension.
# Prints one of: gz  bz2  xz  (empty string if uncompressed)
detect_compression_format() {
    case "$1" in
        *.gz|*.gzip)   echo "gz"  ;;
        *.bz2|*.bzip2) echo "bz2" ;;
        *.xz)          echo "xz"  ;;
        *)             echo ""    ;;
    esac
}

# Strip compression suffix from filename.
# Returns filename without .gz, .bz2, .xz, etc.
strip_compression_suffix() {
    case "$1" in
        *.gz|*.gzip)   echo "${1%.*}" ;;
        *.bz2|*.bzip2) echo "${1%.*}" ;;
        *.xz)          echo "${1%.*}" ;;
        *)             echo "$1" ;;
    esac
}

# Guess the disk image format from its file extension.
detect_disk_format() {
    case "$1" in
        *.qcow2|*.qcow) echo "qcow2" ;;
        *.vmdk)          echo "vmdk"  ;;
        *.vhd|*.vhdx)    echo "vhd"   ;;
        *.iso)           echo "iso"   ;;
        *)               echo "raw"   ;;
    esac
}

# ---------------------------------------------------------------------------
# Utility functions
# ---------------------------------------------------------------------------

# Return the absolute directory containing $1 without requiring realpath.
abs_dir() {
    ( cd "$(dirname "$1")" && pwd )
}

# Return file size in bytes — portable across Linux (GNU stat) and macOS (BSD stat).
file_size() {
    case "$(uname -s)" in
        Darwin) stat -f %z "$1" ;;
        *)      stat -c %s "$1" ;;
    esac
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

DISK_PATH=""
KERNEL_PATH=""
ARCH=""
OS_ID="linux"
DISK_FORMAT=""
REF=""

while [ $# -gt 0 ]; do
    case "$1" in
        --disk)        DISK_PATH="$2";   shift 2 ;;
        --kernel)      KERNEL_PATH="$2"; shift 2 ;;
        --arch)        ARCH="$2";        shift 2 ;;
        --os)          OS_ID="$2";       shift 2 ;;
        --disk-format) DISK_FORMAT="$2"; shift 2 ;;
        -h|--help)     usage; exit 0 ;;
        --)            shift; REF="$1";  break  ;;
        -*)            die "unknown option: $1" ;;
        *)             REF="$1"; shift ;;
    esac
done

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

if [ -z "$REF" ]; then
    usage >&2
    exit 1
fi

[ -n "$DISK_PATH" ] || die "--disk is required"
[ -n "$ARCH" ]      || die "--arch is required (amd64 or arm64)"
[ -f "$DISK_PATH" ] || die "disk image not found: $DISK_PATH"

if [ -n "$KERNEL_PATH" ]; then
    [ -f "$KERNEL_PATH" ] || die "kernel image not found: $KERNEL_PATH"
fi

case "$ARCH" in
    amd64|arm64) ;;
    *) die "unsupported architecture '$ARCH': use amd64 or arm64" ;;
esac

# Validate file exists and has a supported compression format
DISK_COMPRESSION=$(detect_compression_format "$DISK_PATH")
if [ -z "$DISK_COMPRESSION" ]; then
    # Check that uncompressed file has a recognized disk image extension
    case "$DISK_PATH" in
        *.iso|*.img|*.qcow2|*.qcow|*.vmdk|*.vhd|*.vhdx) ;;
        *) die "unsupported input format for '$(basename "$DISK_PATH")': " \
              "must be a disk image (uncompressed or .gz/.bz2/.xz compressed)" ;;
    esac
fi

check_deps

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

ZSTD_LEVEL="${ZSTD_LEVEL:-3}"

# Layer filenames
DISK_LAYER_FILE="disk.tar.zst"
KERNEL_LAYER_FILE="kernel.tar.zst"

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/pack-vm-XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

log "Work directory: $WORKDIR"

# ---------------------------------------------------------------------------
# Step 1 — Decompress disk image if needed
# ---------------------------------------------------------------------------

if [ -n "$DISK_COMPRESSION" ]; then
    log "Decompressing disk image ($DISK_COMPRESSION) ..."
    RAW_DISK="$WORKDIR/disk.img"
    case "$DISK_COMPRESSION" in
        gz)  gzip -dc "$DISK_PATH" > "$RAW_DISK" ;;
        bz2) bzip2 -dc "$DISK_PATH" > "$RAW_DISK" ;;
        xz)  xz -dc "$DISK_PATH" > "$RAW_DISK" ;;
    esac
    log "Decompressed: $(basename "$DISK_PATH")"
else
    RAW_DISK="$DISK_PATH"
    log "Using disk image: $(basename "$RAW_DISK")"
fi

# Auto-detect disk format from the original filename if not supplied.
if [ -z "$DISK_FORMAT" ]; then
    BASE_NAME=$(strip_compression_suffix "$DISK_PATH")
    DISK_FORMAT=$(detect_disk_format "$BASE_NAME")
fi
log "Disk format: $DISK_FORMAT"

DISK_UNCOMPRESSED_SIZE=$(file_size "$RAW_DISK")
log "Uncompressed disk size: $DISK_UNCOMPRESSED_SIZE bytes"

# ---------------------------------------------------------------------------
# Step 2 — Pack disk image as tar.zst
# ---------------------------------------------------------------------------

log "Compressing disk image with zstd (level $ZSTD_LEVEL) ..."
DISK_LAYER="$WORKDIR/$DISK_LAYER_FILE"
tar -cf - -C "$(abs_dir "$RAW_DISK")" "$(basename "$RAW_DISK")" \
    | zstd -"$ZSTD_LEVEL" -T0 -f -o "$DISK_LAYER"
log "Disk layer: $(du -sh "$DISK_LAYER" | cut -f1)"

# ---------------------------------------------------------------------------
# Step 3 — Pack kernel as tar.zst (optional)
# ---------------------------------------------------------------------------

KERNEL_LAYER=""
if [ -n "$KERNEL_PATH" ]; then
    log "Compressing kernel with zstd (level $ZSTD_LEVEL) ..."
    KERNEL_LAYER="$WORKDIR/$KERNEL_LAYER_FILE"
    tar -cf - -C "$(abs_dir "$KERNEL_PATH")" "$(basename "$KERNEL_PATH")" \
        | zstd -"$ZSTD_LEVEL" -T0 -f -o "$KERNEL_LAYER"
    log "Kernel layer: $(du -sh "$KERNEL_LAYER" | cut -f1)"
fi

# ---------------------------------------------------------------------------
# Step 4 — Create OCI config JSON
# ---------------------------------------------------------------------------
# The config carries the target architecture, OS, and a disk-format label,
# matching the pattern used by tart (github.com/cirruslabs/tart).

CONFIG_FILE="$WORKDIR/config.json"
printf '{\n  "architecture": "%s",\n  "os": "%s",\n  "config": {\n    "Labels": {\n      "%s": "%s"\n    }\n  }\n}\n' \
    "$ARCH" "$OS_ID" "$ANN_DISK_FORMAT" "$DISK_FORMAT" \
    > "$CONFIG_FILE"

log "OCI config: arch=$ARCH os=$OS_ID disk-format=$DISK_FORMAT"

# ---------------------------------------------------------------------------
# Step 5 — Push to registry with oras
# ---------------------------------------------------------------------------

UPLOAD_TIME=$(date -u "+%Y-%m-%dT%H:%M:%SZ")

log "Pushing OCI image to $REF ..."

# Build positional arguments: reference followed by layer files with media types.
set -- "$REF"
set -- "$@" "$DISK_LAYER_FILE:$DISK_MEDIA_TYPE"
[ -n "$KERNEL_LAYER" ] && set -- "$@" "$KERNEL_LAYER_FILE:$KERNEL_MEDIA_TYPE"

# Push from work directory using relative paths
( cd "$WORKDIR" && oras push \
    --config "config.json:$OCI_CONFIG_MEDIA_TYPE" \
    --annotation "${ANN_UPLOAD_TIME}=${UPLOAD_TIME}" \
    --annotation "${ANN_UNCOMPRESSED_SIZE}=${DISK_UNCOMPRESSED_SIZE}" \
    "$@" )

log "Successfully pushed: $REF"
