# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- **Path C installs lith v1.19.0 (lith#465).** v1.19.0 was released on 2026-12-20, and lith's session asked for it in the next GPU session. Its one behaviour change is that `--memory-limit auto` now sets a soft limit on every mount: about 1.25 × the memory tier (lith#447). On a p5e, according to lith's session, that is about 1.25 × a 535 GB default tier, which 64 GiB of reads does not reach (not yet measured here). Path C keeps lith's defaults, its best known configuration (law 3). `LITH_VERSION` sets the version in `bench/paths/C/run.sh` and `hack/stage-wheels.sh`.
- **Law-1 counters on hosts with no uncore PMU (#163, #31).** EC2 guests expose no memory-controller PMU, so `host_mem_*` stays unavailable. Each window now also counts, from the core PMU, the DRAM fills the CPUs cause (`cpu_dram_fill_bytes`): on AMD `ls_any_fills_from_sys.mem_io_{local,remote}` plus `l2_pf_miss_l2_l3`, on Intel `longest_lat_cache.miss`, at 64 B a line. In the perf probe these read 1.02–1.14× a 16 GiB copy. They miss DMA into host memory and writebacks, so the window also records the DMA-side evidence: the page-cache delta (`Cached` + `Buffers`), the process's `VmPin`, and its RDMA memory registrations (`rdma -j res show mr`, count and bytes).
  - **adit-get:** `--fill-events` (default `auto`, by CPU vendor; empty disables) and `--fill-null-s` (default 5). Before the runs, a null window with nothing transferring measures the fill rate, which is netted out of each run over its wall time. Each row's notes gain `cpu_dram_fill_bytes=… null_fill_bps=… cpu_dram_fill_net=… page_cache_delta=… vm_pinned_kb=… mrs=<count>/<bytes>`, with `n/a` where unmeasured. A run's fills and page-cache delta are reported only if every wave counted them.
  - **adit-py:** `Window(perf_events="", fill_events="")`, whose `stop()` dict gains `cpu_dram_fill_bytes`, `wall_s`, `page_cache_delta_bytes`, `vm_pinned_kb` and `mrs`. New functions `resolve_fill_events`, `fill_null_rate` and `law1_note` let the Python-driven paths report the same instrument.
  - **Counters:** the mem numbers are set only when a memory-controller event counted. Before, a window whose only counted events were others reported 0/0. A fill set with any event not counted reports no fills, not a partial sum.
  - The counts need `kernel.perf_event_paranoid` ≤ 0 on the box, which the client AMI does not set (it is 4). The bench and hack setup that sets it is a separate change.
- **Every path reports the law-1 instrument (#163, #31).** This is the bench and hack half of #181, which adds the instrument to the crates.
  - **gpuload (paths B, C, D and F):** `--fill-events` (default `auto`) and `--fill-null-s` (default 5). Each row's notes gain the same law-1 field as adit-get: `cpu_dram_fill_bytes`, `null_fill_bps`, `cpu_dram_fill_net`, `page_cache_delta`, `vm_pinned_kb` and `mrs`. Sums are reported only if every wave measured them. An adit-py without the instrument writes `law1: adit-py has no fill events` instead.
  - **R1 (`bench/workloads/R1/run.py`):** the same fills, null rate and page-cache delta, host-wide over load to first token (startup included). VmPin and MRs are left `n/a`: they are per process, and vLLM's workers are other processes.
  - **`lib/common.sh`:** sets `kernel.perf_event_paranoid=-1` if it is not already (the client AMI ships 4), and logs the value. While the runner lives, it snapshots the host's RDMA registrations (`rdma -j -d res show mr`) every `MR_SNAP_S` seconds (default 10) to `<OUT>.mr.jsonl`.
  - **`hack/install.sh`:** sets `perf_event_paranoid=-1`, persists it in `/etc/sysctl.d/90-adit-perf.conf`, and records it and the perf version in `/var/lib/adit/versions`.
- **mountpoint-s3-crt 0.16.2 → 0.17.0 (crt-sys 0.17.1 → 0.18.1, aws-c-s3 1.1.3 → 1.5.3), with the CRT source's body offsets fixed (#134).** aws-c-s3 now takes a `Default` meta request's body-callback origin from the response's Content-Range, so offsets come in object coordinates, as `GetObject`'s always have. `CrtSource` subtracted nothing for `Default`, so every range not starting at 0 was refused as `OutOfRange`. The proxy then answered 502, and 6 of 8 correctness tests failed on Dependabot's bump. It now subtracts the range start for both meta types. A response that ignores the Range header still lands out of range and is refused, never copied.
- **`hack/roofline.sh SPLIT=1`: one rail per initiator (#161).** Each proxy runs two initiators, each bound to one NUMA node with numactl and each writing half the bytes into its own target on the same GPU. A c8gn has one EFA per node, so NIXL's DRAM_SEG rail selection gives each initiator one local rail. Its writes then take NIXL's round-robin branch over all of the GPU's rails, instead of the striped branch, which lands a 2-rail initiator on the GPU's 2 lowest-id rails (ai-dynamo/nixl#2985). The CSV gains `initiators_per_proxy` and `proxy_rails_used` (the proxies' `rdma_write_bytes` per device).
- **Path C runs two lith arms and profiles lith (lith#465, #151).** By default lith now mounts twice: with its own defaults, then with `--inflight-bytes 5000000000` (`LITH_ARMS`). Both mounts get `--pprof`, and run 1 of the 64-thread, 64-file cell captures a 20 s CPU profile of lith (`LITH_PROFILE`, `LITH_PROFILE_S`). The profile is saved beside the CSV, and its rows say `pprof=20s`. lith's maintainers asked for both to find where lith trails Mountpoint (31.1 against 44.7 Gb/s on the block). Per-run lith metrics files gain the arm in their names.
- **The roofline's pairs write at one instant (#155).** `adit-nixl-probe-init --start-at <unix time>` holds round 1's first write until that instant, after the agent is set up and the target's metadata loaded, and its `INIT` line adds `start_wall`, `end_wall` and `late_s`. On the block, setup differed by a second or more between pairs, so the eight writes overlapped only partly and the wall-clock span mostly measured setup. `hack/roofline.sh` passes one instant to every initiator (`LEAD_S`, default 60 s after launch) and takes the span from the probes' own clocks; the CSV gains `span_source` and `max_late_s`. `START_AT=0` keeps the old behaviour for probe binaries built before the flag.
- **`adit-get` hashes partial objects too (#98).** An object whose get came back partial used to skip the GPU SHA-256, so a row could not say whether its bytes had landed and only completion accounting fell short, or whether bytes were missing. Each one is now hashed after its get returns; the buffer was zeroed before the wave. Notes gain `PARTIAL-HASH <key> match` or `mismatch parts [...]`, and `partial_hash_match=<n>/<m>`. The row's oracle stays `partial` and the exit status stays non-zero.
- **R1 rows separate the weight load from startup (#163, #137).** `run.py --manifest` records the checkpoint size, and on E the amplification. `--log` reads back vLLM's per-rank weight-load time (`weights_load_s`), `startup_s`, and the adit loader's per-rank bytes, S3 requests and load time. In the block, E's lead over B was 17 s of weight load (26.1 s against 43.3 s), not the 35.5 s wall-clock gap: startup and compile took 81–101 s on every path.
- **Paths compare at equal client, and D records its configuration and transport (#163).**
  - **All GPUs:** B, C, D and F read into every GPU by default (`DEVICES`, from `nvidia-smi`), as E does. The block's C and D rows, and its R4 B and F rows, read into GPU 0 only.
  - **D's operator state:** D refuses to measure without the operator's state file on the box, so `fs_gib`, `throughput`, `efa`, `dra` and `meta_import_s` reach every row. `ALLOW_NO_STATE=1` overrides.
  - **D's transport:** each pass records deltas of the client's EFA device counters (`rx_bytes`, `recv_bytes`, `rdma_read_bytes`, `rdma_write_recv_bytes`), the ENA interface's `rx_bytes`, and LNet's per-network receive counts. The verdict is `transport=efa`, `ena` or `unresolved`. The block's D rows read 0 on `rdma_write_recv_bytes` with `lnet=efa`, which left the EFA path unconfirmed.
- **Path B's sweep brackets every best cell so far (#54, #163).** The default grid is threads `64 256 512` × task MiB `16 32` × in flight `16 32 64`. It includes #54's 512/16/32, which the block's grid omitted. At the end, the sweep prints the best row and warns when it sits on an edge of any axis.
- **Path C runs at its best known configuration (#151, #163).**
  - **Task size:** `TASK_MIB` defaults to `whole`, the manifest's largest object, so each file is read in order by one thread. In the block, 16 MiB tasks ran at 0.33 Gb/s on Mountpoint and whole-file tasks at 44.7 Gb/s.
  - **Sweep:** threads `32 64 128` × files in flight `32 64`.
  - **Mountpoint flags:** it mounts with `--max-threads 128`. Its default is 16 concurrent file operations.
  - **lith:** v1.18.4 (the latest release; the block ran v1.18.1), with `--nic-gbps` set to the card-0 baseline when it is known. In the block, `ec2:DescribeInstanceTypes` was denied to the instance profile, so lith estimated 50 Gbps for p5e's 100 Gbps card 0, and its inflight-bytes budget bound (scttfrdmn/lith#465).
  - **NIC baseline:** when DescribeInstanceTypes fails on the box, `--maximum-throughput-gbps` comes from a table of verified card-0 baselines, and the failure is logged. On the block's p5e the call failed silently, and Mountpoint ran without the flag.
- **`hack/roofline.sh` keeps all of the client's samples (#155).** SSM RunCommand returns at most about 24,000 characters, which cut the block's sample files at 666 of about 1,525 lines, before the writes began, so `peak_gbps_0.5s` came out 0. The client now summarises its own samples, and `RAW_S3` keeps the raw file. The sampler reads each EFA counter with one `pread` instead of forking a `cat`, which holds the period at 50 ms instead of about 133 ms. The CSV gains `peak_gbps_1s`, `active_s`, `client_bytes` and `sample_ms`.
- **`bench/workloads/R1/run.py`:**
  - The commit falls back to `/var/lib/adit/versions`, as in `bench/paths/lib/common.sh`; S3-staged trees have no `.git`, so the block's R1a rows had an empty commit.
  - A reference load (no `--ref`) writes oracle `n/a`, not `unchecked`.
  - Rows end in LF.
- **Path D's GDS preflight recognises GDS 1.17** (#137). gdscheck now lists Lustre as `DDN EXAScaler : nvfs`, not `Supported`. `gdsprobe.py` imports `kvikio.cufile_driver` explicitly, which KvikIO 26.12 requires. Both had made the preflight refuse to measure on the p5e although GDS was active.
- **Path D client setup works offline:** with `FSX_TOOLS_S3`, `D/run.sh setup` installs the Lustre client debs for the running kernel and AWS's EFA setup archive from the bench bucket, instead of the FSx apt repository and the guide, which private-only boxes can't reach (#137).
- **CLAUDE.md:** the shared 8×H200 capacity block runs in us-west-2c (p5e.48xlarge) with the bucket `scttfrdmn-adit-bench-usw2`. It is the one exception to `--region us-east-1` (#137).
- **`hack/g2.sh idle98` takes `IDLE98_REPS=N`:** serve0, then N served-then-idle arms in a row, each after an idle of `IDLE98_LONG_S`. That gives the block's #98 test 10 trials per condition, where the fixed pattern gave 3 (#137).
- **idle98 takes EFA queue-pair numbers from libfabric's INFO log (#98).** `rdma res show qp` lists no EFA QPs, so the earlier capture was empty. adit-get and the proxies now run with `FI_LOG_LEVEL=info FI_LOG_PROV=efa`, and the step writes every `QP enabled! qp_n … qkey …` line per arm to `idle98<tag>-client-qp.txt` and `idle98<tag>-proxy-qp.txt`. On the validation g7e, consecutive client processes got QPNs 16384, 32768, 49152 and 0, so a QPN recurs every fourth process per device.
- **Fixes from the first validation session (#137).**
  - **Path F:** it now loads NIXL's OBJ plugin from the `nixl-cu13` wheel's own plugin directory. The wheel defaults to `/opt/nvidia/nvda_nixl`, where adit's source-built NIXL lives without the OBJ plugin.
  - **Every path:** the active CUDA toolkit's libraries come first on `LD_LIBRARY_PATH` (`bench/paths/lib/common.sh`). The DLAMI's ld.so resolved `libcufile.so.0` from CUDA 12.8 ahead of 13.2, so 13.2's `libcuobjclient` failed to load, and KvikIO (paths B, C and D) loaded the older cuFile.
  - **`F/run.sh`:** fails when gpuload fails, instead of exiting 0.
  - **Health gate:** re-probes once when retransmits are a probe's only fault. A fresh pair's first probe can show a few that don't recur.
- **NIXL and `nixl-sys` move from upstream main `a9f1f7a7` to the v1.6.0 release (`cf2461e0`).** v1.6.0 is the first release that has ai-dynamo/nixl#2294 and #2308, the reason for the pin, and it contains `a9f1f7a7`. The Rust bindings are unchanged since the old pin. `hack/install.sh`'s `NIXL_REF`, `Cargo.toml`, `Cargo.lock` and CLAUDE.md follow.
- **R1 gets its own venv on the client (#137).** `hack/stage-wheels.sh` with `R1=1` stages a vLLM 0.35.0 wheelhouse (with runai-model-streamer and instanttensor for the comparators). `hack/install.sh` builds `/opt/r1-venv` from it, with adit-py and the `adit_vllm` plugin. vLLM pins its own torch, so it can't share the path-tools venv.
- **Path D's 15 unverified items are checked against the AWS and NVIDIA docs, and `bench/paths/D/` follows (#137).**
  - **Sizing:** capacity rounds up to the EFA increment (4.8 TiB at 1000 MB/s/TiB, not 2.4).
  - **Metadata import:** the DRA waits for the `IMPORT_METADATA_FROM_REPOSITORY` task to succeed and times that task. `delete` and the watchdog cancel pending tasks, which would otherwise block deletion and keep the bill running.
  - **Client checks:** setup refuses non-P5/P6 clients (FSx GDS clients). LNet must show `@efa` NIDs and peers.
  - **EFA setup:** runs with `--configure-once`, with its archive sha256 pinned.
  - **nvidia-fs:** built from staged source (≥ v2.29.4, needed on kernel 7.0) with 128 peer devices.
  - **Logging and HSM:** cuFile logging is ERROR for measured passes, and HSM state is read as root from its flags bit.
  - **`gdsprobe.py`:** uses KvikIO 26.10's API; its `compat_mode()` call made the preflight always fail.
- **`hack/g2.sh idle98` captures what ai-dynamo/nixl#2505 asked for (#98).** It records the client's RDMA queue pairs every 2 s during each arm, and the proxies' queue pairs before each arm (`rdma res show qp`), into `idle98<tag>-client-qp.txt` and `idle98<tag>-proxy-qp-<n>.txt`. It also turns on EFA provider logs at warn (`FI_LOG_PROV=efa`) on the client and the proxies. Together they test whether a failing arm's client reuses a departed client's QP numbers.
- **Path C runs offline (#137).** `hack/stage-wheels.sh` also stages Mountpoint for Amazon S3, lith and the fuse3 packages under the wheelhouse's `tools/`. `hack/install.sh` installs them on an offline client, and `bench/paths/C/run.sh`'s `INSTALL=1` uses that copy when it is there.
- **`hack/health.sh` fails a pair whose probe saw any EFA retransmit or retransmit timeout (#114).** Both degraded pairs in G2 showed them in the probe (5/1 and 2/1); one passed the 180 Gb/s floor at 194 Gb/s and then ran at about 23 Gb/s under load. No healthy probe did (0/0 in 9). `ALLOW_RETRANS=1` reports without failing.
- **`hack/g2.sh`'s `plans` step skips a workload whose manifest has expired from the bench bucket and logs it,** instead of exiting 1 (#115). **`idle98` takes `IDLE98_UPTO`** (stop after that many arms; a recycle-off control needs only serve0 and A1) **and `IDLE98_TAG`** (suffixes its output files, so two idle98 runs in one session keep separate outputs) (#117).
- **`hack/g2.sh` counts core files only** in its r98 and idle98 summaries. The previous count also matched the core-limit lines, and logged "3 cores" in a session with none.
- **`hack/repro98.sh` starts and stops its probes reliably.** Each `pkill` now runs in its own `spawn connect` call (a command line that also starts the target matched its own shell, even with a bracketed pattern), and the poll uses `pgrep -f '[a]dit-nixl-probe-init'` (`pgrep -x` never matched, since process names are truncated to 15 characters). The first two attempts in the PR #112 validation session ran no rounds because of these.
- **`hack/stage-src.sh` also builds `aditctl` at the staged commit and uploads it to `s3://<bucket>/adit/bin/`,** where the on-box steps fetch it. The bench bucket's 7-day expiry had removed the old copies, and a session's plans step failed.
- **Documentation audit.** The README now covers the protocol's registration step, every crate and binary, the stub guard and real-NIXL builds, test targets, a G2 session, the offline build path and where results live; it no longer claims zero copies as a fact or that lith shares `adit-fetch`. `bench/paths/README.md` gives the contract's defaults and lists the diagnostic scripts. Path C and D READMEs drop a local path and G3 scheduling, and point sizing and cost to #38. Script headers in `hack/` and `bench/paths/` now match their bodies (defaults, knobs, outputs, the missing `sizing` and `watchdog` phases of `D/run.sh`, and `hack/probe.sh`'s reference to a nonexistent `hack/g0.sh`).
- **`hack/g2.sh` no longer logs a false "results not synced"** for proxy-side steps (an `&&`/`||` chain in `box_run`), and its idle98 and r98 core counts count core files only. Both were wrong in the #98 idle-test session.
- **`hack/g2.sh` streams the client's results to the bucket after every step,** in one sync, and `collect` fetches them from there. In the #60 follow-up, the client's cost-limit terminated it while `collect` was still copying files one at a time over spawn connect, and the r98 and pairsplit rows were lost.
- **`bench/paths/interleave.sh` `CORES=1` raises the hard core limit with `prlimit`** before `ulimit -c`. bgrun's hard limit is 0, so the first r98 run could keep no core. It now logs the limits it got.
- **`hack/g2.sh` pairsplit stops the thread sampler with `pkill -f '[t]hreadcpu.sh'`.** The plain pattern matched the stopping command's own shell, so the samples never left the box.
- **`hack/install.sh` raises its open-files limit to the hard limit.** On a p5en, fetching the 3 GB wheelhouse with the AWS CLI exceeded the default 1,024 files (`AWS_ERROR_MAX_FDS_EXCEEDED`).
- **`hack/g2.sh` and `hack/fetchprobe.sh` drop spawn's SSM banner lines** (`… no public IP (private only) …`, `… via SSM RunCommand …`) from captured output. In #60 they reached the results CSVs.
- **`bench/paths/fetchprobe.sh` samples once a second for the whole arm** (#79). It records the bench's socket fds, threads by name, and per-thread CPU (`pidstat` for the whole arm), and profiled arms run the whole bench under `perf record`. Polling `ss` with thousands of sockets was slower than an arm, so the earlier readback and profile came back empty.
- **`bench/paths/fetchprobe.sh` readback and profiling wait for the bench's first S3 socket.** In the first fetch-CPU run, both sampled the slot-pool allocation instead of the transfer.
- **`bench/paths/fetchprobe.sh` raises the open-files limit to the hard limit and logs it, and warns when an arm has failed chunks.** The first run's arms above 256 CRT connections ran out of file descriptors at the default 1,024, so their chunks failed and retried. Those rows measure that defect, not the fetch path.
- **`hack/g2.sh` `slotcmp` names each cycle's snapshots `c<cycle>-…`** (`CYCLE_BASE` in `interleave.sh`). They used to overwrite one another, leaving only the last cycle (#71).
- **NIXL and `nixl-sys` are pinned to upstream main `a9f1f7a7`** (Scott, 2026-10-23); they were v1.2.0. That commit has sender-keyed LIBFABRIC notifications (ai-dynamo/nixl#2294, the fix for #50) and the endpoint/CQ lock (#2308, the likely fix for #51); no release has either yet. `hack/install.sh` builds that commit and rebuilds when the ref changes.

### Added

- **R4's spectrum runs on every path's delivered bytes and is compared across paths (#24, #163).** `CONSUME=kmer` makes paths B, C, D and F (`gpuload.py --consume kmer`) hand each BAM whose oracle passed to kmer.py's spectrum on its GPU, outside the measured window and once per key per results file. For E, `bench/workloads/R4/adit_consume.py` delivers each BAM through adit-py's client over the same proxies and runs the same spectrum. `bench/workloads/R4/compare.py` fails if two paths' spectra of a key differ, if a consumer failed, or if a path is missing a key. No GPU has run this yet.
- **`hack/perfprobe.sh`: can perf count this host's memory traffic? (law 1, #31, #163)** Run on a box from the client AMI at the full-host size of a GPU host's CPU family: c6a.48xlarge (EPYC 7R13, as p5e) or c7i.48xlarge (Sapphire Rapids, as p5en). It records `perf_event_paranoid`, the PMUs the kernel exposes and the memory-controller events perf lists. Each candidate event set is invoked the way `counters.rs` does, over a null window and over 16 GiB written to tmpfs and read back. A set resolves only if both windows exceed the null window by 80% of the bytes moved. A core-PMU set per vendor is the positive control and a candidate fallback: DRAM fills by the cores on AMD; L3 misses and dirty L2 evictions on Intel, whose offcore-response events do not open in a KVM guest. Results go to the bench bucket.
- **Block results (#137):** `bench/results/paths-blk-usw2.csv` holds 68 rows from the 8×H200 block (p5e.48xlarge, us-west-2c, 2026-12-20): the E ladder, ceiling, idle98 off and on, the path B sweep, path C, R4 delivery, R1a and path D. `bench/results/fetch-blk-usw2.csv` holds the CRT fetch on the GPU host.
- **`hack/roofline.sh`: the client's EFA write-only ingest ceiling (#155).** Every proxy writes host DRAM into its own GPU at once with the NIXL-only probes (no S3), all starting at the same instant. The rate is the client's summed `rdma_write_recv_bytes`, sampled about every 50 ms, peak over 0.5 s; per-device deltas show the rails used.
- **`adit.Client.get_many(reqs, concurrency=32)`** fetches many `(path, url, start, end, dest_offset)` ranges concurrently into the client's buffer, in order, and raises on the first failure. The R1 vLLM loader uses it to fetch a rank's tensors (#137).
- **R1's vLLM loader and run driver (#137).** `bench/workloads/R1/adit_vllm` is a vLLM general plugin that adds `--load-format adit`: each tensor-parallel rank fetches its checkpoint tensors from S3 into its GPU through `adit.Client.get_many`, in waves through a registered staging buffer (`slice=whole` or `rows`). `bench/workloads/R1/run.py` times `LLM(...)` to the first token with host-wide counters, checks every rank's weight checksums against a reference load, and has a separate batch-invariant logprob check. It targets vLLM 0.35.0. Not yet run; it needs PR #145.
- **R4's GPU consumer (`bench/workloads/R4/kmer.py`) and CPU reference (`kmer_ref.py`) (#137).** It computes a hashed canonical 21-mer spectrum of a BAM already in GPU memory: BGZF block index on the GPU, nvCOMP batched deflate (low-level C API through ctypes), and records walked in parallel between the BAI's linear-index starts. The bytes never leave the GPU. The reference uses the same definition in the standard library and numpy. It is checked against brute force, and the BAI starts against a real BAM prefix. The GPU path has not run yet. `nvidia-libnvcomp-cu<N>` joins the path-tools lists.
- **Staging and oracle manifests for real workloads (#137).** `hack/manifest-s3.py` builds an oracle manifest for objects already in S3: it streams each object, hashes 8 MiB parts, and compares the result with S3's stored SHA-256 composite where one exists (a neutral instrument). `hack/stage-model.sh` streams a Hugging Face repository (R1a: Qwen2.5-72B-Instruct, pinned to the resolved commit) into the bench bucket with SHA-256-checksummed 8 MiB parts, then builds its manifest. `bench/workloads/R4/` lists R4's 8 BAM keys (190.4 GB, public).
- **Path F: NIXL's OBJ (S3) plugin on the GPU host (#121).** `gpuload.py --mode nixlobj` reads each object through NIXL's S3 CRT engine into a pinned, NIXL-registered host buffer, then copies it to the GPU and checks it with the shared oracle. `bench/paths/F/run.sh` sweeps `throughput_target_gbps`, chunk size and objects in flight. It runs from the published `nixl-cu13==1.6.0` wheel, which bundles the OBJ plugin and the AWS SDK; the wheel is added to the path-tools lists in `hack/install.sh` and `hack/stage-wheels.sh`. Not yet run.
- **Project documentation in `docs/`, the start of the project website (#123).** `docs/paths.md` diagrams every S3 → GPU path (A–G, Mermaid) and the shape of problem adit fits. `docs/results.md` shows the calibration results so far, with each chart's numbers as a table. `bench/report/plots.py` draws the charts (light and dark SVG, standard library only) from `bench/results/*.csv`. CLAUDE.md now lists `docs/` among the allowed local files.
- **`bench/results/paths-g2117.csv`: the #117 session.** It holds the #98 idle test with recycle off and on, the E8/E4/E2/E1 ladder on T2, the #54 path-B grid edge and the ceiling (us-east-1a, 2026-11-08/09). Recycle off: 1 of 3 served-then-idle arms failed. Recycle on: 0 of 3. The E8 rows are gated by a degraded proxy pair (#114).
- **`bench/results/paths-g2112.csv`: the PR #112 validation run of the #98 idle test** (us-east-1a, 2026-11-08). With transport recycle on, all 7 arms passed the oracle, and the recycle counter stepped at A1, A2 and C. proxy-0 failed the health gate (107 Gb/s), so the rates are not results and the result is provisional.
- **adit-proxy recreates its NIXL transport after idle (#98).** When an agent registers after the proxy has served one and then idled for at least `--recycle-idle-s` (default 180; 0 = never), the proxy first replaces its NIXL agent and backend, registers the pool again, and forgets every agent. Agents that register again (the client does so on `428`) continue as before.
  - **Why:** in the PR #108 validation run, retiring departed agents' metadata did not prevent the first writes failing after about 4 min idle; only a process restart did.
  - **Read back:** `/metrics` reports `adit_proxy_transport_recycled_total` and `recycle_idle_s` in `adit_proxy_config`.
- **A NIXL-only reproducer for #98 / ai-dynamo/nixl#2505: `adit-nixl-probe-init --idle-before 300,0,300` and `hack/repro98.sh`.** One long-lived initiator agent (host DRAM) writes to a sequence of fresh target processes (VRAM, a new agent each), idling before each further round. There is no S3, HTTP or adit-proxy involved. A failed round is reported per round (`ROUND k … PASS|FAIL`), and the exit status is non-zero if any round failed. The NIXL team asked for a script to reproduce the issue.
- **`bench/results/paths-g2108.csv`: the PR #108 validation run of the #98 idle test** (us-east-1a, 2026-11-06). Idle-agent retirement fired before every arm after the first, yet the served-then-idle arms (A1, A2, C) still failed. Invalidating departed agents' metadata does not prevent #98.
- **adit-proxy retires idle client agents (#98).** When an agent registers, the proxy first invalidates the NIXL metadata (`invalidate_remote_md`) of every other agent that has been idle for at least `--retire-idle-agents-s` (default 60; 0 = never). An agent with a transfer in progress is never retired.
  - **Why:** in the #98 idle test, a proxy that had served an earlier, exited client and then idled about 4 min failed its first writes to the next client, and that client aborted in the EFA provider (ai-dynamo/nixl#2505).
  - **Read back:** `/metrics` reports `adit_proxy_agents_retired_total` and `retire_idle_s` in `adit_proxy_config`.
- **adit-client registers again on `428`.** It keeps each agent's metadata, re-registers with the proxy that answered `428` (a retired agent), and retries the request once. `Client::reregistrations()` counts this, and adit-get's notes report it as `reregistrations=`.
- **`bench/results/paths-g298.csv` and `fetch-g298split.csv`: the #98 idle test and the #53 pair split** (us-east-1a, 2026-11-01).
  - The idle test's served-then-idle arms failed (8.4, 7.5 and 4.5 min idle), each with an EFA provider abort under NIXL's progress thread. The control and the restarted-then-idle arm passed.
  - In the pair split, production ran at 0.870 ± 0.013 of fetch-only.
- **`hack/g2.sh` step `idle98`, a direct test of #98's hypothesis.** It runs one arm (default G2P01 on T2-256) four ways:
  - after the proxies have served a client and idled 7 min, twice;
  - as a control right after one of those;
  - after a proxy restart plus a 7 min idle (proxies that served no one);
  - after serving and a 3 min idle.

  Cores are kept and `FI_LOG_LEVEL=warn` is set; the proxies' WARN lines and the client's EFA kernel messages are captured.
- **`bench/results/paths-g261.csv` and `fetch-g261split.csv`: the #60 follow-up session** (us-east-1a, 2026-11-01). It has:
  - the ladder at a fixed 64 objects per proxy (H-scale);
  - the extended KvikIO grid with run 3's best point as an anchor (#54);
  - B512 against E8 interleaved (H-ceiling);
  - the #53 fetch-only arms.

  Two rows have `oracle=partial` (#98). The r98 and pairsplit G1P0 rows were lost to the client's cost-limit termination; their rates are in the #60 report.
- **`hack/stage-wheels.sh`, and the client's path tools offline.** Run on a box from the client AMI that has an internet route, `stage-wheels.sh`:
  - installs the same packages as `install.sh`'s pathtools stage;
  - downloads exactly those versions as wheels;
  - checks that a fresh venv installs them with `--no-index`;
  - uploads the wheelhouse and s5cmd to `s3://<bucket>/adit/src/wheels-py<XY>-cu<N>/`.

  `install.sh` with `ADIT_SRC_S3` installs the path tools from there when the AMI lacks them, so path B and adit-py run on private-only clients (H-ceiling).
  The wheelhouse is built with `pip wheel` so it holds only wheels (`s3torchconnector` 1.5.0 is a source distribution on PyPI), and it keeps `setuptools`, which `torch` requires at install. The script's own offline check caught both.
- **`hack/g2.sh` steps `r98` and `pairsplit`.**
  - `r98` (#98) repeats E<N> on T2 with adit-get core dumps kept (`CORES=1`, core_pattern to `/var/tmp`) and libfabric warnings (`FI_LOG_LEVEL`). It then captures the client's EFA kernel messages and the proxies' failed-transfer warnings.
  - `pairsplit` (#53) rotates, on proxy 0 and GPU 0, a fetch-only run (`adit-fetch-bench`) against G1P0, with proxy 0's per-thread CPU sampled. It ends with one G1P0 under `perf record`.
- **`bench/paths/threadcpu.sh`** samples per-thread CPU of one process from `/proc`. It needs no sysstat, which offline boxes lack.
- **`bench/paths/interleave.sh` `E_CONC_PER_PROXY`** sets E<k>'s concurrency to k × the value, so every rung has the same per-proxy load. #60's ladder held the total fixed instead, which confounded H-scale.
- **`CEIL_E_CONCURRENCY`** in `hack/g2.sh`'s ceiling step runs E at its best concurrency (law 3).
- **`bench/results/paths-g260.csv`: #60, the full balanced 8-proxy ladder on p5en.48xlarge** (us-east-1a, 2026-10-31). It has 24 rows:
  - the ladder: E8, E4, E2 and E1 × 3 cycles at 4,096 slots;
  - slotcmp: E8 at 2,048 and 4,096 slots, 3 cycles;
  - csweep: E8 at concurrency 128 and 512, 3 cycles each.

  The boxes were private-IP only and built offline from staged source. One row (ladder cycle 2, E8) has `oracle=partial`: RDMA write failures to GPUs 4–7, then an EFA provider abort in adit-get (#98).
- **`hack/stage-src.sh` and an offline mode in `hack/install.sh` (`ADIT_SRC_S3`)** for boxes with no internet route (`--no-public-ip`, #60). From the operator machine, `stage-src.sh` uploads a `git archive` of a pushed ref (with a `COMMIT` file) and `cargo vendor` of its locked crates, including `nixl-sys`, to `s3://<bucket>/adit/src/<sha>/`. It also uploads the NIXL source at the pinned ref, with its meson subprojects, to `adit/src/nixl-<ref>/`; the AMIs carry NIXL v1.2.0, so every refresh rebuilds NIXL. `install.sh` then builds NIXL (`--wrap-mode=nodownload`) and adit (`cargo --frozen`) from these, and refuses if the AMI lacks any other stage that needs the internet. The exception is the client's path tools, which the client AMI lacks: offline, a client gets adit's binaries only, without path A/B tools or adit-py, and `versions` records `pathtools=absent`. `adit_src` in `versions` records the source. `hack/g2.sh` and `hack/fetchprobe.sh` take `OFFLINE=1`: they stage `ADIT_REF` and refresh each box with `install.sh` from the staged tree.
- **`aditctl fleet up --no-public-ip`** passes spawn's `--no-public-ip` (spawn 0.151.0, spore-host/spawn#1433). Every box launches with private IPs only, so no Elastic IP is needed per multi-card EFA box, and spawn refuses a VPC that lacks the endpoints. `hack/g2-place.sh` gains `NO_PUBLIC_IP=1`, which passes the flag and skips the Elastic IP headroom checks.
- **Slot occupancy and the completion lever** (#86, #76).
  - `adit-proxy` exposes `adit_proxy_slots_in_use` (gauge) and `adit_proxy_slot_hold_ns_total` (summed per-chunk hold from acquire to release, through write completion). Mean occupancy is then measured, not inferred from Little's law.
  - `adit-get` notes now carry the notification lag after the proxies' HTTP answers (`notif_lag_ms` mean, p99 and max) and, per wave, the wall time and drain tail (median to last request completion), plus the tail's share.
- **Occupancy sampler and binding readback** (#86). `bench/paths/interleave.sh` samples every proxy's `adit_proxy_slots_in_use` every `OCC_EVERY` seconds (default 0.5) while an E or G arm runs, into `<arm>-occupancy.txt`. The `pairbind` step also reads back the running proxy's `Cpus_allowed_list` and its `NIXL_*` environment.
- **G2 pairbind results** in `bench/results/paths-g2pb.csv` (#86): `adit-proxy` unbound, bound to node 0, and bound with the NIXL rail override, each with RDMA writes into one and two H200s. 18 rows, all oracle ok, with proxy CPU per GB, per-rail write bytes and the pool's NUMA placement.
- **`hack/g2.sh` `pairbind` step** (#86): checks the NUMA binding with RDMA writes. `PAIRBIND_ARMS` run with `adit-proxy` unbound, bound to node 0 (`numactl`), and bound with NIXL allowed both rails; the modes alternate per cycle. After each start the step records the pool's placement and the NUMA-balancing state. `start_proxies` takes an optional wrapper.
- **Placement-controlled fetch probe results** in `bench/results/fetch-fpplace.csv` (#86): the slot pool placed on node 0 or node 1 (`numactl --preferred`), each with NUMA balancing on and off, plus node-0 CPU and memory binding. 15 rows, 0 failed chunks, with the placement read back from `numa_maps`.
- **Placement-controlled fetch arms** (#86). In `bench/paths/fetchprobe.sh`, `p<k>` runs the bench under `numactl --preferred=k`, so the slot pool lands on node k. Each arm reads its page placement back from `/proc/<pid>/numa_maps` once the transfer is under way.
- **Mechanism probe results** in `bench/results/fetch-fpmech.csv` (#76, #86): NUMA balancing off, NUMA binding to node 0, and 64 event loops, on one c8gn.48xlarge. 15 rows, 0 failed chunks, with NUMA hint-fault and migration counts per arm.
- **Mechanism arms in `bench/paths/fetchprobe.sh`** (#76).
  - `n0` turns NUMA balancing off for the arm and restores it after.
  - `b<k>` binds the bench to NUMA node k (`numactl`).
  - Each arm records `numa_balancing`, the binding, open files and NUMA vmstat counters.
  - Profiled arms run `perf` as the login user, with `perf_event_paranoid` and `kptr_restrict` relaxed and restored. Reports are a flat symbol list, the callers of the top symbols, and per thread.
  - `hack/fetchprobe.sh` installs `numactl`.
- **Fetch-CPU probe results** in `bench/results/fetch-fpcpu.csv` (#76, #79): event-loop sweep (8/32/64/96/default) and an HTTP A/B on one c8gn.48xlarge, 26 rows, 0 failed chunks. They include the CRT connection count (about 1,500) and event-loop thread counts read back from the running bench.
- **Fetch-CPU probe arms in `bench/paths/fetchprobe.sh` (#76, #79).**
  - `e<n>` sets the CRT's event-loop threads; `h` fetches over plain HTTP, as a TLS A/B.
  - The readback now counts the bench process's own sockets (`ss -p` filtered by its pid) per local address and port, at several points in the arm. It also records threads by name and per-thread CPU (`pidstat -t`).
  - `PROFILE_ARMS` reruns arms under `perf record -g` after the cycles. Those rows are labelled `-perf` and are not comparison rows.
  - `hack/fetchprobe.sh` installs perf and sysstat on the box.
- **Second-interface fetch probe results** in `bench/results/fetch-fp2nic.csv`: one c8gn.48xlarge with an IP on both network cards, `adit-fetch-bench` binding S3 to one interface or both (PR #77 branch). 15 rows, 0 failed chunks. Both interfaces carried traffic, but there was no lift.
- **`--network-interfaces` on `adit-fetch-bench` and `adit-proxy`** (#53). Takes a comma-separated list of interfaces; the CRT binds S3 connections to them round-robin (`network_interface_names`), for multi-ENA proxies. The proxy reports it in `/metrics` `adit_proxy_config{network_interfaces=…}`.
- **Second-interface arms in `bench/paths/fetchprobe.sh`** (#53).
  - `i<n>` binds the CRT to the first n of `NET_IFACES`. `NET_IFACES` defaults to the box's ENA interfaces, with the default-route interface first.
  - Each arm reads back, mid-run, the established S3 sockets per local address and the bench's thread count.
  - `hack/fetchprobe.sh` clears the box's previous outputs before a run.
- **Fetch-only probe results** in `bench/results/fetch-fp.csv`: one c8gn.48xlarge in us-east-1a, no GPU, T2-256, 8 arms × 3 cycles, 0 failed chunks. The rows carry median time to first byte and body time per chunk, and ENA inbound-allowance counts.
- **Fetch-only probe (#53).** `bench/paths/fetchprobe.sh` runs `adit-fetch-bench` arms (slots, objects in flight, CRT max connections and throughput target), rotated over cycles on one proxy. Per arm it snapshots `ethtool -S` for each ENA interface, the EFA counters and `/proc/net/dev`, and keeps the per-chunk timing log. Beforehand it records the network card of every EFA device and ENA interface, and the route S3 traffic takes. `hack/fetchprobe.sh` drives it from the operator machine.
- **Per-pair cap probe results** in `bench/results/paths-g2pp.csv`: 36 rows from us-west-2b, on a p5en with three c8gn.48xlarge (two-rail, two-rail, one-rail), all oracle ok. They cover the pairs arms (1–2 GPUs × 1–2 proxies, one rail, buffer 16/64/96 GiB, progress delay 0) and pairslots at 2048/4096 slots.
- **Per-pair cap probe (#53).**
  - `bench/paths/interleave.sh` gains `G<g>P<ids>[-b<GiB>][-d<us>]` arms: the first g GPUs, served by the proxies at the listed indices, with optional per-arm buffer size and NIXL progress delay.
  - `hack/g2.sh` gains `pairs` and `pairslots` steps on a new T2-256 plan.
  - `hack/g2-place.sh` gains `CLIENT_TYPES` and `FLEET_EIPS`.
- **Every cold rung's `drop_caches` is now verified (#70).** `hack/drop-caches.sh` reports the page cache before and after and fails on error. `cold()` keeps each status line in `<out>.cold`, and the `collect` step fetches it.
- **G2 run 5 results (balanced ladder, one GPU per proxy)** in `bench/results/paths-g2r5.csv`: p5en with 7 × c8gn.48xlarge on both EFA rails, 4096 slots. There are 24 rows (slotcmp, ladder, csweep), and 23 are oracle ok. The partial row is the #51 abort. `hack/g2.sh` gains the `slotcmp` step and `DEVICES_PER_ARM`, which `bench/paths/interleave.sh` honours by giving E\<k\> the first k GPUs. `hack/g2-place.sh` tries proxies first in us-east-1c and us-east-1f.
- **G2 run 4 results (two-rail proxies)** in `bench/results/paths-g2r4.csv`: p5en with 7 × c8gn.48xlarge on both EFA rails, NIXL `a9f1f7a7`. `hack/g2-place.sh` gains `REGIONS` and `REQUIRE_ALL_RAILS`, and `hack/g2.sh` takes the proxy list from the fleet, so a proxy that never placed leaves no gap.
- **`aditctl teardown` releases orphaned spawn Elastic IPs.** In each region it runs `spawn cleanup --elastic-ips` (spawn 0.142.0, spawn#1232), then verifies on EC2 that no unassociated spawn launch Elastic IP remains, failing otherwise. `--no-eip-cleanup` skips this.
- **`hack/g2.sh` `csweep` step (#53)** and a wider path B grid (#54). **G2 run 3 results** are in `bench/results/paths-g2r3.csv`: p5en and 8 × c8gn.48xlarge (1 rail) on NIXL `a9f1f7a7`. All 45 rows have oracle ok, with 0 aborts.
- **Multi-rail reproduction with a NIXL control** in `bench/results/paths-r51mr.csv`, run on p5.48xlarge with 32 EFA rails. On NIXL v1.2.0, one agent shared by 2 proxies failed 10 of 10 runs, with 6,839 duplicate-fragment warnings and 1 #51 abort (the EFA "Local memory registration … IOVA" error). On upstream main `a9f1f7a7` the same runs failed 0 of 10, with no warnings and no aborts. One agent per GPU was clean on both.
- **#51/#50 small reproduction:** `bench/paths/repro51.sh`, the `hack/g2.sh` `repro51` step and `hack/r51-place.sh`. The results are in `bench/results/paths-r51.csv`. One NIXL agent shared by two proxies lost notifications in 9 of 10 runs, with NIXL's "Duplicate fragment received" warnings. One agent per GPU, each pinned to one proxy, lost none in 20 runs. The #51 abort did not reproduce on one rail (0 of 30).
- **G2 rerun results** in `bench/results/paths-g2r.csv` (#48): p5.48xlarge client and 8 × c8gn.48xlarge proxies with one rail each in us-east-2. It covers the T2 proxy ladder, the path B tuning grid with its best configuration, the #50 probe, and the client EFA abort backtrace (#51).
- **`aditctl fleet up --proxy-efa-interfaces N`** (spawn's `--efa-interfaces`). `hack/g2-place.sh` gives every proxy both rails only when the region's Elastic IPs hold the whole fleet, otherwise one rail each, and launches proxies on-demand.
- **Per-arm snapshots in `bench/paths/interleave.sh`.** Every proxy's `/metrics` and the client's per-device EFA counters are saved before and after each E arm, for per-lever attribution and stall forensics (#51).
- **EFA counters in proxy `/metrics`.** `adit-proxy` exposes its own EFA hw_counters per device (`adit_proxy_efa{dev,counter}`).
- **`hack/g2.sh` `bsweep`** tunes path B (threads × task size × objects in flight) on the client before H-ceiling (law 3).

- **`adit-get --agent-per-gpu`** gives each destination GPU its own NIXL agent. One agent holding 8 VRAM regions lost notifications for every region but the first under concurrent writes on p5en (#50).
- **`hack/g2-place.sh`** retries placement across every approved p5en region: proxy first where clients land without proxies, and a client that lands without a proxy is retired. **`hack/bench-bucket.sh`** creates regional bench buckets configured like the us-east-2 one.
- **G2 results** in `bench/results/paths-g2.csv` (#48): p5en client, 8 × c8gn.48xlarge proxies, T2 stripe ladder, path B on 8 GPUs, T1 spread. Partial rows are defects (#51), not results.

- **Multi-GPU destinations (G2, #48).**
  - `adit-get --devices 0,…,7` registers one buffer per GPU with one NIXL agent (`ClientAgent::with_regions`) and sends whole objects to the least-filled GPU. `--spread` instead splits each object into part-aligned segments, one per GPU.
  - Each GPU hashes its own segments. The object's part digests are their concatenation, checked against the manifest as before.
  - `Client::with_dests` / `get_into` address a request to one of several registered destinations, and notification offsets stay destination-relative.
  - Path B's loader (`gpuload.py --devices`) spreads objects round-robin over the same GPUs.
- **Per-EFA-device counters.** The counter window keeps deltas per device (`Measured::efa_by_dev`), and `adit-get` notes `rails=active/total` per run.
  - `hack/wseries.sh` sums counters over every EFA device; it previously broke on multi-card boxes. It also reports `rails`.
  - `hack/health.sh` with `ALL_RAILS=1` fails a proxy whose EFA devices did not all carry writes.
- **`aditctl fleet`:**
  - `--proxy-spot` (spot first, on-demand on capacity or quota errors);
  - proxies launch in parallel once the first is up;
  - `VerifyEFA` requires as many EFA interfaces as the instance type supports, not just one (spawn#661).
- **`hack/g2.sh`** raises each proxy's open-file limit to the hard limit. At 2,048 slots the default 1,024 turned fetches into `AWS_ERROR_MAX_FDS_EXCEEDED` 502s.
- **`hack/g2.sh`** drives the G2 session: refresh, per-proxy health, proxy start with configuration read back, presign, the stripe ladder, chunk and slot sweeps, T1 spread, H-ceiling and collect. **`hack/gen-box.sh`** is the generator role. `bench/paths/interleave.sh` takes `E<n>` arms over `PROXIES`, `B<threads>` arms, and `DEVICES`, `CHUNK_MIB` and `E_ARGS`.

- **`bench/paths/interleave.sh`** runs path arms in a rotated order every cycle, so time-of-session effects (S3 warm-up on a repeatedly read key) spread across arms instead of confounding them (#45).
- **`bench/paths/A/stages.sh`** splits path A into the s5cmd download (its own wall and rusage) and the local load, for per-stage attribution.

- **Path D sizing by target throughput.** `bench/paths/D/run.sh sizing` prints the PERSISTENT_2 configuration and $/hr needed to feed a client at a given rate. `plan` and `create` size for the larger of the working set and `TARGET_GBPS`, so path D runs at its best (law 3), not at the 4.8 TiB minimum. Path C pins lith (`LITH_VERSION`, default v1.18.1).

- **Path runners A–E** with one contract (`bench/paths/README.md`):
  - **A:** s5cmd → NVMe → pinned → `cudaMemcpy` via `adit-load`, with the copy inside the window.
  - **B:** KvikIO `RemoteFile` swept over threads and task size, and the S3 Connector for PyTorch.
  - **C:** lith and Mountpoint + cuFile compat. Scaffold.
  - **D:** FSx for Lustre PERSISTENT_2 + EFA + DRA + GDS, with a cost plan, CONFIRM-gated create and a deadline watchdog. Scaffold.
  - **E:** `adit-get`.
  
  B, C and D share one GPU loader (`bench/paths/lib/gpuload.py`) with the same counter window and GPU oracle as E. The client bootstrap installs s5cmd and a Python env with CuPy, KvikIO, PyTorch, the S3 Connector and adit-py.
- **Per-row NIC placement verdict** (#26). `adit-get` compares the NIC's one-sided placement
  counters (`rdma_write_recv_bytes` + `rdma_read_bytes`) with the payload and writes
  `placement=nic|emulated|unknown` into every row. On `emulated` it exits non-zero unless
  `--allow-emulated` is given. The GPU oracle checks bytes, not how they arrived; on g6e every
  emulated transfer passed it while copying through host memory (#20, #25).

- **Instruments for the G0-close round:**
  - per-chunk stage histograms on `/metrics`: slot wait, fetch, write wait and write, so pipeline throughput can be split by stage (#18);
  - per-chunk timings in `pipeline::Outcome`;
  - `adit-fetch-bench` reads many objects from a plan, rewrites the URL scheme for a TLS A/B, and logs every chunk;
  - a CRT `GetObject` request type alongside `Default`;
  - client knobs for the notification pump's back-off and NIXL's progress-thread delay (#17);
  - a write-probe health gate (`hack/health.sh`) that `hack/g0c.sh` runs before the ladder and every 5 rungs.

- **Client-initiated READ in the probe pair** (`--op read`). This is the design's fallback for EFA without hardware RDMA write. On g6e it completes correctly, but it is emulated as well (#20).
- **The capability matrix records hardware RDMA into VRAM from EFA counters.** `fi_info` lists `FI_RMA` even where libfabric emulates it, so its flags are not evidence (#20).

### Fixed

- **Lost notifications and stalled writes with many proxies (#50, #51).** `adit-get --pin-gpu-proxy` (with `--agent-per-gpu`) serves each destination GPU from exactly one proxy and does not stripe a request across proxies. NIXL 1.2.0's LIBFABRIC target matches notifications to writes by a 16-bit transfer id only, and every initiator numbers its transfers from 1. Two proxies writing into one agent collide: the second notification is dropped as a "duplicate", and the leaked placeholder entries grow the map the target scans on every completion. `hack/g2.sh` uses it by default; its `confirm50` step checks the mechanism.
- **Host CPU counts bursty work.** `host_cpu_s` is now online CPUs × wall − (idle + iowait), with idle accounted precisely under NOHZ. The tick-sampled sum missed most of a process that wakes every ~100 µs: G2 on p5en read host 1.49 s against 3.60 s for the process alone. It also counted `guest` twice and included `steal`. The old figure is kept as `host_cpu_ticks_s` (#27).
- **GPU verification left the GPU mostly idle.** `adit-get` hashed each object with its own
  kernel launch: 128 threads for a 1 GiB object, synchronized one at a time. On T2 (1,000 × 1 GiB)
  that made verification about 4× the transfer time. One `sha256_segs` launch now hashes every part
  of a wave (`Gpu::sha256_parts_many`). The CPU-shim check passes, and a hardware test compares the
  result with the per-object and CPU digests.

- **Host CPU could read below process CPU** (#27). The counter window now closes the process
  sample before the host sample, so the host window encloses the process window, and deltas
  saturate. A Linux test busy-loops 0.4 s and checks the two counters agree.

- **NIXL registrations of 16 GiB or more failed on the proxy** (#19). The EFA installer runs with
  `--skip-limit-conf`, which left `memlock` at the distro default of about 15 GiB.
  `hack/install.sh` now installs an unlimited `memlock` limit for new sessions.

- **Repository, laws and CI.** Apache 2.0 license, README, this changelog, `CLAUDE.md` holding
  the nine laws, and a single CI gate (`.github/workflows/gate.yml`) that runs the Rust tree
  (`cargo fmt`, `clippy`, `cargo test` against the NIXL stub API) and the Go tree (`go vet`,
  `golangci-lint`, `go test -race`) plus the bench CSV schema check.
- **The engine, end to end on a loopback data plane** (#5). `adit-fetch` issues ranged GETs
  against presigned URLs through the AWS CRT into caller buffers. `adit-proxy` turns one
  `GET /{bucket}/{key}` into chunked fetches, each RDMA-written by NIXL to its offset in the
  client's registered buffer with a completion notification. `adit-client` registers the GPU
  buffer, stripes objects across proxies, and accounts completion from notifications. A get
  succeeds only if every proxy answered `200` and the notifications cover exactly the requested
  bytes; otherwise it returns `Partial` with the covered and missing ranges. The tests cover a
  proxy killed mid-transfer, persistent and transient S3 503s, out-of-order fetches and writes,
  and ten-run identity over a scaled-down T2.
- **S3 request counts include the CRT's own retries.** The CRT retries 503s internally. Counting
  one request per range under-reported them, and the tests caught it. Requests are now counted
  from the CRT's per-request telemetry, failed attempts included, and the tests assert the count
  equals what the server saw.
- **GPU oracle.** A CUDA kernel compiled at runtime through NVRTC computes the SHA-256 of every
  part of a device buffer in parallel. The composite of those part digests is compared with
  S3's stored multipart `ChecksumSHA256` and with the generation manifest (design #1, item 1).
- **H-zero counters** around every transfer window: host and process CPU-seconds, EFA device
  counters, and memory-controller traffic through `perf` where the instance exposes it.
  Otherwise the column reads `unavailable`, never a guess.
- **Binaries for the boxes:** `adit-proxy`; `adit-get` (path E: results rows with counters);
  `adit-load` (path A's GPU half, with the copy step inside the measured window); and the G0a
  probe pair `adit-nixl-probe-init` / `adit-nixl-probe-target`. Every binary refuses to measure
  when built against the NIXL stub.
- **`aditctl`** (Go, no cgo):
  - `gen`: deterministic toy workloads uploaded multipart with SHA-256 checksums; refuses unless
    S3's composite matches.
  - `presign` and `region-check`: both refuse cross-region I/O.
  - `price`: on-demand from the Price List API, spot from history.
  - `fleet up/down/status`: through spawn. Candidates are tried in ranked order (region, AZ,
    spot or on-demand) because GPU capacity is scarce. Each fleet gets a self-referencing EFA
    security group shared by proxies and clients of different instance types.
  - `teardown`: verified via `spawn list`.
  - `report --check`: the CSV schema plus the mechanically checkable laws (configuration and
    commit on every row; counters on every adit row).
- **`hack/install.sh`** bootstraps a proxy or client box: EFA, NIXL `v1.2.0` with the LIBFABRIC
  plugin, nixlbench, Rust, and the adit build against the real NIXL. **`hack/probe.sh`** collects
  the single-box facts for the capability matrix.

### Removed

- The two planning documents committed by mistake in the first commit. The project document
  lives outside the repository and is linked from the pinned design issue.
