# NAS cold tier: design and operations

This document describes the optional NAS cold tier in full: why it exists, how
it is built, every file it touches, how to set it up from nothing, how to check
it, what was tested, and how to undo it. For the short operator version see
[Older logs on a NAS](retention-and-storage.md#older-logs-on-a-nas-cold-tier).

- [The problem](#the-problem)
- [The design in one picture](#the-design-in-one-picture)
- [Terms](#terms)
- [What changed in the repository](#what-changed-in-the-repository)
- [Settings](#settings)
- [Set-up, step by step](#set-up-step-by-step)
- [What happens to one index](#what-happens-to-one-index)
- [Verify](#verify)
- [Sizing](#sizing)
- [Day-to-day operations](#day-to-day-operations)
- [Failure behaviour](#failure-behaviour)
- [What was tested](#what-was-tested)
- [Known limits](#known-limits)
- [Turning it off](#turning-it-off)

## The problem

CERT-In requires 180 days of logs. At 80–100 GB of logs per day that is
roughly 15–18 TB, far more than a SIEM server usually has on fast local disk.
Most investigations only touch the last few days, so fast disk is wasted on
data that is rarely read, while a NAS has plenty of slower, cheaper space.

The stack was a single Elasticsearch node with one data folder, so it had no
way to put some indices in one place and others somewhere else.

## The design in one picture

```
                      SIEM server (one VM)
 ┌────────────────────────────────────────────────────────────────┐
 │  Logstash ──► elasticsearch            elasticsearch-cold      │
 │  Kibana  ──►  (master + hot)   ◄─TLS─►  (cold, data only)      │
 │                    │                         │                 │
 │              Docker volume            bind mount               │
 │              "esdata"                 $COLD_DATA_DIR/tlsoc-cold│
 └────────────────────┼─────────────────────────┼─────────────────┘
                 local SSD/NVMe            NAS (iSCSI or NFS)
              indices 0 .. N days       indices N .. retention days
```

- A second Elasticsearch container, `elasticsearch-cold`, joins the existing
  node to form a two-node cluster.
- The lifecycle policy moves each daily index to the cold node when it is
  `COLD_AFTER_DAYS` old.
- Logstash and Kibana still talk only to `elasticsearch`. A search over
  `fosstlsoc-logs-*` is answered by both nodes; the user sees one result.
- The feature is **off by default**. With `COLD_DATA_DIR` empty the stack is
  the same single node as before and none of the new files are used.

## Terms

| Term | Meaning here |
|---|---|
| NAS | Network-attached storage: disks in another machine, reached over the network |
| iSCSI LUN | A NAS volume presented as a raw disk (`/dev/sdX`). You format and mount it like a local disk |
| NFS export | A NAS folder shared over the network and mounted into a local directory |
| Mount point | The local directory where the NAS volume appears, for example `/mnt/tlsoc-nas` |
| Node | One running Elasticsearch process. Here: one container |
| Data tier | A label on a node (`data_hot`, `data_cold`) that says which age of data it holds |
| ILM | Index lifecycle management: Elasticsearch's scheduler that ages indices through phases |
| Shard | The unit Elasticsearch stores and moves. Each daily index is `INDEX_SHARDS` shards (default 1) |

## What changed in the repository

| File | Change |
|---|---|
| `docker-compose.cold.yml` (new) | Compose override. Adds the `elasticsearch-cold` service and switches the existing node from single-node mode to a named master + hot node with transport TLS and memory-lock limits |
| `certs/generate-transport-cert.sh` (new) | Creates `certs/es-transport/`: one certificate, signed by the existing TLSOC CA, used by both nodes for node-to-node traffic |
| `install.sh` | New block, active only when `COLD_DATA_DIR` is set: checks the mount, the kernel setting and write access, creates the data folder, generates the certificate, and adds the override to `COMPOSE_FILE` in `.env` |
| `elasticsearch/setup_storage.py` | Reads `COLD_DATA_DIR` / `COLD_AFTER_DAYS`; adds a `cold` phase to the `tlsoc-logs` and `tlsoc-logs-highvolume` policies; warns when the projected shard count nears the cluster limit |
| `elasticsearch/retention_report.py` | With a cold node present, checks the local disk and the NAS separately instead of one disk |
| `monitoring/tlsoc_health_collector.py` | `disk_used_percent` is now the fullest disk across all nodes (it used to be whichever node was read last) |
| `.env.example` | New settings, documented |
| `.gitignore` | Lets the new certificate script be tracked (everything else under `certs/` stays ignored) |
| `docs/` | This document and a section in `retention-and-storage.md` |

### Why each technical choice was made

- **A second node, not a second data path.** Elasticsearch cannot be told
  "put index X on path A and index Y on path B" within one node. Placement by
  age is done between nodes, using data tiers.
- **Role `data_cold`, not `data_warm`.** The existing policy already has a warm
  phase that compacts the index (force-merge to one segment, best
  compression). ILM runs phases in order and finishes one before the next, so
  keeping compaction in `warm` and the move in `cold` means the heavy rewrite
  happens on the fast local disk and the NAS only receives one finished,
  compact copy. With a `data_warm` NAS node, ILM would move first and compact
  on the NAS, which is slow on network storage.
- **`discovery.type=multi-node`.** The base compose file uses `single-node`,
  under which a node refuses to let others join. The override replaces it.
  `cluster.initial_master_nodes` is only read the first time a brand-new
  cluster starts; an existing cluster ignores it and keeps its data.
- **Transport TLS and a new certificate.** Leaving single-node mode makes
  Elasticsearch enforce its production start-up checks, one of which requires
  TLS between nodes when security is on. The existing service certificates
  allow server authentication only; node-to-node TLS needs client and server
  authentication, so a separate certificate is generated.
- **`memlock` and `nofile` limits.** The base file sets
  `bootstrap.memory_lock=true`; in multi-node mode a failed memory lock stops
  the node from starting, so the override grants the limit.
- **Bind mount with `create_host_path: false`, into a sub-folder.** The data
  path is `$COLD_DATA_DIR/tlsoc-cold`, a folder that exists only on the NAS. If
  the NAS is not mounted the folder is absent, Docker refuses to start the
  container, and old logs cannot silently fill the local disk.
- **`COMPOSE_FILE` in `.env`.** Docker Compose reads it automatically, so every
  existing `docker compose ...` command in the scripts and docs includes the
  cold node without being edited.

## Settings

All in `.env`:

| Variable | Default | Meaning |
|---|---|---|
| `COLD_DATA_DIR` | empty | NAS mount point. Empty = feature off |
| `COLD_AFTER_DAYS` | `7` | Age at which an index moves to the NAS |
| `ELASTIC_COLD_HEAP` | `4g` | Java heap of the cold node |
| `COLD_ALLOW_UNMOUNTED` | unset | `yes` skips the "is it a mount?" check. Lab testing only |
| `COMPOSE_FILE` | unset | Written by `install.sh`; do not edit by hand |

Related existing settings: `WARM_AFTER_DAYS` (compaction age; if it is larger
than `COLD_AFTER_DAYS` the compaction is brought forward so it still happens
before the move), `LOG_RETENTION_DAYS`, `HIGH_VOLUME_SOURCES`, `ELASTIC_HEAP`.

## Set-up, step by step

### 1. Get the volume from the storage team

Ask for either an **iSCSI LUN** (preferred) or an **NFS v4.1+ export**, sized
as in [Sizing](#sizing). An SMB/CIFS share is not usable. For NFS, ask that
uid 1000 can write and that `all_squash` is off.

### 2. Mount it

iSCSI (the LUN appears as a new disk; the device name below is an example):

```bash
sudo apt install open-iscsi
sudo iscsiadm -m discovery -t sendtargets -p <nas-ip>
sudo iscsiadm -m node --login
lsblk                                   # find the new disk, e.g. /dev/sdb
sudo mkfs.xfs /dev/sdb                  # ONCE, on an empty LUN: this erases it
sudo mkdir -p /mnt/tlsoc-nas
sudo blkid /dev/sdb                     # copy the UUID
echo 'UUID=<uuid>  /mnt/tlsoc-nas  xfs  _netdev,nofail,noatime  0 0' | sudo tee -a /etc/fstab
sudo mount /mnt/tlsoc-nas
```

NFS:

```bash
sudo apt install nfs-common
sudo mkdir -p /mnt/tlsoc-nas
echo '<nas-host>:/export/tlsoc  /mnt/tlsoc-nas  nfs4  hard,_netdev,nofail,noatime,nconnect=4  0 0' | sudo tee -a /etc/fstab
sudo mount /mnt/tlsoc-nas
```

`hard` makes writes wait for the NAS instead of failing; `_netdev` waits for
the network at boot; `nofail` lets the server boot even if the NAS is down.

Confirm: `mountpoint /mnt/tlsoc-nas` prints "is a mountpoint" and `df -h
/mnt/tlsoc-nas` shows the NAS size.

### 3. Configure and install

Edit `.env`:

```
COLD_DATA_DIR=/mnt/tlsoc-nas
COLD_AFTER_DAYS=7
ELASTIC_COLD_HEAP=8g
ELASTIC_HEAP=31g          # the 1g default is far too small for a busy SIEM
```

Run:

```bash
sudo ./install.sh
```

What the installer does, in order:

1. Stops if `COLD_DATA_DIR` is not a mounted filesystem.
2. Raises `vm.max_map_count` to 262144 if it is lower, and persists it.
3. Creates `$COLD_DATA_DIR/tlsoc-cold`, owned by uid 1000.
4. Starts a throw-away container as uid 1000 and writes a test file there. If
   that fails it stops and tells you to fix the NAS permissions.
5. Generates `certs/es-transport/` if missing, expired, or signed by an old CA.
6. Writes `COMPOSE_FILE=docker-compose.yml:docker-compose.cold.yml` to `.env`.
7. Restarts Elasticsearch in two-node mode, applies the lifecycle policies
   (now with a cold phase), and starts the cold node with the rest of the stack.

On an existing installation Elasticsearch is down for a minute or two. Kafka
keeps receiving logs meanwhile and the engine catches up afterwards.

## What happens to one index

Example: `fosstlsoc-logs-squid-2026.12.01`, with the default settings.

| Day | Phase | Where | What happens |
|---|---|---|---|
| 0 | hot | local disk | Created by the first squid event of that day; written all day |
| 1–6 | hot | local disk | No longer written; searched often |
| 7 | warm | local disk | Merged to one segment with best compression |
| 7 | cold | → NAS | Its setting `_tier_preference` becomes `data_cold,data_warm,data_hot`; Elasticsearch copies the shard to `elasticsearch-cold`, then deletes the local copy |
| 8–179 | cold | NAS | Searchable, read-only in practice |
| 180 | delete | — | Index removed |

The lifecycle check runs every 10 minutes, so "day 7" means within about ten
minutes of the index turning 7 days old. The copy runs at up to 40 MB/s by
default (`indices.recovery.max_bytes_per_sec`), so 100 GB takes about 45
minutes.

Indices that are already older than `COLD_AFTER_DAYS` when you enable the
feature all move at the first check. Expect hours for a large backlog.

## Verify

`PASS` is `ELASTIC_PASSWORD` from `.env`.

```bash
# two nodes; roles "himrst" (first node) and "c" (cold node)
curl -sk -u elastic:$PASS "https://localhost:9200/_cat/nodes?v&h=name,node.role,master,heap.max,disk.used_percent"

# which node holds each index
curl -sk -u elastic:$PASS "https://localhost:9200/_cat/shards/fosstlsoc-logs-*?v&h=index,node,store,state&s=index"

# lifecycle phase of each index
curl -sk -u elastic:$PASS "https://localhost:9200/fosstlsoc-logs-*/_ilm/explain?filter_path=indices.*.phase,indices.*.step"

# anything being moved right now
curl -sk -u elastic:$PASS "https://localhost:9200/_cat/recovery?v&active_only=true"

# do both disks fit the configured retention?
./elasticsearch/retention_report.py
```

Healthy state: cluster green, recent indices on `elasticsearch`, older ones on
`elasticsearch-cold`, files appearing under `$COLD_DATA_DIR/tlsoc-cold/`.

## Sizing

Start from GB of **index** per day, which `retention_report.py` measures. Until
you have that, assume index size equals raw log size.

| Disk | Formula | At 100 GB/day, 7 days local, 180 days kept |
|---|---|---|
| Local | GB/day × (`COLD_AFTER_DAYS` + 1) ÷ 0.7 | about 1.2 TB |
| NAS | GB/day × (`LOG_RETENTION_DAYS` − `COLD_AFTER_DAYS`) ÷ 0.7 | about 25 TB |

The ÷ 0.7 keeps each disk under 70% full: Elasticsearch stops placing data on
a disk at 85% and blocks writes at 95%. The local disk also holds Kafka's data
and the engine's output files.

Other resources:

- **Heap:** first node up to 31g; cold node 4g, or 8g above about 1,000
  indices. Leave the remaining RAM free: the operating system uses it as file
  cache, which is what makes searches fast.
- **Shards:** sources × days kept × `INDEX_SHARDS`. The default limit is 1,000
  per data node, so 2,000 with the cold node. Fifteen sources kept 180 days is
  2,700. `setup_storage.py` prints a warning and the setting to raise
  (`cluster.max_shards_per_node`) when the projection passes 80% of the limit.
- **Network:** the daily move is one day of logs per day; 1 GbE is enough,
  10 GbE keeps searches over old data responsive.

## Day-to-day operations

| Task | How |
|---|---|
| Change the move age | Edit `COLD_AFTER_DAYS`, run `./elasticsearch/setup_storage.py`. Applies to all indices at the next lifecycle check |
| Grow the NAS volume | Grow the LUN or export, then the filesystem (`xfs_growfs`). Elasticsearch sees the new size by itself |
| Restart only the cold node | `docker compose restart elasticsearch-cold` |
| See its logs | `docker logs elasticsearch-cold` |
| Renew certificates | `./certs/generate-transport-cert.sh`, then restart both Elasticsearch containers |
| Upgrade Elastic | Change `ELASTIC_VERSION`, run `./install.sh`; both nodes use the same image |

The SOC Overview dashboard's Elasticsearch disk figure is now the fuller of
the two disks.

## Failure behaviour

| Event | Effect | Recovery |
|---|---|---|
| NAS unreachable while running | Cold node stalls or exits. Indices on it go red; searches over those days fail. New logs keep being indexed locally | Automatic once the NAS returns, if the container is still running |
| NAS not mounted at boot | `elasticsearch-cold` does not start (its data folder is missing). Nothing is written locally in its place | Mount the NAS, then `docker compose up -d` |
| NAS full (95%) | Indices on it become read-only; moves stop, so the local disk starts to fill | Grow the NAS or lower `LOG_RETENTION_DAYS` |
| Local disk full | As before this feature: writes blocked | See "When the disk fills up" in the retention guide |
| First node down | Whole cluster down (it is the only master) | Unchanged from the single-node stack |
| NAS data lost | Logs older than `COLD_AFTER_DAYS` are gone: replicas are 0 | None without a backup. Use NAS-side RAID/snapshots or Elasticsearch snapshots |

## What was tested

On a workstation, Elasticsearch 8.13.4, with a local folder standing in for
the NAS and small heaps:

| Test | Result |
|---|---|
| Existing single-node cluster with data restarted with the override | Came up as master + hot, data intact |
| Cold node joins over transport TLS; start-up checks pass | Yes; roles `himrst` and `c` |
| `setup_storage.py` with the cold settings | Policy shows "to the NAS (cold) after 7d" |
| Index dated 14 days back | Compacted, moved to the cold node, stayed searchable; files present in the data folder |
| Index dated yesterday | Stayed on the first node |
| Count across both indices | Correct total from one query |
| Cold data folder missing at start | Docker refused to start the container |
| Cold node down | Cluster red for the old index only; writes to the current index succeeded |
| Cold node back | Cluster green, data intact |
| `retention_report.py` | Printed separate local and NAS budgets |

Not tested: the new `install.sh` block end to end (syntax-checked only),
Elastic 8.19.12, a real iSCSI or NFS mount, production data volumes, and the
[Turning it off](#turning-it-off) steps.

## Known limits

- Both nodes run on one server; this adds capacity, not redundancy.
- Older logs exist in one copy, on the NAS.
- The cold node is not restarted automatically after a failed start caused by
  a missing mount.
- Searches over data on the NAS are as fast as the NAS allows.
- `tlsoc-health-*` and `tlsoc-threat-intel` stay on the local disk.
- Kafka is unchanged.

## Turning it off

Do not simply empty `COLD_DATA_DIR` and re-run the installer; it stops with an
error, because the indices on the NAS would vanish from searches. Instead:

1. Make sure the local disk has room for everything that is on the NAS.
2. Empty `COLD_DATA_DIR` in `.env` and run `./elasticsearch/setup_storage.py`
   (not `install.sh`). The policies lose the cold phase.
3. Pull the indices back:

   ```bash
   curl -sk -u elastic:$PASS -X PUT "https://localhost:9200/fosstlsoc-logs-*/_settings" \
     -H 'Content-Type: application/json' \
     -d '{"index.routing.allocation.include._tier_preference":"data_hot"}'
   ```
4. Wait until `_cat/shards` shows nothing on `elasticsearch-cold`.
5. Remove the `COMPOSE_FILE` line from `.env` and run
   `docker compose up -d --remove-orphans`.
