# Path D: FSx for Lustre DRA + GDS

**Scaffold: not yet run.** Nothing in this directory has touched AWS. Every item marked UNVERIFIED
below must be checked against the AWS and NVIDIA docs (or a cheap probe) before the first create.
Sizing and cost are discussed in #38.

Definition (project document): Persistent 2, 1000 MB/s/TiB, EFA enabled, a data repository
association (DRA) to the bucket, lazy load, read via cuFile with GDS; the file system sized to the
working set; the `--optimized-for-gds` client setup; cold = a fresh DRA, warm = after hydration;
metadata import time recorded separately.

## Files

| File | Role |
|---|---|
| `run.sh` | the runner: operator phases (create and delete billable resources) and client phases (on the GPU box) |
| `gdsprobe.py` | preflight: KvikIO compat mode, cuFile GDS availability, a CuFile handle on the mount, as JSON |
| `annotate.py` | stamps each row `gpuload.py` appends with the FSx config, the nvidia-fs GDS byte check and the EFA byte check |

Reads go through `bench/paths/lib/gpuload.py --mode cufile --compat off` like every other path: the
same window, counters, GPU SHA-256 oracle and row code.

## Procedure

Operator (laptop, `AWS_PROFILE=aws`, region `us-east-1`); client (GPU box, repository root). The
client box is launched through spawn as usual, in the same subnet and the same self-referencing
all-traffic security group. EFA needs that group, and FSx EFA needs it too.

```
# operator
MANIFEST=m.jsonl bash bench/paths/D/run.sh plan R1                         # size + cost, no AWS writes
bash bench/paths/D/run.sh sizing R1                                        # FS size and cost per target Gb/s, no AWS calls
CONFIRM=1 MANIFEST=m.jsonl SUBNET_ID=subnet-… SG_ID=sg-… bash bench/paths/D/run.sh create R1
CONFIRM=1 MANIFEST=m.jsonl bash bench/paths/D/run.sh dra R1                # times the metadata import
#   copy bench/runs/D-R1.fsx.env to the client's bench/runs/
# client
bash bench/paths/D/run.sh setup R1          # Lustre client, EFA/GDS client config, nvidia-fs counters
bash bench/paths/D/run.sh mount R1          # mount, record LNet NIDs (efa or tcp-only)
bash bench/paths/D/run.sh gdscheck R1       # gdscheck -p, nvidia_fs, KvikIO state -> bench/runs/D-R1-gds.txt
MANIFEST=m.jsonl bash bench/paths/D/run.sh read R1   # pass 1 hydrates (a legitimate cold row)
MANIFEST=m.jsonl bash bench/paths/D/run.sh tune R1   # law 3: warm sweep of threads x task size x concurrency
# operator
CONFIRM=1 MANIFEST=m.jsonl bash bench/paths/D/run.sh redra R1              # fresh DRA = a new cold, new import time
# client
MANIFEST=m.jsonl KVIKIO_THREADS=… TASK_MIB=… CONCURRENCY=… bash bench/paths/D/run.sh read R1
bash bench/paths/D/run.sh umount R1
# operator, inside the window
CONFIRM=1 bash bench/paths/D/run.sh delete R1
bash bench/paths/D/run.sh status R1         # must list no live adit:fleet FS
```

`read` runs one cold pass and then `RUNS` warm passes. Before the cold pass it checks with
`lfs hsm_state` that every manifest file is still released (unhydrated). If they are not, it skips
the cold pass and writes a comment saying so. Before the warm passes it checks that they are all
hydrated. That is the law 7 check that the cold probe can tell cold from warm. Every pass drops the
client page cache and the Lustre client locks (`ldlm…lru_size=clear`). The FSx servers are never
touched, because the difference between cold and warm is supposed to be server-side hydration.
`COLD_RESET=hsm_release` releases every file with `lfs hsm_release` instead of using a fresh DRA.
That deviates from the design, so it is recorded in `config` as `cold_reset=hsm_release`.

## Why not spawn

The project requires AWS resources to go through spawn where it can. `spawn launch --fsx-create`
(spawn `pkg/aws/fsx.go`, `cmd/launch_single.go`) cannot create this file system:

- `buildFSxCreateInput` sets no `EfaEnabled` or `MetadataConfiguration`, and it hard-codes LZ4
  compression;
- it adds only `spawn:*` tags, so it cannot add `adit:fleet`;
- the DRA (`associateFSxS3`) is fixed at `FileSystemPath=/` with auto import and auto export of
  NEW/CHANGED/DELETED. That is wrong for a read-only benchmark, and the import is not timed;
- the mount (`pkg/agent/sys_linux.go`) is `mount -t lustre -o noatime,flock …@tcp:/…` with no EFA
  client configuration;
- the file system is tied to an instance launch and reclaimed by spawn's reaper on its own schedule,
  not inside our timed window.

So `create`, `dra`, `redra` and `delete` use raw `aws fsx`, each guarded by `CONFIRM=1`. The
instances still go through spawn. Making spawn do this would take an EFA flag, a metadata mode, extra
tags, a configurable DRA and an EFA mount. Whether path D uses raw `aws fsx` or waits for spawn
support is Scott's decision.

## Cost model

| Item | Rate | Note |
|---|---|---|
| FSx storage | `FS_GIB × $0.600 / GB-month / 730 h` | PERSISTENT_2 SSD at 1000 MB/s/TiB, us-east-1. Throughput is priced into the storage rate |
| minimum FS | 4800 GiB → **$3.945/hr** | the EFA/GDS minimum (4.8 TiB) |
| default window | 120 min → **$7.89** | `WINDOW_MIN`; create (5–25 min) + DRA + runs + delete |
| hydration | S3 GET requests + any cross-AZ data | lazy load issues GETs against the bucket. Reconcile against CloudTrail `GetObject` counts |
| client box | spawn Price List rate × wall | as for every path |

`plan` prints the estimate, and `create` prints it again before it creates anything. **spawn's
`--cost-limit` does not cover FSx.** Only `delete`, or the watchdog, stops the bill:

- `create` tags the file system `adit:fleet=<FLEET>`, `adit:role=path-d` and `adit:deadline=<UTC>`.
- `create` starts a background watchdog (`nohup run.sh watchdog`). At the deadline it deletes the
  file system if it still exists.
- `delete` waits until the file system is gone, prints FS-hours × $/hr, warns if this happened after
  the deadline, and lists every remaining `adit:fleet` file system.
- `aditctl teardown` checks instances only, so run `run.sh status` after every session as well.

The `usd` column stays empty in path D rows, because the file system bills by the hour and not by
the run. Per-run cost = FS $/hr × the run's share of the window, plus the client box. The gate report
computes it from the header comments.

Discrepancy: spawn's rate table (`cmd/fsx_cost.go`) lists 1000 MB/s/TiB at **$1.160**/GiB-month, a
linear doubling of the 125 tier. The Price List API gives $0.600 in us-east-1
(`USE1-Storage.SSD.1000`, #38), which is the `USD_GB_MONTH` default.

## Throughput ceiling (law 5 mechanism, before any run)

A PERSISTENT_2 file system delivers `capacity TiB × 1000 MB/s`. At the 4.8 TiB minimum that is about
4.69 GB/s, or **~37.5 Gb/s aggregate**. That is below the client's EFA line rate (175–400 Gb/s
across g7/g7e/p5). "Sized to the working set" therefore caps path D at the FS baseline whenever the
working set is small. Any cell where D is behind on a small working set is an FS-throughput tie
caused by sizing. Law 3 (best known configuration) may require a larger file system than the working
set needs. If so, record `fs_gib` in `config` and cost it. Whether to size D by the working set (the
definition), by throughput (fairness), or both is discussed in #38; `run.sh sizing` prints the size
and cost per target rate.

## GDS verification (never a silent fallback)

`gdscheck`, which `read` and `tune` run first, records each of the following in
`bench/runs/D-<workload>-gds.txt`:

- `gdscheck -p` must show Lustre as `Supported`;
- the `nvidia_fs` module must be loaded;
- KvikIO compat mode must resolve to `OFF`;
- KvikIO / cuFile must report GDS available.

Any failed condition sets `gds=INACTIVE` with the reasons. With `REQUIRE_GDS=1` (the default) the
runner refuses to measure. With `REQUIRE_GDS=0` it measures anyway: the OUT header carries
`# GDS NOT ACTIVE: these rows are NOT path D (GDS) numbers`, and every row's `config` and `notes`
say `gds=INACTIVE`.

Two fallbacks are guarded, at different layers:

- KvikIO compat OFF makes KvikIO raise rather than fall back to POSIX.
- libcufile has its own `allow_compat_mode`. The runner writes `bench/runs/D-cufile.json` from the
  system `cufile.json` with `allow_compat_mode=false`, `logging.level=INFO` into
  `bench/runs/D-cufile-log/` and `fs.lustre.posix_gds_min_kb=0`. It exports `CUFILE_ENV_PATH_JSON`.

There are also two checks on every pass, done by `annotate.py`:

- the nvidia-fs `readMiB` delta must be at least 99% of the bytes read. If it is short, the row says
  `GDS NOT USED for X% of bytes`;
- `efa_rx_bytes` must be at least 99% of the bytes read. If it is short, the row says
  `Lustre traffic not (all) on EFA`.

## Caveats

- The lazy load: a cold pass measures S3 → FSx hydration plus FSx → GPU, concurrently. The project
  document wants per-lever attribution (law 6). The warm pass isolates FSx → GPU, and the metadata
  import is reported apart from `wall_s`. Hydration alone is cold minus warm, which is an inference
  and not a counter.
- One cold sample per DRA. More cold samples cost a `redra` each: a DRA delete with its data, a
  recreate and a fresh metadata import, all on the FS-hour clock. Size `WINDOW_MIN` for it.
- `CHUNK_MIB` (DRA `ImportedFileChunkSize`) sets how imported files are striped across OSTs, which
  bounds single-file parallelism. It is a law 3 knob, recorded in `config`. It can only change at
  DRA creation.
- The DRA maps `s3://BUCKET/DRA_PREFIX/` to `/DRA_PREFIX`, so `MNT/<key>` is the object. The prefix
  is the manifest keys' common directory. A DRA on the bucket root would import the metadata of
  every object in the bench bucket.
- `hack/drop-caches.sh` runs between passes, not only before the first (law 7). It clears the client
  only.
- The client box needs a Lustre client for its exact kernel. The DLAMI used in G0 runs kernel
  `7.0.0-1014-aws`, so check that the FSx Ubuntu repository has `lustre-client-modules-$(uname -r)`
  before booking time on the box.
- The g7e.12xlarge has one EFA device, shared by the Lustre LNet efa network and anything else that
  uses EFA. Path D runs alone on the box.

## Verified against the AWS and NVIDIA docs (2026-12-16)

1. **`create-file-system` shape: correct.**
   - EFA requires PERSISTENT_2 with a metadata configuration. Version 2.15 is the default with one; 2.12 is not allowed.
   - `DataCompressionType=NONE` is valid.
2. **Capacity:** EFA-enabled PERSISTENT_2 comes in increments of 4.8, 9.6, 19.2 and 38.4 TiB at 1000, 500, 250 and 125 MB/s/TiB. `FS_GIB` rounds up to that increment.
3. **Price:** \$0.600/GB-month (`USE1-Storage.SSD.1000`).
   - EFA and GDS add no charge, and AUTOMATIC metadata IOPS are included.
   - Billing is prorated by the second.
   - 4800 GiB is about \$3.95/hr.
4. **GDS clients:** P5, P5e, P5en, P6-B200 and P6-B300 only, with nvidia-fs ≥ 2.24.2.
   - **g7e: EFA only, no GDS.** Path D cannot run there, and `cl_setup` refuses it.
   - Per client: 700 Gb/s over EFA, 1200 Gb/s with GDS.
   - The security group needs self-referencing all-traffic rules inbound and outbound.
5. **EFA client archive:** the URL is confirmed, the entry point is `configure-efa-fsx-lustre-client/setup.sh`, and the flag is `--optimized-for-gds`. sha256 `864df001…3716` is pinned.
   - Run it with `--configure-once`: by default it installs a systemd service and does nothing if one is already enabled.
   - It refuses when `libcfs` is loaded.
6. **Mount:** stays `<dns>@tcp:/<mountname>`. With EFA, `lnetctl net show --net efa` lists `@efa` NIDs and `lnetctl peer show` has `@efa` peers; `cl_mount` checks both.
7. **Lustre client repository, keyring and package names: confirmed.** The client matrix covers Ubuntu 24 kernels 7.0.0-1012 onward (2.15.6-1fsx36).
8. **Metadata import:** a DRA's `AVAILABLE` does not mean its metadata is imported.
   - The batch import is an `IMPORT_METADATA_FROM_REPOSITORY` task, and `op_dra` waits for it to succeed. `META_IMPORT_S` is that task's EndTime − StartTime.
   - A file system with a PENDING or EXECUTING task cannot be deleted, so `delete` and the watchdog cancel such tasks first.
9. **Nested `FileSystemPath`** (`/adit/r1/`): allowed, with a leading slash.
10. **nvidia-fs:** required for Lustre GDS, built with 128 peer devices.
    - Kernel 7.0 support arrived in v2.29.4 (GDS 1.18), after CUDA 13.2's GDS 1.17. `cl_setup` builds it from the staged source (`hack/stage-wheels.sh`, `tools/gds-nvidia-fs.tar.gz`) unless a new-enough module is loaded.
    - The stats line is `Reads : n= ok= err= readMiB=`, with `rw_stats_enabled=1`.
11. **`gdscheck -p`:** prints `FSx Lustre : Supported`.
12. **KvikIO 26.10:** the calls are `kvikio.defaults.get("compat_mode")`, `kvikio.cufile_driver.get("is_gds_available")` and `kvikio.defaults.is_compat_mode_preferred()`. `gdsprobe.py` uses them; the old `compat_mode()` call made the preflight always fail.
13. **`cufile.json` keys: confirmed.** Logging is ERROR for measured passes (INFO costs performance), and `CUFILE_LOG_LEVEL=INFO` is for the preflight only.
14. **A GDS read of a released (unhydrated) file is not documented.** The per-pass nvidia-fs and EFA deltas flag a fallback. Run a one-file cold probe before G3.
15. **`lfs hsm_state` needs root.** "Released" is bit `0x4` of the flags word; a name grep gives false positives.
    - `lfs hsm_release` is no longer documented. The documented way is a `RELEASE_DATA_FROM_FILESYSTEM` data repository task.

**Validation box:** path D needs a P5-class client, so it is validated in the block's first hour, or in a short p5 session. It cannot be validated on the g7e validation fleet.
