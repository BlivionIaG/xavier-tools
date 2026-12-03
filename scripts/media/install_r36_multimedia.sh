#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

# Isolate R36.5.2 multimedia/NVDEC/NVENC/VIC/NVJPG userland libraries under
# /opt/xavier-media/r36 so system Arch v4l-utils / ffmpeg stay untouched.
MEDIA_PREFIX="/opt/xavier-media/r36"
LIB_DIR="$MEDIA_PREFIX/lib"
INC_DIR="$MEDIA_PREFIX/include"
UDEV_RULE="/etc/udev/rules.d/99-xavier-v4l2-media.rules"
L4T_EULA_URL="https://developer.download.nvidia.com/embedded/L4T/r36_Release_v5.0/release/Tegra_Software_License_Agreement-Tegra-Linux.txt"
ACCEPT_NVIDIA_EULA=${ACCEPT_NVIDIA_EULA:-0}

DEBS=(
  "nvidia-l4t-nvsci_36.5.2-20260716114719_arm64.deb|087c036e14dc15828ae3ef0a180639e3c4025906d9aa40fbf89479931663aa8d|https://repo.download.nvidia.com/jetson/t234/pool/main/n/nvidia-l4t-nvsci"
  "nvidia-l4t-multimedia-utils_36.5.2-20260716114719_arm64.deb|9ccb48b11743bf69c3d43352b81f25b87b5613ebb69b43b1bf55e18f15867458|https://repo.download.nvidia.com/jetson/t234/pool/main/n/nvidia-l4t-multimedia-utils"
  "nvidia-l4t-multimedia_36.5.2-20260716114719_arm64.deb|933d023cb2a0a129102c50035664fcec9a7a03059dd16830905f0f3569c39bbd|https://repo.download.nvidia.com/jetson/t234/pool/main/n/nvidia-l4t-multimedia"
)

MEDIA_PATTERNS=(
  "libnvbuf_fdmap.so*"
  "libnvbufsurface.so*"
  "libnvbufsurftransform.so*"
  "libnvcuvidv4l2.so"
  "libnvdecode2eglimage.so"
  "libnveventlib.so"
  "libnvexif.so"
  "libnvjpeg.so"
  "libnvmedia*.so"
  "libnvmm*.so"
  "libnvmmlite*.so"
  "libnvofsdk.so"
  "libnvparser.so"
  "libnvsci*.so*"
  "libnvtracebuf.so"
  "libnvtvmr*.so"
  "libnvv4l2.so"
  "libnvv4lconvert.so"
  "libnvvideo.so"
  "libnvvideoencode_ppe.so"
  "libtegrav4l2.so"
  "libv4l2.so.0"
  "libv4l2_nvargus.so"
  "libv4l2_nvcuvidvideocodec.so"
  "libv4l2_nvvideocodec.so"
  "libv4lconvert.so.0"
)

STAGE_DIR=
cleanup() {
  [[ -z $STAGE_DIR ]] || rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT

usage() {
  cat >&2 <<EOF
usage: $0 [--accept-nvidia-eula] install <--from-debs | --from-container [IMAGE] | EXTRACTED_DIR>
       $0 status
       $0 uninstall

NVIDIA L4T packages fetched via --from-debs are subject to the NVIDIA Driver
License Agreement:
  $L4T_EULA_URL
Pass --accept-nvidia-eula or set ACCEPT_NVIDIA_EULA=1 for non-interactive runs.
EOF
}

require_nvidia_eula() {
  if [[ $ACCEPT_NVIDIA_EULA == 1 ]]; then
    return 0
  fi
  cat >&2 <<EOF
The L4T R36.5.2 multimedia packages fetched from repo.download.nvidia.com are
proprietary NVIDIA software governed by the NVIDIA Driver License Agreement:
  $L4T_EULA_URL
By proceeding, you accept those license terms on this device (fetch-only; never
redistribute extracted libraries).
EOF
  if [[ -t 0 ]]; then
    local reply
    read -r -p "Accept NVIDIA L4T Driver License terms and download? [yes/NO] " reply
    [[ $reply == "yes" ]] || { echo "Aborted: NVIDIA EULA not accepted." >&2; exit 2; }
    ACCEPT_NVIDIA_EULA=1
  else
    echo "Refusing non-interactive download without --accept-nvidia-eula or ACCEPT_NVIDIA_EULA=1." >&2
    exit 2
  fi
}

patch_elf_rpath() {
  local f=$1
  command -v patchelf >/dev/null || return 0
  if readelf -h "$f" >/dev/null 2>&1; then
    patchelf --force-rpath --set-rpath '$ORIGIN:/usr/lib/aarch64-linux-gnu/nvidia:/usr/lib' "$f" || true
  fi
}

install_libs_from_dir() {
  local src_dir=$1 f pat
  install -d -m 0755 -o root -g root "$LIB_DIR" "$INC_DIR"
  shopt -s nullglob
  for pat in "${MEDIA_PATTERNS[@]}"; do
    for f in "$src_dir"/$pat; do
      local base
      base=$(basename "$f")
      # Keep host l4t-r36-core's libnvsciipc.so as authoritative in /usr/lib/aarch64-linux-gnu/nvidia
      [[ $base == libnvsciipc.so* ]] && continue
      if [[ -L $f ]]; then
        ln -snf "$(readlink "$f")" "$LIB_DIR/$base"
      elif [[ -f $f ]]; then
        install -m 0755 -o root -g root "$f" "$LIB_DIR/$base"
        patch_elf_rpath "$LIB_DIR/$base"
      fi
    done
  done
  shopt -u nullglob
}

install_udev_rules() {
  install -d -m 0755 -o root -g root "$(dirname "$UDEV_RULE")"
  cat >"$UDEV_RULE" <<'EOF'
KERNEL=="15480000.nvdec", DRIVER=="tegra-nvdec", ACTION=="bind", RUN+="/bin/mknod -m 666 /dev/v4l2-nvdec c 1 3"
KERNEL=="154c0000.nvenc", DRIVER=="tegra-nvenc", ACTION=="bind", RUN+="/bin/mknod -m 666 /dev/v4l2-nvenc c 1 3"
EOF
  chmod 0644 "$UDEV_RULE"
  [[ -e /dev/v4l2-nvdec ]] || mknod -m 666 /dev/v4l2-nvdec c 1 3 || true
  [[ -e /dev/v4l2-nvenc ]] || mknod -m 666 /dev/v4l2-nvenc c 1 3 || true
}

verify_runtime() {
  local ok=1 lib
  for lib in libtegrav4l2.so libnvvideo.so libnvbufsurface.so.1.0.0 libnvbufsurftransform.so.1.0.0 libnvjpeg.so; do
    if [[ ! -e "$LIB_DIR/$lib" ]]; then
      echo "MISSING: $LIB_DIR/$lib" >&2
      ok=0
      continue
    fi
    if ldd "$LIB_DIR/$lib" 2>&1 | grep -q "not found"; then
      echo "UNRESOLVED deps in $LIB_DIR/$lib:" >&2
      ldd "$LIB_DIR/$lib" | grep "not found" >&2
      ok=0
    fi
  done
  ((ok)) || exit 1
}

POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --accept-nvidia-eula) ACCEPT_NVIDIA_EULA=1 ;;
    -h|--help) usage; exit 0 ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done

cmd=${POSITIONAL[0]:-status}
src_arg=${POSITIONAL[1]:-}
opt_arg=${POSITIONAL[2]:-}

case "$cmd" in
  install)
    [[ -n $src_arg ]] || { usage; exit 2; }
    if [[ $src_arg == "--from-debs" ]]; then
      require_nvidia_eula
      command -v curl >/dev/null || { echo "curl required" >&2; exit 2; }
      command -v bsdtar >/dev/null || { echo "bsdtar required" >&2; exit 2; }
      command -v sha256sum >/dev/null || { echo "sha256sum required" >&2; exit 2; }
      STAGE_DIR=$(mktemp -d)
      mkdir -p "$STAGE_DIR/debs" "$STAGE_DIR/root"
      for spec in "${DEBS[@]}"; do
        IFS='|' read -r deb sha url <<<"$spec"
        curl -fL --retry 3 -o "$STAGE_DIR/debs/$deb" "${url}/${deb}"
        got=$(sha256sum "$STAGE_DIR/debs/$deb" | awk '{print $1}')
        [[ $got == "$sha" ]] || { echo "sha256 mismatch for $deb ($got != $sha)" >&2; exit 1; }
        bsdtar -xOf "$STAGE_DIR/debs/$deb" 'data.tar.*' | bsdtar -xpf - --no-same-owner -C "$STAGE_DIR/root"
      done
      for d in "$STAGE_DIR/root/usr/lib/aarch64-linux-gnu/nvidia" "$STAGE_DIR/root/usr/lib/aarch64-linux-gnu/tegra"; do
        [[ -d $d ]] && install_libs_from_dir "$d"
      done
      if [[ -d "$STAGE_DIR/root/usr/src/jetson_multimedia_api/include" ]]; then
        for h in nvbufsurface.h nvbufsurftransform.h v4l2_nv_extensions.h; do
          [[ -f "$STAGE_DIR/root/usr/src/jetson_multimedia_api/include/$h" ]] && \
            install -m 0644 -o root -g root "$STAGE_DIR/root/usr/src/jetson_multimedia_api/include/$h" "$INC_DIR/$h"
        done
      fi
    elif [[ $src_arg == "--from-container" ]]; then
      img=${opt_arg:-xavier-deepstream:7.0}
      command -v docker >/dev/null || { echo "docker required" >&2; exit 2; }
      STAGE_DIR=$(mktemp -d)
      cid=$(docker create "$img" true)
      trap 'docker rm -f "$cid" >/dev/null 2>&1 || true; cleanup' EXIT
      docker cp "$cid:/usr/lib/aarch64-linux-gnu/nvidia-container" "$STAGE_DIR/libs"
      install_libs_from_dir "$STAGE_DIR/libs"
      install -d -m 0755 -o root -g root "$INC_DIR"
      for h in nvbufsurface.h nvbufsurftransform.h; do
        docker cp "$cid:/opt/nvidia/deepstream/deepstream-7.0/sources/includes/$h" "$INC_DIR/$h" 2>/dev/null || true
      done
      docker rm -f "$cid" >/dev/null 2>&1 || true
    elif [[ -d $src_arg ]]; then
      install_libs_from_dir "$src_arg"
    else
      usage
      exit 2
    fi
    install_udev_rules
    verify_runtime
    echo "R36_MULTIMEDIA_INSTALL_OK prefix=$MEDIA_PREFIX libs=$(find "$LIB_DIR" -maxdepth 1 -name '*.so*' | wc -l)"
    ;;
  status)
    echo "MEDIA_PREFIX=$MEDIA_PREFIX"
    ls -la /dev/v4l2-nvdec /dev/v4l2-nvenc "$LIB_DIR/libtegrav4l2.so" "$LIB_DIR/libnvbufsurface.so.1.0.0" 2>/dev/null || true
    if [[ -d $LIB_DIR ]]; then
      verify_runtime
      echo "R36_MULTIMEDIA_STATUS_OK libs=$(find "$LIB_DIR" -maxdepth 1 -name '*.so*' | wc -l)"
    else
      echo "R36_MULTIMEDIA_NOT_INSTALLED"
      exit 1
    fi
    ;;
  uninstall)
    rm -rf -- "$MEDIA_PREFIX"
    echo "removed $MEDIA_PREFIX"
    ;;
  *)
    usage
    exit 2
    ;;
esac
