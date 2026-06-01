#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
LAB_DIR="${1:-$SCRIPT_DIR/../qemu-lab}"
QEMU_IMG_BIN="${QEMU_IMG_BIN:-qemu-img}"
UTILS_IMAGE="$LAB_DIR/utils.img"
UTILS_SIZE="${UTILS_SIZE:-256M}"
WASMTIME_VERSION="${WASMTIME_VERSION:-v45.0.0}"
WASMTIME_ARCHIVE="wasmtime-${WASMTIME_VERSION}-x86_64-musl.tar.xz"
WASMTIME_URL="https://github.com/bytecodealliance/wasmtime/releases/download/${WASMTIME_VERSION}/${WASMTIME_ARCHIVE}"

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'missing required command: %s\n' "$1" >&2
    exit 1
  fi
}

download_file() {
  src="$1"
  dst="$2"

  if command -v curl >/dev/null 2>&1; then
    curl -fL "$src" -o "$dst"
    return
  fi

  if command -v wget >/dev/null 2>&1; then
    wget -O "$dst" "$src"
    return
  fi

  printf 'missing downloader: curl or wget\n' >&2
  exit 1
}

cleanup() {
  if [ -n "${UTILS_MOUNT_DEV:-}" ] && [ -n "${UTILS_MOUNT_POINT:-}" ]; then
    hdiutil detach "$UTILS_MOUNT_DEV" >/dev/null 2>&1 || true
  fi
  if [ -n "${UTILS_MOUNT_POINT:-}" ] && [ -d "${UTILS_MOUNT_POINT:-}" ]; then
    rmdir "$UTILS_MOUNT_POINT" >/dev/null 2>&1 || true
  fi
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

populate_utils_macos() {
  dev="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$UTILS_IMAGE" | awk 'NR==1 {print $1}')"
  newfs_msdos -F 32 -v UTILS "$dev" >/dev/null
  hdiutil detach "$dev" >/dev/null

  UTILS_MOUNT_POINT="$TMP_DIR/utilsmnt"
  mkdir -p "$UTILS_MOUNT_POINT"
  UTILS_MOUNT_DEV="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -mountpoint "$UTILS_MOUNT_POINT" "$UTILS_IMAGE" | awk 'NR==1 {print $1}')"

  mkdir -p "$UTILS_MOUNT_POINT/bin"
  cp "$TMP_DIR/wasmtime" "$UTILS_MOUNT_POINT/bin/wasmtime"
}

populate_utils_linux() {
  need_cmd mkfs.vfat
  need_cmd mcopy
  need_cmd mmd

  mkfs.vfat -F 32 -n UTILS "$UTILS_IMAGE" >/dev/null
  mmd -i "$UTILS_IMAGE" ::bin
  mcopy -i "$UTILS_IMAGE" "$TMP_DIR/wasmtime" ::bin/wasmtime
}

need_cmd "$QEMU_IMG_BIN"
need_cmd tar
need_cmd chmod

mkdir -p "$LAB_DIR"
TMP_DIR="$(mktemp -d)"
trap cleanup EXIT

printf 'downloading Wasmtime %s\n' "$WASMTIME_VERSION"
download_file "$WASMTIME_URL" "$TMP_DIR/$WASMTIME_ARCHIVE"

tar -xJf "$TMP_DIR/$WASMTIME_ARCHIVE" -C "$TMP_DIR"
WASMTIME_BIN="$(find "$TMP_DIR" -type f -name wasmtime | head -n1)"
if [ -z "$WASMTIME_BIN" ] || [ ! -f "$WASMTIME_BIN" ]; then
  printf 'Wasmtime archive did not contain ./wasmtime\n' >&2
  exit 1
fi
chmod +x "$WASMTIME_BIN"
cp "$WASMTIME_BIN" "$TMP_DIR/wasmtime"

rm -f "$UTILS_IMAGE"
"$QEMU_IMG_BIN" create -f raw "$UTILS_IMAGE" "$UTILS_SIZE" >/dev/null

case "$(uname -s)" in
  Darwin)
    need_cmd hdiutil
    need_cmd newfs_msdos
    populate_utils_macos
    ;;
  Linux)
    populate_utils_linux
    ;;
  *)
    printf 'unsupported host OS: %s\n' "$(uname -s)" >&2
    exit 1
    ;;
esac

printf 'created:\n'
printf '  %s\n' "$UTILS_IMAGE"
