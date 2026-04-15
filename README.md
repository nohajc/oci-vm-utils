# oci-vm-utils

Shell scripts for packaging VM disk images (and kernels) as OCI container images,
enabling distribution and storage via any standard container registry.

Inspired by [tart](https://github.com/cirruslabs/tart)'s OCI-based macOS VM image format.
Works on Linux and macOS.

## Dependencies

| Tool | Purpose |
|------|---------|
| [oras](https://oras.land) ≥ 1.0 | Push/pull OCI artifacts |
| `tar` | Layer archiving |
| `zstd` | Layer compression/decompression |
| `gzip`, `bzip2`, `xz` | Image decompression |
| `jq` | JSON parsing (unpack, show) |

```sh
# macOS
brew install oras zstd jq docker-credential-helper

# Debian / Ubuntu
apt install zstd jq
# oras: https://oras.land/docs/installation
```

## Registry Authentication

To push images to a container registry (e.g., GHCR), you need to authenticate with oras.

### GitHub Container Registry (GHCR)

1. **Create a personal access token** with the following scopes:
   - `read:packages`
   - `write:packages`
   - `delete:packages`

2. **Configure credential storage** (macOS):
   ```sh
   brew install docker-credential-helper
   ```

3. **Set up Docker config**:
   Create or edit `~/.docker/config.json`:
   ```json
   {
     "credsStore": "osxkeychain"
   }
   ```

4. **Login to GHCR**:
   ```sh
   export CR_PAT=<your_personal_access_token>
   export GITHUB_USER=<your_github_username>
   echo $CR_PAT | oras login ghcr.io -u $GITHUB_USER --password-stdin
   ```

After authentication, you can push images to `ghcr.io/YOUR_USER/vms/IMAGE:TAG`.

## Scripts

### pack-vm-image.sh

Pack a VM disk image (and optional kernel) as an OCI image and push it to a registry.

```
./pack-vm-image.sh [OPTIONS] REGISTRY/IMAGE:TAG
```

| Option | Description |
|--------|-------------|
| `--disk <path>` | Disk image: compressed (`.gz`, `.bz2`, `.xz`) or uncompressed (required) |
| `--kernel <path>` | Optional kernel image |
| `--arch <arch>` | Target architecture: `amd64` or `arm64` **(required)** |
| `--os <os>` | OS identifier in the OCI config (default: `linux`) |
| `--disk-format <fmt>` | Disk format label: `raw`, `qcow2`, `iso`, etc. (auto-detected) |
| `-h, --help` | Show help |

`ZSTD_LEVEL` env var controls zstd compression level 1–19 (default: `3`).

```sh
# Push a gzip-compressed disk image
./pack-vm-image.sh \
  --disk ubuntu-22.04.img.gz \
  --arch amd64 \
  ghcr.io/my-org/vms/ubuntu:22.04

# Push an xz-compressed ISO with a kernel using higher compression
ZSTD_LEVEL=9 ./pack-vm-image.sh \
  --disk alpine.iso.xz \
  --kernel vmlinuz \
  --arch arm64 \
  registry.example.com/vms/alpine:3.19
```

### show-vm-image.sh

Display metadata for an OCI VM image without pulling any disk data. Fetches only the manifest and config blob.

```
./show-vm-image.sh [OPTIONS] REGISTRY/IMAGE:TAG
```

| Option | Description |
|--------|-------------|
| `--raw` | Also print the raw manifest and config JSON |
| `-h, --help` | Show help |

```sh
$ ./show-vm-image.sh ghcr.io/my-org/vms/ubuntu:22.04

Image:  ghcr.io/my-org/vms/ubuntu:22.04

Platform
  Architecture:        amd64
  OS:                  linux
  Disk format:         raw

Layers
  disk:                1.18 GB compressed  /  2.00 GB uncompressed
    digest:            sha256:3a6f...
  kernel:              (not present)

Metadata
  Uploaded:            2026-04-15T20:13:30Z
  Config digest:       sha256:9c2b...
```

Pass `--raw` to also dump the manifest and config JSON at the end.

### unpack-vm-image.sh

Pull an OCI VM image from a registry and extract the disk image (and optional kernel).

```
./unpack-vm-image.sh [OPTIONS] REGISTRY/IMAGE:TAG
```

| Option | Description |
|--------|-------------|
| `--disk-out <path>` | Write extracted disk image to this path (optional) |
| `--kernel-out <path>` | Write extracted kernel to this path (optional) |
| `-h, --help` | Show help |

If `--disk-out` or `--kernel-out` are not provided, files are extracted to the current working directory using their original filenames from the archive.

```sh
# Pull and extract to current directory (uses original filenames)
./unpack-vm-image.sh ghcr.io/my-org/vms/ubuntu:22.04

# Extract disk to a specific path
./unpack-vm-image.sh \
  --disk-out ubuntu-22.04.img \
  ghcr.io/my-org/vms/ubuntu:22.04

# Extract both disk and kernel to specific paths
./unpack-vm-image.sh \
  --disk-out alpine.img \
  --kernel-out vmlinuz \
  registry.example.com/vms/alpine:3.19
```

## OCI image format

Each image follows the standard OCI image manifest format with custom media types.

**Config blob** (`application/vnd.oci.image.config.v1+json`):

```json
{
  "architecture": "amd64",
  "os": "linux",
  "config": {
    "Labels": {
      "org.oci-vm-utils.disk.format": "raw"
    }
  }
}
```

**Layers:**

| Media type | Content |
|------------|---------|
| `application/vnd.oci-vm-utils.disk.v1` | Disk image packed as `disk.tar.zst` |
| `application/vnd.oci-vm-utils.kernel.v1` | Kernel packed as `kernel.tar.zst` *(optional)* |

**Manifest annotations:**

| Key | Value |
|-----|-------|
| `org.oci-vm-utils.upload-time` | ISO-8601 push timestamp |
| `org.oci-vm-utils.uncompressed-disk-size` | Uncompressed disk size in bytes |
