#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUTPUT_DIR="${1:-$SCRIPT_DIR/../example}"
ISO_PATH="${2:-}"
UTILS_IMAGE_PATH="${3:-}"
QEMU_IMG_BIN="${QEMU_IMG_BIN:-qemu-img}"
APP_IMAGE="$OUTPUT_DIR/app.img"
DATA_IMAGE="$OUTPUT_DIR/data.img"
START_SCRIPT="$OUTPUT_DIR/start.sh"
APP_SIZE="${APP_SIZE:-64M}"
DATA_SIZE="${DATA_SIZE:-128M}"
WASMTIME_APP_DIR="${WASMTIME_APP_DIR:-$SCRIPT_DIR/../apps/wasmtime-csv-demo}"
WASMTIME_APP_WASM="$WASMTIME_APP_DIR/target/wasm32-wasip1/release/wasmtime_csv_demo.wasm"
LAB_DIR="${LAB_DIR:-$SCRIPT_DIR/../qemu-lab}"
WASI_SDK_VERSION="${WASI_SDK_VERSION:-26}"
WASI_SDK_FULL_VERSION="${WASI_SDK_FULL_VERSION:-26.0}"
WASI_SDK_DIR="$LAB_DIR/toolchains/wasi-sdk-$WASI_SDK_FULL_VERSION"

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'missing required command: %s\n' "$1" >&2
    exit 1
  fi
}

need_file() {
  if [ ! -f "$1" ]; then
    printf 'missing required file: %s\n' "$1" >&2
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

host_arch() {
  case "$(uname -m)" in
    arm64|aarch64)
      printf 'arm64'
      ;;
    x86_64|amd64)
      printf 'x86_64'
      ;;
    *)
      printf 'unsupported host architecture: %s\n' "$(uname -m)" >&2
      exit 1
      ;;
  esac
}

host_os() {
  case "$(uname -s)" in
    Darwin)
      printf 'macos'
      ;;
    Linux)
      printf 'linux'
      ;;
    *)
      printf 'unsupported host OS: %s\n' "$(uname -s)" >&2
      exit 1
      ;;
  esac
}

cleanup() {
  if [ -n "${APP_MOUNT_DEV:-}" ] && [ -n "${APP_MOUNT_POINT:-}" ]; then
    hdiutil detach "$APP_MOUNT_DEV" >/dev/null 2>&1 || true
  fi
  if [ -n "${APP_MOUNT_POINT:-}" ] && [ -d "${APP_MOUNT_POINT:-}" ]; then
    rmdir "$APP_MOUNT_POINT" >/dev/null 2>&1 || true
  fi
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

create_raw_image() {
  path="$1"
  size="$2"
  "$QEMU_IMG_BIN" create -f raw "$path" "$size" >/dev/null
}

format_data_image() {
  local mkfs_ext4_bin

  case "$(uname -s)" in
    Darwin)
      mkfs_ext4_bin="$(brew --prefix e2fsprogs 2>/dev/null)/sbin/mkfs.ext4"
      need_file "$mkfs_ext4_bin"
      ;;
    Linux)
      mkfs_ext4_bin="${MKFS_EXT4_BIN:-mkfs.ext4}"
      need_cmd "$mkfs_ext4_bin"
      ;;
    *)
      printf 'unsupported host OS for ext4 formatting: %s\n' "$(uname -s)" >&2
      exit 1
      ;;
  esac

  "$mkfs_ext4_bin" -F -L STATE "$DATA_IMAGE" >/dev/null
}

write_app_init() {
  local init_dst="$1"
  cat >"$init_dst" <<'EOF'
#!/bin/sh
set -eu

STATE_DIR="/srv/state"
APP_DIR="/srv/app"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --state)
      STATE_DIR="$2"
      shift 2
      ;;
    --app)
      APP_DIR="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

LOG_DIR="$STATE_DIR/logs"
LOG_FILE="$LOG_DIR/wasmtime.log"
CSV_FILE="$STATE_DIR/requests.csv"

mkdir -p "$LOG_DIR" "$STATE_DIR/cache" "$(dirname "$CSV_FILE")"
echo "starting Wasmtime CSV service on :3000" >>"$LOG_FILE"
echo "csv log file: $CSV_FILE" >>"$LOG_FILE"

cd "$STATE_DIR"
export PATH="/srv/utils/bin:$PATH"
export HOME="/home/app"
export XDG_CACHE_HOME="$STATE_DIR/cache"

echo "warming Wasmtime module cache" >>"$LOG_FILE"
: >"$STATE_DIR/.warmup"
wasmtime run --dir /srv/state "$APP_DIR/app.wasm" >/dev/null 2>>"$LOG_FILE" || {
  echo "warmup failed with status $?" >>"$LOG_FILE"
  rm -f "$STATE_DIR/.warmup"
}

while true; do
  echo "waiting for request on :3000" >>"$LOG_FILE"
  socat \
    TCP-LISTEN:3000,reuseaddr,backlog=16 \
    SYSTEM:"wasmtime run --dir /srv/state $APP_DIR/app.wasm",stderr \
    >>"$LOG_FILE" 2>&1 || echo "socat exited with status $?" >>"$LOG_FILE"
done
EOF
}

ensure_wasi_sdk() {
  local existing_sdk
  existing_sdk="$(find "$LAB_DIR/toolchains" -maxdepth 1 -type d -name "wasi-sdk-${WASI_SDK_FULL_VERSION}-*" 2>/dev/null | head -n1 || true)"
  if [ -n "$existing_sdk" ] && [ -x "$existing_sdk/bin/clang" ]; then
    WASI_SDK_DIR="$existing_sdk"
    return
  fi

  if [ -x "$WASI_SDK_DIR/bin/clang" ]; then
    return
  fi

  need_cmd tar

  local arch
  local os
  local archive
  local url
  arch="$(host_arch)"
  os="$(host_os)"
  archive="wasi-sdk-${WASI_SDK_FULL_VERSION}-${arch}-${os}.tar.gz"
  url="https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-${WASI_SDK_VERSION}/${archive}"

  mkdir -p "$LAB_DIR/toolchains"
  printf 'downloading WASI SDK %s\n' "$WASI_SDK_FULL_VERSION"
  download_file "$url" "$TMP_DIR/$archive"
  tar -xzf "$TMP_DIR/$archive" -C "$LAB_DIR/toolchains"

  existing_sdk="$(find "$LAB_DIR/toolchains" -maxdepth 1 -type d -name "wasi-sdk-${WASI_SDK_FULL_VERSION}-*" 2>/dev/null | head -n1 || true)"
  if [ -z "$existing_sdk" ] || [ ! -x "$existing_sdk/bin/clang" ]; then
    printf 'unable to locate extracted WASI SDK clang under %s\n' "$LAB_DIR/toolchains" >&2
    exit 1
  fi
  WASI_SDK_DIR="$existing_sdk"
}

build_wasmtime_app() {
  need_cmd cargo
  need_file "$WASMTIME_APP_DIR/Cargo.toml"
  ensure_wasi_sdk

  WASI_SDK_PATH="$WASI_SDK_DIR" \
  CC_wasm32_wasip1="$WASI_SDK_DIR/bin/clang" \
  AR_wasm32_wasip1="$WASI_SDK_DIR/bin/llvm-ar" \
    cargo build \
      --manifest-path "$WASMTIME_APP_DIR/Cargo.toml" \
      --target wasm32-wasip1 \
      --release

  need_file "$WASMTIME_APP_WASM"
}

stage_app_files() {
  local app_stage_dir="$1"
  mkdir -p "$app_stage_dir"
  write_app_init "$app_stage_dir/init"
  cp "$WASMTIME_APP_WASM" "$app_stage_dir/app.wasm"
}

populate_app_macos() {
  dev="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$APP_IMAGE" | awk 'NR==1 {print $1}')"
  newfs_msdos -F 32 -v APP "$dev" >/dev/null
  hdiutil detach "$dev" >/dev/null

  APP_MOUNT_POINT="$TMP_DIR/appmnt"
  mkdir -p "$APP_MOUNT_POINT"
  APP_MOUNT_DEV="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -mountpoint "$APP_MOUNT_POINT" "$APP_IMAGE" | awk 'NR==1 {print $1}')"

  stage_app_files "$APP_MOUNT_POINT"
}

populate_app_linux() {
  need_cmd mkfs.vfat
  need_cmd mcopy

  mkfs.vfat -F 32 -n APP "$APP_IMAGE" >/dev/null

  APP_SRC="$TMP_DIR/appsrc"
  stage_app_files "$APP_SRC"

  mcopy -i "$APP_IMAGE" "$APP_SRC/init" ::
  mcopy -i "$APP_IMAGE" "$APP_SRC/app.wasm" ::
}

write_start_script() {
  need_file "$ISO_PATH"
  need_file "$UTILS_IMAGE_PATH"

  cat >"$START_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

DIR="\$(CDPATH= cd -- "\$(dirname -- "\$0")" && pwd)"
ISO_PATH="${ISO_PATH}"
UTILS_IMAGE="${UTILS_IMAGE_PATH}"
APP_IMAGE="\$DIR/app.img"
DATA_IMAGE="\$DIR/data.img"
QEMU_BIN="\${QEMU_BIN:-qemu-system-x86_64}"
HOST_PORT="\${HOST_PORT:-3000}"
GUEST_PORT="\${GUEST_PORT:-3000}"
SHUTDOWN_HOST_PORT="\${SHUTDOWN_HOST_PORT:-3022}"
SHUTDOWN_GUEST_PORT="\${SHUTDOWN_GUEST_PORT:-3022}"

need_cmd() {
  if ! command -v "\$1" >/dev/null 2>&1; then
    printf 'missing required command: %s\n' "\$1" >&2
    exit 1
  fi
}

send_shutdown() {
  need_cmd python3

  python3 - "\$SHUTDOWN_HOST_PORT" <<'PY'
import socket
import sys

port = int(sys.argv[1])

with socket.create_connection(("127.0.0.1", port), timeout=5):
    print("sent guest shutdown request")
PY
}

select_accel() {
  os="\$(uname -s)"
  arch="\$(uname -m)"

  case "\$os" in
    Linux)
      if [ "\$arch" = "x86_64" ] && [ -e /dev/kvm ]; then
        printf 'kvm:tcg'
      else
        printf 'tcg'
      fi
      ;;
    Darwin)
      if [ "\$arch" = "x86_64" ]; then
        printf 'hvf:tcg'
      else
        printf 'tcg'
      fi
      ;;
    *)
      printf 'tcg'
      ;;
  esac
}

need_cmd "\$QEMU_BIN"
need_cmd python3

if [ "\${1:-run}" = "shutdown" ]; then
  send_shutdown
  exit 0
fi

for path in "\$ISO_PATH" "\$UTILS_IMAGE" "\$APP_IMAGE" "\$DATA_IMAGE"; do
  if [ ! -f "\$path" ]; then
    printf 'missing required file: %s\n' "\$path" >&2
    exit 1
  fi
done

ACCEL="\$(select_accel)"

python3 - "\$QEMU_BIN" "\$ISO_PATH" "\$UTILS_IMAGE" "\$APP_IMAGE" "\$DATA_IMAGE" "\$ACCEL" "\$HOST_PORT" "\$GUEST_PORT" "\$SHUTDOWN_HOST_PORT" "\$SHUTDOWN_GUEST_PORT" <<'PY'
import os
import re
import select
import subprocess
import sys
import time

qemu_bin, iso_path, utils_image, app_image, data_image, accel, host_port, guest_port, shutdown_host_port, shutdown_guest_port = sys.argv[1:]

cmd = [
    qemu_bin,
    "-name", "iso-provisioned-app",
    "-m", "512",
    "-smp", "1",
    "-machine", f"accel={accel}",
    "-cpu", "max",
    "-nic", f"user,model=virtio-net-pci,hostfwd=tcp::{host_port}-:{guest_port},hostfwd=tcp::" +
            f"{shutdown_host_port}-:{shutdown_guest_port}",
    "-display", "none",
    "-monitor", "none",
    "-serial", "stdio",
    "-cdrom", iso_path,
    "-boot", "d",
    "-drive", f"file={data_image},if=virtio,format=raw,cache=directsync",
    "-drive", f"file={app_image},if=virtio,format=raw,readonly=on",
    "-drive", f"file={utils_image},if=virtio,format=raw,readonly=on",
]

proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
state = {"login": False, "sent": False}
buffer = ""

def send(text):
    proc.stdin.write(text)
    proc.stdin.flush()

while proc.poll() is None:
    ready, _, _ = select.select([proc.stdout.fileno()], [], [], 0.25)
    if not ready:
        continue

    data = os.read(proc.stdout.fileno(), 4096)
    if not data:
        break

    chunk = data.decode("utf-8", errors="replace")
    sys.stdout.write(chunk)
    sys.stdout.flush()
    buffer = (buffer + chunk)[-8192:]

    if not state["login"] and re.search(r"login:\s*$", buffer):
        send("root\n")
        state["login"] = True

    if state["login"] and not state["sent"] and re.search(r"(localhost|alpine).*#\s*$|~\s*#\s*$", buffer):
        send("iface=\$(ip -o link show | awk -F': ' '\$2 != \"lo\" {print \$2; exit}')\n")
        send("ip link set \"\$iface\" up\n")
        send("udhcpc -i \"\$iface\" || true\n")
        send("printf 'nameserver 10.0.2.3\\n' >/etc/resolv.conf\n")
        send("printf 'http://dl-cdn.alpinelinux.org/alpine/v3.23/main\\n' >/etc/apk/repositories\n")
        send("apk update\n")
        send("apk add --no-cache e2fsprogs e2fsprogs-extra libgcc socat util-linux\n")
        send("mkdir -p /srv/state /srv/app /srv/utils\n")
        send("if ! blkid /dev/vda >/dev/null 2>&1; then\n")
        send("  echo 'state disk is missing a recognizable filesystem; refusing to format automatically'\n")
        send("  poweroff -f || halt -f || exit 1\n")
        send("fi\n")
        send("if ! tune2fs -l /dev/vda >/dev/null 2>&1; then\n")
        send("  echo 'state disk is unreadable; refusing to continue'\n")
        send("  poweroff -f || halt -f || exit 1\n")
        send("fi\n")
        send("if tune2fs -l /dev/vda | grep -q 'Filesystem state:[[:space:]]*clean'; then\n")
        send("  echo 'state disk is clean'\n")
        send("else\n")
        send("  echo 'state disk needs repair; running e2fsck'\n")
        send("  if ! e2fsck -p /dev/vda && ! e2fsck -y /dev/vda; then\n")
        send("    echo 'state disk repair failed; powering off'\n")
        send("    poweroff -f || halt -f || exit 1\n")
        send("  fi\n")
        send("fi\n")
        send("mount -t ext4 /dev/vda /srv/state\n")
        send("mount -o ro /dev/vdb /srv/app\n")
        send("mount -o ro /dev/vdc /srv/utils\n")
        send("socat TCP-LISTEN:%s,reuseaddr,fork EXEC:'/sbin/poweroff',nofork &\n" % shutdown_guest_port)
        send("PATH=/srv/utils/bin:\$PATH wasmtime --version || true\n")
        send("addgroup -S app || true\n")
        send("adduser -S -D -H -h /home/app -G app app || true\n")
        send("mkdir -p /home/app /srv/state/logs /srv/state/data /srv/state/tmp\n")
        send("chown -R app:app /home/app /srv/state\n")
        send("runuser -u app -- /bin/sh -c 'PATH=/srv/utils/bin:\$PATH; export PATH; /bin/sh /srv/app/init --state /srv/state --app /srv/app' &\n")
        send("for i in \$(seq 1 180); do netstat -ltn 2>/dev/null | grep -q ':3000' && break; sleep 1; done\n")
        send("ps | grep '[s]ocat' || { echo 'socat listener is not running'; cat /srv/state/logs/wasmtime.log 2>/dev/null || true; }\n")
        send("netstat -ltn 2>/dev/null || true\n")
        send("echo READY: http://127.0.0.1:%s/\n" % host_port)
        state["sent"] = True

raise SystemExit(proc.returncode or 0)
PY
EOF

  chmod +x "$START_SCRIPT"
}

if [ -z "$ISO_PATH" ] || [ -z "$UTILS_IMAGE_PATH" ]; then
  printf 'usage: %s OUTPUT_DIR ISO_PATH UTILS_IMAGE_PATH\n' "$0" >&2
  exit 1
fi

need_cmd "$QEMU_IMG_BIN"
need_file "$ISO_PATH"
need_file "$UTILS_IMAGE_PATH"
mkdir -p "$OUTPUT_DIR"
rm -f "$APP_IMAGE" "$DATA_IMAGE" "$START_SCRIPT"
TMP_DIR="$(mktemp -d)"
trap cleanup EXIT
build_wasmtime_app

create_raw_image "$APP_IMAGE" "$APP_SIZE"
create_raw_image "$DATA_IMAGE" "$DATA_SIZE"
format_data_image

case "$(uname -s)" in
  Darwin)
    need_cmd hdiutil
    need_cmd newfs_msdos
    populate_app_macos
    ;;
  Linux)
    populate_app_linux
    ;;
  *)
    printf 'unsupported host OS: %s\n' "$(uname -s)" >&2
    exit 1
    ;;
esac

write_start_script

printf 'created:\n'
printf '  %s\n' "$APP_IMAGE"
printf '  %s\n' "$DATA_IMAGE"
printf '  %s\n' "$START_SCRIPT"
