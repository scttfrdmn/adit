#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""R4's consumer pass for path E (#24, #163). adit-get measures E's throughput; this delivers each
BAM through the same adit client library (adit-py's `Client`, over the same proxies) into a GPU
buffer, checks it with the GPU SHA-256 oracle, and hands it to the k-mer spectrum (consume.py), so
compare.py can check E's spectra against every other path's.

Objects go round-robin over `--devices`, one at a time per device (this pass is a workload check,
not a throughput number), each fetched as `--range-mib` ranges with `--concurrency` in flight.

    python3 bench/workloads/R4/adit_consume.py --plan plan.jsonl --proxies http://p0:8480,... \
        --devices 0,1 --out bench/runs/E-R4.consume.jsonl [--bai-dir DIR] [--meta commit=...]
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--plan", required=True, help="manifest JSONL with presigned `url`")
    ap.add_argument("--proxies", required=True, help="comma-separated proxy base URLs")
    ap.add_argument("--devices", default="0")
    ap.add_argument("--out", required=True, help="consumer JSON lines")
    ap.add_argument("--bai-dir")
    ap.add_argument("--range-mib", type=int, default=64)
    ap.add_argument("--concurrency", type=int, default=32)
    ap.add_argument("--chunk-mib", type=int, default=8)
    ap.add_argument("--meta", action="append", default=[], help="k=v recorded with each spectrum")
    a = ap.parse_args()

    import cupy as cp
    import adit
    from consume import Consumer

    objs = [json.loads(l) for l in open(a.plan) if l.strip()]
    devices = [int(d) for d in a.devices.split(",") if d.strip()]
    meta = dict(kv.split("=", 1) for kv in a.meta)
    consumer = Consumer(a.out, a.bai_dir, dict({"path": "E", "workload": "R4", "mode": "adit-py"}, **meta))
    size = max(o["size"] for o in objs)
    bufs, clients, gpus = {}, {}, {}
    for d in devices:
        with cp.cuda.Device(d):
            bufs[d] = cp.zeros(size, dtype=cp.uint8)
        # Client refuses to construct on a NIXL stub build, so no stub produces a spectrum.
        clients[d] = adit.Client(f"r4-consume-{d}-{os.getpid()}", a.proxies.split(","), bufs[d].data.ptr, size,
                                 device=d, chunk=a.chunk_mib << 20)
        gpus[d] = adit.Gpu(d)
    bad = 0
    step = a.range_mib << 20
    for i, o in enumerate(objs):
        d = devices[i % len(devices)]
        if o["key"] in consumer.done:
            continue
        path = f"{o['bucket']}/{o['key']}"
        reqs = [(path, o["url"], s, min(s + step, o["size"]), s) for s in range(0, o["size"], step)]
        with cp.cuda.Device(d):
            bufs[d][: o["size"]].fill(0)
            cp.cuda.Device(d).synchronize()
        try:
            got = clients[d].get_many(reqs, a.concurrency)
        except Exception as e:
            print(f"{o['key']}: get failed: {e}", file=sys.stderr)
            bad += 1
            continue
        n = sum(b for b, _ in got)
        ok, _, badparts = adit.check(json.dumps({k: o[k] for k in o if k != "url"}),
                                     gpus[d].sha256_parts(bufs[d].data.ptr, o["size"], o["part_size"]))
        if n != o["size"] or not ok:
            print(f"{o['key']}: oracle {'MISMATCH parts ' + str(badparts[:4]) if not ok else 'ok'}, {n} of {o['size']} bytes",
                  file=sys.stderr)
            bad += 1
            continue
        r = consumer(o["key"], o["size"], d, bufs[d].data.ptr, 1)
        print(json.dumps({k: r[k] for k in ("key", "ok", "records", "kmers", "bins_sha256", "secs", "error") if k in r})
              if r else f"{o['key']}: already consumed")
    print(consumer.note(), file=sys.stderr)
    return 1 if bad or consumer.failed else 0


if __name__ == "__main__":
    sys.exit(main())
