# QEMU Wasm Disk Runtime Demo

This project boots an immutable Alpine `virt` ISO, provisions the live VM over
serial, mounts a small set of disk images, and runs a Rust WebAssembly app with
Wasmtime.

There is no installed base OS disk. The ISO is never modified.

## Runtime Layout

The VM uses four inputs:

- `qemu-lab/iso/alpine-virt-3.23.4-x86_64.iso`
- `qemu-lab/utils.img`
- `example/app.img`
- `example/data.img`

Inside the guest:

- `/srv/utils` is mounted read-only from `utils.img`
- `/srv/app` is mounted read-only from `app.img`
- `/srv/state` is mounted read-write from `data.img`
- `/srv/app/init` runs as the unprivileged `app` user

The generated QEMU drive order is:

- `/dev/vda` -> `data.img`
- `/dev/vdb` -> `app.img`
- `/dev/vdc` -> `utils.img`

## What Each Image Contains

`utils.img`

- FAT32 image stored at `qemu-lab/utils.img`
- contains `/bin/wasmtime`
- shared read-only across examples and VMs

`app.img`

- FAT32 image stored in the target folder
- contains `/init`
- contains `/app.wasm`
- read-only at runtime

`data.img`

- blank raw disk image stored in the target folder
- formatted as ext4 by the guest on first boot
- stores `/srv/state/requests.db`
- stores `/srv/state/logs/wasmtime.log`

## App Behavior

The Rust app source lives at:

```text
apps/wasmtime-sqlite-demo
```

The build compiles it to:

```text
apps/wasmtime-sqlite-demo/target/wasm32-wasip1/release/wasmtime_sqlite_demo.wasm
```

At runtime, `/srv/app/init` starts a small TCP listener with `socat`. Requests
are handled one at a time so a browser cannot trigger several concurrent
Wasmtime compiles under QEMU TCG. Each HTTP connection invokes:

```sh
wasmtime run --dir /srv/state /srv/app/app.wasm
```

Before opening port `3000`, the init script runs the same Wasmtime command once
and discards the response. This warms the Wasmtime module cache during boot so
the browser's first visible request is not the cold compile path. The warmup run
uses a temporary marker file so it does not insert a timestamp row.

The WASI module writes a timestamp row to:

```text
/srv/state/requests.db
```

and returns an HTML page listing all rows in that SQLite database.

This is intentionally not `wasmtime serve`: the standard WASI HTTP proxy world
does not expose filesystem access, while this demo needs SQLite on `data.img`.

## Build

Run:

```bash
./build.sh
```

Optional custom target folder:

```bash
./build.sh ./custom-output
```

The build:

1. downloads the Alpine ISO if missing
2. builds `qemu-lab/utils.img` with Wasmtime `v45.0.0`
3. downloads WASI SDK `26.0` if needed for compiling SQLite
4. compiles the Rust WASI app
5. creates `app.img`, `data.img`, and `start.sh`

The target folder contains only:

```text
app.img
data.img
start.sh
```

The ISO and `utils.img` remain in `qemu-lab` and are referenced by absolute path
from the generated `start.sh`.

## Run

From the target folder:

```bash
./start.sh
```

The VM runs in the foreground with serial boot output visible in the terminal.
Host port `3000` is forwarded to guest port `3000`.

Test from the host:

```bash
curl http://127.0.0.1:3000/
```

Expected result:

- the response is HTML
- the page title is `Wasmtime SQLite Demo`
- each request appends a row to `/srv/state/requests.db`
- refreshing the page shows the accumulated timestamp rows

Startup can be slow on Apple Silicon because the x86_64 VM is using TCG
emulation and the init script performs the Wasmtime warmup before opening the
port. The generated `start.sh` waits for guest port `3000` before printing
`READY`, so once `READY` is printed, browser requests should be on the warm path.

## Host Requirements

The scripts assume these are already installed on the host:

- QEMU, including `qemu-system-x86_64` and `qemu-img`
- Rust/Cargo
- Rust target `wasm32-wasip1`
- `curl` or `wget`

On macOS, image creation uses `hdiutil` and `newfs_msdos`.

On Linux, image creation uses `mkfs.vfat`, `mcopy`, and `mmd`.

On Windows, ha ha Windows?
