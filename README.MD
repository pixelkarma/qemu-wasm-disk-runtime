# QEMU Wasm Disk Runtime Demo

This project boots an immutable Alpine `virt` ISO, provisions the live VM over
serial, mounts a small set of disk images, and runs a Rust WebAssembly app with
Wasmtime. There is no installed base OS disk. The ISO is never modified.

## Durability Note

This demo uses a writable `data.img` for persisted app state. If the VM is
stopped uncleanly, such as by killing QEMU or otherwise forcing power loss, the
guest filesystem may not flush its most recent writes durably into the image,
and data visible in the running VM can be lost after restart. To avoid that,
shut the guest down cleanly with `./start.sh shutdown`. Solving
general crash-durability and forced-power-loss semantics is outside the scope of
this project, which is focused on booting a VM and running an app, but this
limitation should be noted when using the generated environment.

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
- formatted as ext4 during the build
- stores `/srv/state/requests.csv`
- stores `/srv/state/logs/wasmtime.log`

## App Behavior

The Rust app source lives at:

```text
apps/wasmtime-csv-demo
```

The build compiles it to:

```text
apps/wasmtime-csv-demo/target/wasm32-wasip1/release/wasmtime_csv_demo.wasm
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
uses a temporary marker file so it does not append a timestamp row.

The WASI module appends a timestamp row to:

```text
/srv/state/requests.csv
```

and returns an HTML page listing all rows in that CSV file.

This is intentionally not `wasmtime serve`: the standard WASI HTTP proxy world
does not expose filesystem access, while this demo needs direct file access on
`data.img`.

## Build

Run:

```bash
./build.sh
```

The build:

1. downloads the Alpine ISO if missing
2. builds `qemu-lab/utils.img` with Wasmtime `v45.0.0`
3. downloads WASI SDK `26.0` if needed for compiling the WASI app
4. compiles the Rust WASI app
5. creates `app.img`
6. creates and formats `data.img` as ext4 on the host
7. creates `start.sh`

The target folder contains only:

```text
app.img
data.img
start.sh
```

## Run

From the target folder:

```bash
./start.sh
```

To request a clean guest shutdown from another host shell while the VM is
running:

```bash
./start.sh shutdown
```

The VM runs in the foreground with serial boot output visible in the terminal.
Host port `3000` is forwarded to guest port `3000`.

Test from the host:

```bash
curl http://127.0.0.1:3000/
```

Expected result:

- the response is HTML
- the page title is `Wasmtime CSV Demo`
- each request appends a row to `/srv/state/requests.csv`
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
macOS also requires Homebrew `e2fsprogs` so the build can run `mkfs.ext4` on
`data.img`:

```bash
brew install e2fsprogs
```

On Linux, image creation uses `mkfs.vfat`, `mcopy`, `mmd`, and `mkfs.ext4`.

On Windows, ha ha Windows?
