# container.sh

A from-scratch Linux container runtime built on kernel primitives — no Docker, no containerd. Implements namespaces, cgroups, overlayfs, veth networking, and the OCI Distribution Spec push protocol in a single bash script.

Part of the [Deep Dive Docker](https://medium.com/@aravindhan24) series.

---

## How it works

```
ubuntu-fs/          ← base rootfs (read-only lower layer)
overlay/
├── lower/          ← bind mount of ubuntu-fs (read-only)
├── upper/          ← container writes land here
├── work/           ← overlayfs internal scratch
└── merged/         ← the unified view the container sees
oci-layout/         ← OCI image layout produced by `save`
└── blobs/sha256/   ← content-addressed blobs (layers, config, manifest)
state.json          ← pid and status of the running container
```

The container runs inside its own PID, UTS, and mount namespaces, isolated in a dedicated network namespace with a veth pair bridged to the host. A cgroup limits pids, memory, and CPU. The overlay filesystem lets the base rootfs stay untouched — all writes go to `upper/`, which becomes the second layer when you save.

---

## Prerequisites

### System packages

```bash
sudo apt install jq curl iproute2 iptables util-linux
```

### Base rootfs

The script expects a Ubuntu 24.04 root filesystem at `./ubuntu-fs` next to the script. Set it up once before doing anything else:

```bash
mkdir ubuntu-fs
wget https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/ubuntu-base-24.04.4-base-amd64.tar.gz
tar -xzf ubuntu-base-24.04.4-base-amd64.tar.gz -C ubuntu-fs
```

### Local registry (for `push`)

```bash
docker run -dp 5000:5000 --restart=always registry:2
```

Verify it is ready:

```bash
curl -s http://localhost:5000/v2/
# {"errors":[]} or {} — both mean it is up
```

---

## Usage

All commands require root:

```bash
sudo ./container.sh <command>
```

### `start`

Sets up networking, overlayfs, cgroups, and launches the container anchor process.

```bash
sudo ./container.sh start
# started — pid 12345
```

What it does:
- Creates bridge `cbr0` at `10.0.0.1/24`
- Adds NAT via iptables so the container can reach the internet
- Creates a network namespace `my-container-net` with a veth pair
- Mounts overlayfs over `ubuntu-fs`
- Binds `/proc`, `/sys`, `/dev`, `/tmp` into the merged view
- Writes `state.json` with the anchor pid

### `exec`

Attaches a bash shell to the running container.

```bash
sudo ./container.sh exec
root@hostname:/#
```

Uses `nsenter` to join the anchor process's namespaces, then `chroot` into the overlay merged directory. You can run this multiple times to open multiple shells into the same container.

### `stop`

Kills the container, unmounts everything, and tears down networking.

```bash
sudo ./container.sh stop
# stopped
```

Run this before `save`. The upper layer (your writes) stays on disk in `overlay/upper/` after stop.

### `save -o <file.tar.gz>`

Packs the container into an OCI image layout and tars it up.

```bash
sudo ./container.sh save -o image.tar.gz
# saved -> image.tar.gz
```

Produces two layers:
- **lower** — the base ubuntu rootfs from `ubuntu-fs/`
- **upper** — everything written inside the container during its lifetime

Generates a valid OCI `index.json`, `manifest.json`, and `config.json`, all stored as content-addressed blobs under `oci-layout/blobs/sha256/`.

> Must be run after `stop`. The container cannot be running when you save.

### `push <registry> <image-name> [<tag>]`

Pushes the OCI layout to a registry using the OCI Distribution Spec.

```bash
sudo ./container.sh push localhost:5000 my-app latest
```

```
→ checking registry at http://localhost:5000/v2/
→ pushing blobs to localhost:5000/my-app
[1/3] blob sha256:c6f8ef330d86...
  HEAD (be946a931853…)
  not found (404) — uploading
  POST /v2/my-app/blobs/uploads/ (attempt 1)
  PATCH (stream 31457280 bytes)
  PUT (finalize)
  HEAD (verify)
  ✓ blob uploaded
[2/3] blob sha256:dda920266404...
  ✓ already exists — skipping
[3/3] blob sha256:ca80ad6fba53...
  ...
→ pushing manifest as my-app:latest
  tag 'latest' not found — creating
  ✓ pushed successfully → localhost:5000/my-app:latest
```

The push flow per blob:
1. `HEAD` — skip if already in the registry
2. `POST` — open an upload session, get a UUID URL
3. `PATCH` — stream the blob; capture the new `Location` from the response
4. `PUT` — finalize with the digest so the registry can verify integrity
5. `HEAD` — confirm the blob is committed; retry up to 3 times on failure

Manifest is pushed last, after all blobs are confirmed present.

> Run `save` first. Push reads from `oci-layout/` on disk.

---

## Full workflow

```bash
# 1. one-time setup
mkdir ubuntu-fs
wget https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/ubuntu-base-24.04.4-base-amd64.tar.gz
tar -xzf ubuntu-base-24.04.4-base-amd64.tar.gz -C ubuntu-fs

# 2. start the container
sudo ./container.sh start

# 3. get a shell and do your thing
sudo ./container.sh exec
# root@hostname:/# apt update && apt install -y curl
# root@hostname:/# exit

# 4. stop cleanly
sudo ./container.sh stop

# 5. pack to OCI layout
sudo ./container.sh save -o image.tar.gz

# 6. push to local registry
docker run -dp 5000:5000 --restart=always registry:2
sudo ./container.sh push localhost:5000 my-app latest

# 7. pull and run with Docker
docker pull localhost:5000/my-app:latest
docker run -it --rm localhost:5000/my-app:latest bash
```

---

## Configuration

Defaults are set at the top of the script. Edit them before running:

| Variable | Default | Description |
|---|---|---|
| `ROOTFS` | `./ubuntu-fs` | Base rootfs directory |
| `BRIDGE` | `cbr0` | Host bridge interface name |
| `BRIDGE_IP` | `10.0.0.1/24` | Bridge IP (host side) |
| `CONT_IP` | `10.0.0.5/24` | Container IP |
| `GATEWAY` | `10.0.0.1` | Container default route |
| `PIDS_MAX` | `200` | Max PIDs in container cgroup |
| `MEMORY_MAX` | `512M` | Memory hard limit |
| `CPU_MAX` | `50000 100000` | CPU quota (50% of one core) |

---

## Cgroup limits

The container runs under `/sys/fs/cgroup/my-container` with:

```
pids.max          = 200
memory.max        = 512M
memory.swap.max   = 0        ← swap disabled
cpu.max           = 50000 100000  ← 50ms per 100ms window
```

Requires cgroup v2 (`/sys/fs/cgroup/cgroup.controllers` must exist). Ubuntu 22.04+ uses cgroup v2 by default.

---

## Networking

```
host                          container (netns: my-container-net)
────────────────────────────────────────────────────────────
cbr0 (10.0.0.1)               veth-cont (10.0.0.5)
    │                               │
veth-host ──────────────────────────
```

NAT is configured via iptables MASQUERADE on the host's default uplink so the container can reach external addresses. DNS is copied from the host's resolved config or falls back to `1.1.1.1` and `8.8.8.8`.

---

## Troubleshooting

**`container failed to start`**
The anchor process exited immediately. Check that `ubuntu-fs/` exists and contains a valid rootfs (`ls ubuntu-fs/bin`).

**`no oci-layout found`**
Run `save` before `push`. The `oci-layout/` directory must exist next to the script.

**`registry not reachable`**
Confirm the registry container is running: `docker ps | grep registry`. If it just started, give it a second and retry.

**`✗ failed to upload blob after 3 attempts`**
Run the HEAD check manually to see what the registry says:
```bash
curl -v http://localhost:5000/v2/image/blobs/sha256:<digest>
```

**Leftover mounts after a crash**
If the script exits uncleanly, unmount manually before restarting:
```bash
sudo umount -R overlay/merged
sudo umount overlay/lower
```

**IPv6 connection errors in curl**
The push command forces IPv4 with `-4` internally. If you see IPv6 errors outside the script, your system may not have IPv6 routing configured — this does not affect the script.