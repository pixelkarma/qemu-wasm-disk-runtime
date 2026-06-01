#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TARGET_DIR="${1:-$SCRIPT_DIR/example}"
APP_BUILDER="$SCRIPT_DIR/scripts/build-app-images.sh"
UTILS_BUILDER="$SCRIPT_DIR/scripts/build-utils-image.sh"
LAB_DIR="${LAB_DIR:-$SCRIPT_DIR/qemu-lab}"
ISO_DIR="$LAB_DIR/iso"
ISO_NAME="alpine-virt-3.23.4-x86_64.iso"
ISO_URL="https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/$ISO_NAME"
ISO_PATH="$ISO_DIR/$ISO_NAME"
UTILS_IMAGE="$LAB_DIR/utils.img"

need_file() {
  if [ ! -f "$1" ]; then
    printf 'missing required file: %s\n' "$1" >&2
    exit 1
  fi
}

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

need_file "$APP_BUILDER"
need_file "$UTILS_BUILDER"
need_cmd mkdir
need_cmd rm

mkdir -p "$ISO_DIR"

if [ ! -f "$ISO_PATH" ]; then
  printf 'downloading %s\n' "$ISO_URL"
  download_file "$ISO_URL" "$ISO_PATH"
else
  printf 'using existing ISO: %s\n' "$ISO_PATH"
fi

printf 'building shared utils image: %s\n' "$UTILS_IMAGE"
"$UTILS_BUILDER" "$LAB_DIR"

printf 'target directory: %s\n' "$TARGET_DIR"
rm -rf "$TARGET_DIR"
mkdir -p "$TARGET_DIR"

"$APP_BUILDER" "$TARGET_DIR" "$ISO_PATH" "$UTILS_IMAGE"

printf '\nbuild complete:\n'
printf '  %s/start.sh\n' "$TARGET_DIR"
printf '  %s/app.img\n' "$TARGET_DIR"
printf '  %s/data.img\n' "$TARGET_DIR"
printf '\nISO retained at:\n'
printf '  %s\n' "$ISO_PATH"
printf '\nUtils image retained at:\n'
printf '  %s\n' "$UTILS_IMAGE"
