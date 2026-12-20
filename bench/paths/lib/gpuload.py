# SPDX-License-Identifier: Apache-2.0
"""GPU loaders for paths B, C and D: the same window, oracle and row code for every path.

Modes:
- `remotefile`: KvikIO RemoteFile over the presigned HTTPS URL, straight into a CuPy device buffer.
  This is path B's streaming loader.
- `s3connector`: the S3 Connector for PyTorch reads into host memory, then `.cuda()`. This is path
  B's second loader.
- `cufile`: KvikIO CuFile over a filesystem path. In compatibility mode (POSIX read + bounce) it is
  path C on a FUSE mount; with GDS it is path D on FSx for Lustre.
- `nixlobj`: NIXL's OBJ (S3) plugin on the GPU host, through NIXL's Python API: each object is read
  in `--obj-chunk-mib` pieces into a pinned, NIXL-registered host buffer (the OBJ engines on AWS take
  DRAM only; VRAM needs cuObject), then copied host -> device. This is path F (#121), run from the
  published `nixl-cu13` wheel (it bundles the OBJ plugin and the AWS SDK), as a user would.

With `--devices 0,1,...` objects go round-robin across the listed GPUs (G2's 8-GPU client), each
GPU with its own `--buffer-gib` per wave, and each object is checked on the GPU it landed on.

Every run opens one `adit.Window` (the same counters the Rust runners use) around the reads only.
Every object is then checked on the GPU (`adit.Gpu.sha256_parts` + `adit.check` against the
manifest), and one row in `bench/schema/paths.csv` order is appended.

With `--consume kmer` (R4, #24), each object whose oracle passed is then handed, still on its GPU and
outside the window, to R4's k-mer spectrum (bench/workloads/R4/consume.py); per-object spectra go
to `--consume-out` for bench/workloads/R4/compare.py to check across paths.

    python3 bench/paths/lib/gpuload.py --mode remotefile --plan plan.jsonl --meta path=B ...
"""

import argparse
import csv
import json
import os
import sys
import time


def schema(path):
    with open(path) as f:
        for line in f:
            if line.strip() and not line.startswith("#"):
                return line.strip().split(",")
    raise SystemExit(f"no header in {path}")


def load_lines(path):
    with open(path) as f:
        return [json.loads(l) for l in f if l.strip()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=["remotefile", "s3connector", "cufile", "nixlobj"])
    ap.add_argument("--plan", help="manifest JSONL with presigned `url` (remotefile)")
    ap.add_argument("--manifest", help="manifest JSONL (s3connector, cufile)")
    ap.add_argument("--dir", help="file root: object key K is DIR/K (cufile)")
    ap.add_argument("--region", default="us-east-1")
    ap.add_argument("--device", type=int, default=0)
    ap.add_argument("--devices", default="", help="comma-separated GPUs (overrides --device); objects round-robin")
    ap.add_argument("--threads", type=int, default=0, help="KvikIO thread pool (0 = library default)")
    ap.add_argument("--task-size-mib", type=int, default=0, help="KvikIO task size (0 = default)")
    ap.add_argument("--compat", choices=["on", "off", "auto"], default="auto", help="KvikIO compat mode")
    ap.add_argument("--concurrency", type=int, default=1, help="objects in flight")
    ap.add_argument("--obj-chunk-mib", type=int, default=256, help="nixlobj: bytes per NIXL read and pinned staging slot")
    ap.add_argument("--obj-gbps", type=int, default=100, help="nixlobj: OBJ backend throughput_target_gbps (sizes the CRT's connections)")
    ap.add_argument("--obj-crt-min", type=int, default=10 << 20, help="nixlobj: crtMinLimit (objects at least this large use the CRT client)")
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--fill-events", default="auto",
                    help="law 1 (#163): core-PMU DRAM-fill events (auto: by CPU vendor; empty disables)")
    ap.add_argument("--fill-null-s", type=float, default=5.0,
                    help="seconds of null window before the runs; its fill rate is netted out of each run (0 skips)")
    ap.add_argument("--buffer-gib", type=int, default=80, help="GPU memory per GPU per wave; objects are loaded in waves that fit")
    ap.add_argument("--schema", default="bench/schema/paths.csv")
    ap.add_argument("--meta", action="append", default=[], help="k=v fixed columns")
    ap.add_argument("--out")
    ap.add_argument("--consume", choices=["kmer"], help="workload consumer run on each verified object (R4: kmer)")
    ap.add_argument("--consume-out", help="JSON lines, one per consumed object (default: --out with .consume.jsonl)")
    ap.add_argument("--bai-dir", help="kmer: directory of <basename>.bai files (parallel record walk)")
    a = ap.parse_args()

    # KvikIO reads its configuration at import time.
    if a.compat != "auto":
        os.environ["KVIKIO_COMPAT_MODE"] = "ON" if a.compat == "on" else "OFF"
    if a.threads:
        os.environ["KVIKIO_NTHREADS"] = str(a.threads)
    if a.task_size_mib:
        os.environ["KVIKIO_TASK_SIZE"] = str(a.task_size_mib << 20)

    import cupy as cp
    import adit  # adit-py: the GPU oracle and counters
    from concurrent.futures import ThreadPoolExecutor

    devices = [int(d) for d in a.devices.split(",") if d.strip()] or [a.device]
    cp.cuda.Device(devices[0]).use()
    gpus = {d: adit.Gpu(d) for d in devices}
    objs = load_lines(a.plan or a.manifest)
    cols = schema(a.schema)

    if a.mode == "remotefile":
        import kvikio

        def read(o, buf):
            # KvikIO's own presigned-URL endpoint; pass the size so it does not probe the object
            # with a request the GET-only signature does not cover (403).
            with kvikio.RemoteFile.open_s3_presigned_url(o["url"], nbytes=o["size"]) as f:
                return f.read(buf)
    elif a.mode == "cufile":
        import kvikio

        def read(o, buf):
            with kvikio.CuFile(os.path.join(a.dir, o["key"]), "r") as f:
                return f.read(buf)
    elif a.mode == "nixlobj":
        import threading
        # The wheel's NIXL falls back to its build prefix's plugin directory (/opt/nvidia/nvda_nixl), which
        # is also where adit's source-built NIXL lives, without the OBJ plugin: point it at the wheel's own.
        import importlib.util
        for mod in ("nixl_cu13", "nixl_cu12"):
            spec = importlib.util.find_spec(mod)
            if spec and spec.origin:
                plug = os.path.join(os.path.dirname(os.path.dirname(spec.origin)), f".{mod}.mesonpy.libs", "plugins")
                if os.path.isdir(plug):
                    os.environ["NIXL_PLUGIN_DIR"] = plug
                    break
        try:  # the published wheel (nixl-cu13) installs its API as nixl_cu13; the `nixl` meta package re-exports it
            from nixl._api import nixl_agent, nixl_agent_config, nixl_thread_sync_t
        except ImportError:
            from nixl_cu13._api import nixl_agent, nixl_agent_config, nixl_thread_sync_t

        chunk = a.obj_chunk_mib << 20
        params = {"region": a.region, "crtMinLimit": str(a.obj_crt_min), "throughput_target_gbps": str(a.obj_gbps)}
        agents, obj_ids, lock, tls = {}, {}, threading.Lock(), threading.local()

        def agent_for(bucket):
            # One agent per bucket: the OBJ backend is configured with one bucket, and an agent
            # holds one backend instance per type. Thread sync STRICT: reads come from many threads.
            with lock:
                if bucket not in agents:
                    ag = nixl_agent(f"gpuload-F-{len(agents)}",
                                    nixl_agent_config(backends=[], sync_mode=nixl_thread_sync_t.NIXL_THREAD_SYNC_STRICT))
                    ag.create_backend("OBJ", dict(params, bucket=bucket))
                    agents[bucket] = ag
                return agents[bucket]

        def slot_for(ag):
            # One pinned staging slot per (thread, agent), registered with NIXL once.
            slots = getattr(tls, "slots", None)
            if slots is None:
                slots = tls.slots = {}
            if ag.name not in slots:
                mem = cp.cuda.alloc_pinned_memory(chunk)
                ag.register_memory([(mem.ptr, chunk, 0, "")], "DRAM", backends=["OBJ"])
                slots[ag.name] = mem
            return slots[ag.name].ptr

        def obj_id(ag, o):
            # The OBJ backend maps a registration's devId to its object key (metaInfo).
            with lock:
                k = (ag.name, o["key"])
                if k not in obj_ids:
                    obj_ids[k] = len(obj_ids) + 1
                    ag.register_memory([(0, o["size"], obj_ids[k], o["key"])], "OBJ", backends=["OBJ"])
                return obj_ids[k]

        def read(o, buf):
            ag = agent_for(o["bucket"])
            slot, oid, done = slot_for(ag), obj_id(ag, o), 0
            while done < o["size"]:
                n = min(chunk, o["size"] - done)
                h = ag.initialize_xfer("READ", ag.get_xfer_descs([(slot, n, 0)], "DRAM"),
                                       ag.get_xfer_descs([(done, n, oid)], "OBJ"), ag.name, backends=["OBJ"])
                st = ag.transfer(h)
                while st == "PROC":
                    time.sleep(0.0002)
                    st = ag.check_xfer_state(h)
                ag.release_xfer_handle(h)
                if st != "DONE":
                    return done
                with cp.cuda.Device(buf.device.id):
                    cp.cuda.runtime.memcpy(buf.data.ptr + done, slot, n, cp.cuda.runtime.memcpyHostToDevice)
                done += n
            return done
    else:
        import torch
        from s3torchconnector import S3ReaderConstructor  # noqa: F401  (version check)
        from s3torchconnector._s3client import S3Client

        client = S3Client(region=a.region)

        def read(o, buf):
            r = client.get_object(o["bucket"], o["key"])
            host = torch.frombuffer(bytearray(r.read()), dtype=torch.uint8)
            # Copy host -> the oracle's device buffer directly (no second device allocation).
            torch.as_tensor(buf, device=f"cuda:{buf.device.id}").copy_(host)
            return host.numel()

    consumer = None
    if a.consume:
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "workloads", "R4"))
        from consume import Consumer
        meta = dict(kv.split("=", 1) for kv in a.meta)
        dest = a.consume_out or ((a.out[:-4] if a.out and a.out.endswith(".csv") else (a.out or "gpuload")) + ".consume.jsonl")
        consumer = Consumer(dest, a.bai_dir, {"path": meta.get("path", ""), "workload": meta.get("workload", ""),
                                              "mode": a.mode, "commit": meta.get("commit", "")})

    out = open(a.out, "a", newline="") if a.out else None
    if out and out.tell() == 0:
        out.write(",".join(cols) + "\n")
    print(",".join(cols))
    bad_any = False
    # Pack objects into waves that fit the GPU budget, round-robin over the GPUs; each wave is
    # verified and freed before the next, and only the reads are inside the counter window. A wave
    # entry is (object, device).
    cap = a.buffer_gib << 30
    waves, cur, used, k = [], [], {d: 0 for d in devices}, 0
    for o in objs:
        if o["size"] > cap:
            raise SystemExit(f"{o['key']} ({o['size']} bytes) exceeds --buffer-gib")
        d = devices[k % len(devices)]
        if used[d] + o["size"] > cap:
            waves.append(cur)
            cur, used, k = [], {x: 0 for x in devices}, 0
            d = devices[0]
        cur.append((o, d))
        used[d] += o["size"]
        k += 1
    if cur:
        waves.append(cur)

    # Law-1 instrument (#163): the same core-PMU fills, null rate and DMA-side evidence as adit-get.
    # An adit-py built before it has no law1_note; its rows say so instead of omitting the field.
    law1 = hasattr(adit, "law1_note")
    fill = adit.resolve_fill_events(a.fill_events) if law1 else ""
    null_bps = adit.fill_null_rate(fill, a.fill_null_s) if law1 else None

    def merge(acc, m):
        # A sum is reported only if every wave measured it (a missing wave would undercount).
        for k in ("host_cpu_s", "proc_cpu_s", "host_mem_read_bytes", "host_mem_write_bytes", "efa_rx_bytes",
                  "cpu_dram_fill_bytes", "page_cache_delta_bytes", "wall_s"):
            acc[k] = None if acc.get(k, 0) is None or m.get(k) is None else acc.get(k, 0) + m[k]
        acc["vm_pinned_kb"] = max((v for v in (acc.get("vm_pinned_kb"), m.get("vm_pinned_kb")) if v is not None),
                                  default=None)
        acc["mrs"] = m.get("mrs") or acc.get("mrs")
        acc["perf_note"] = m["perf_note"] or acc.get("perf_note", "")

    def law1_note(m):
        if not law1:
            return "law1: adit-py has no fill events (rebuild adit-py)"
        return adit.law1_note(m["cpu_dram_fill_bytes"], m["wall_s"] or 0.0, null_bps, m["page_cache_delta_bytes"],
                              m["vm_pinned_kb"], m["mrs"])

    for run in range(1, a.runs + 1):
        secs, m, notes, bad = 0.0, {}, [], 0
        for wave in waves:
            bufs = []
            for o, d in wave:
                with cp.cuda.Device(d):
                    bufs.append(cp.zeros(o["size"], dtype=cp.uint8))
            for d in devices:
                cp.cuda.Device(d).synchronize()
            w = adit.Window("", fill) if law1 else adit.Window("")
            t0 = time.monotonic()
            with ThreadPoolExecutor(max_workers=a.concurrency) as ex:
                got = list(ex.map(lambda ob: read(ob[0][0], ob[1]), zip(wave, bufs)))
            for d in devices:
                cp.cuda.Device(d).synchronize()
            secs += time.monotonic() - t0
            merge(m, w.stop())
            for (o, d), b, n in zip(wave, bufs, got):
                if n != o["size"]:
                    notes.append(f"{o['key']}: read {n} of {o['size']}")
                    bad += 1
                    continue
                ok, comp, badparts = adit.check(json.dumps({k: o[k] for k in o if k != "url"}),
                                                gpus[d].sha256_parts(b.data.ptr, o["size"], o["part_size"]))
                if not ok:
                    bad += 1
                    notes.append(f"MISMATCH {o['key']} parts {badparts[:4]}")
                elif consumer:
                    r = consumer(o["key"], o["size"], d, b.data.ptr, run)
                    if r is not None and not r["ok"]:
                        print(f"consume {o['key']}: {r['error']}", file=sys.stderr)
            # Drop every reference (the loop variable `b` too) before freeing, or the next wave
            # (or run) allocates on top of this one.
            b = None
            bufs = None
            got = None
            for d in devices:
                with cp.cuda.Device(d):
                    cp.get_default_memory_pool().free_all_blocks()
        bad_any |= bad > 0
        total = sum(o["size"] for o in objs)
        row = {c: "" for c in cols}
        for kv in a.meta:
            k, v = kv.split("=", 1)
            if k not in row:
                raise SystemExit(f"--meta {k}: not a schema column")
            row[k] = v
        row.update({
            "run": run, "objects": len(objs), "bytes": total, "concurrency": a.concurrency,
            "wall_s": f"{secs:.3f}", "gbps": f"{total * 8 / secs / 1e9:.3f}",
            "host_cpu_s": f"{m['host_cpu_s']:.2f}" if m["host_cpu_s"] is not None else "unavailable",
            "proc_cpu_s": f"{m['proc_cpu_s']:.2f}" if m["proc_cpu_s"] is not None else "unavailable",
            "host_mem_read_bytes": m["host_mem_read_bytes"] if m["host_mem_read_bytes"] is not None else "unavailable",
            "host_mem_write_bytes": m["host_mem_write_bytes"] if m["host_mem_write_bytes"] is not None else "unavailable",
            "efa_rx_bytes": m["efa_rx_bytes"] if m["efa_rx_bytes"] is not None else 0,
            "oracle": "MISMATCH" if bad else "ok",
            "config": (f"obj_chunk_mib={a.obj_chunk_mib};obj_gbps={a.obj_gbps};obj_crt_min={a.obj_crt_min};"
                       if a.mode == "nixlobj" else "") +
                      f"mode={a.mode};compat={a.compat};threads={a.threads or 'default'};"
                      f"task_size_mib={a.task_size_mib or 'default'};concurrency={a.concurrency};waves={len(waves)};"
                      f"devices={' '.join(map(str, devices))}",
            "notes": "; ".join(notes + ([m["perf_note"]] if m["perf_note"] else []) + [law1_note(m)] +
                               ([consumer.note()] if consumer else [])),
        })
        line = ",".join(f'"{v}"' if "," in str(v) else str(v) for v in (row[c] for c in cols))
        print(line)
        if out:
            out.write(line + "\n")
            out.flush()
    sys.exit(1 if bad_any else 0)


if __name__ == "__main__":
    main()
