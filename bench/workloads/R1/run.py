#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""R1: model weight load into vLLM (Qwen2.5-72B-Instruct at TP=8 for R1a), one path per process.

Each run times `LLM(...)` construction to the first generated token. It then reads the weight
checksums back from every rank (collective_rpc("compute_weight_checksums"); the oracle, compared
with --ref, a checksums file from a reference load). It writes one row in bench/schema/paths.csv
order, plus a JSON sidecar with the per-rank checksums and the loader's stats.

    python3 bench/workloads/R1/run.py --path E --cfg /opt/r1/qwen72b-cfg --plan plan.jsonl \\
        --proxies http://10.0.0.5:8480,... [--slice rows] --out r1.csv [--ref ref-checksums.json]
    python3 bench/workloads/R1/run.py --path B --cfg DIR --weights s3://bucket/prefix [--runai-concurrency 16] ...
    python3 bench/workloads/R1/run.py --path A --cfg DIR_WITH_WEIGHTS [--load-format instanttensor] ...

--check logprobs runs the behavioural check instead: VLLM_BATCH_INVARIANT=1, fixed prompts, greedy,
64 tokens with logprobs. It is a separate run from the timed one, because batch invariance changes
kernels and turns off torch.compile on Hopper.
"""
import argparse
import csv
import hashlib
import json
import os
import resource
import sys
import time

PROMPTS = ["The three laws of thermodynamics are", "In 1000 Genomes data, a BAM file stores",
           "Write a haiku about moving bytes into GPU memory:"]


def load_stats(log, marker):
    """vLLM's per-rank 'Model loading took ... seconds' and the adit loader's per-rank JSON, after marker."""
    import re
    try:
        text = open(log, errors="replace").read()
    except OSError:
        return {}
    i = text.rfind(marker)
    text = text[i:] if i >= 0 else ""
    out = {}
    loads = [float(x) for x in re.findall(r"Model loading took [0-9.]+ GiB memory and ([0-9.]+) seconds", text)]
    if loads:
        out.update(weights_load_s=max(loads), ranks=len(loads))
    ranks = []
    for l in re.findall(r"adit-loader (\{.*\})", text):
        try:
            ranks.append(json.loads(l))
        except ValueError:
            pass
    if ranks:
        out.update(bytes_fetched=sum(r.get("bytes_fetched", 0) for r in ranks),
                   s3_requests=sum(r.get("s3_requests", 0) for r in ranks),
                   loader_load_s=(min(r.get("load_s", 0) for r in ranks), max(r.get("load_s", 0) for r in ranks)),
                   loader_ranks=len(ranks))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--path", required=True, help="path letter for the row (A B C D E F)")
    ap.add_argument("--cfg", required=True, help="local dir with config.json and tokenizer (and the weights for A/C/D)")
    ap.add_argument("--weights", help="s3://… weights location (path B: runai_streamer)")
    ap.add_argument("--load-format", help="vLLM load format (default by path: E adit, B runai_streamer, else safetensors)")
    ap.add_argument("--plan", help="path E: presigned plan JSONL of the shards")
    ap.add_argument("--proxies", help="path E: comma-separated proxy URLs")
    ap.add_argument("--slice", default="whole", choices=["whole", "rows"])
    ap.add_argument("--inflight", type=int, default=32)
    ap.add_argument("--runai-concurrency", type=int, default=16)
    ap.add_argument("--tp", type=int, default=8)
    ap.add_argument("--check", choices=["none", "logprobs"], default="none")
    ap.add_argument("--ref", help="reference checksums JSON (from a safetensors load) for the oracle")
    ap.add_argument("--workload", default="R1a")
    ap.add_argument("--fill-events", default="auto",
                    help="law 1 (#163): core-PMU DRAM-fill events (auto: by CPU vendor; empty disables)")
    ap.add_argument("--fill-null-s", type=float, default=5.0, help="seconds of null window before the load (0 skips)")
    ap.add_argument("--meta", action="append", default=[], help="k=v fixed columns")
    ap.add_argument("--schema", default="bench/schema/paths.csv")
    ap.add_argument("--out", required=True)
    ap.add_argument("--manifest", help="checkpoint manifest JSONL (sizes): the row's bytes, and the amplification base")
    ap.add_argument("--log", help="file this run's combined stdout/stderr is appended to: vLLM's per-rank load time and "
                    "the adit loader's per-rank stats are read back from it")
    a = ap.parse_args()
    if a.check == "logprobs":
        os.environ["VLLM_BATCH_INVARIANT"] = "1"

    from vllm import LLM, SamplingParams

    fmt = a.load_format or {"E": "adit", "B": "runai_streamer"}.get(a.path, "safetensors")
    kw = dict(model=a.cfg, tensor_parallel_size=a.tp, load_format=fmt, enable_prefix_caching=False)
    extra = {}
    if fmt == "adit":
        extra = {"plan": a.plan, "proxies": a.proxies.split(","), "slice": a.slice, "inflight": a.inflight}
    elif fmt.startswith("runai_streamer"):
        extra = {"distributed": True, "concurrency": a.runai_concurrency}
        kw["model_weights"] = a.weights
    if extra:
        kw["model_loader_extra_config"] = extra

    import adit  # host-wide counters (the same Window the other runners use): vLLM's workers are separate processes
    # Law 1 (#163): host-wide core-PMU fills with a null rate, as gpuload and adit-get report them.
    law1 = hasattr(adit, "law1_note")
    fill = adit.resolve_fill_events(a.fill_events) if law1 else ""
    null_bps = adit.fill_null_rate(fill, a.fill_null_s) if law1 else None
    marker = f"R1RUN-START {os.getpid()} {time.time():.6f}"
    print(marker, flush=True)  # --log: everything after the last marker belongs to this run
    win = adit.Window("", fill) if law1 else adit.Window("")
    r0, t0 = resource.getrusage(resource.RUSAGE_SELF), time.monotonic()
    llm = LLM(**kw)
    t_init = time.monotonic() - t0
    out = llm.generate([PROMPTS[0]], SamplingParams(temperature=0.0, max_tokens=1))
    t_first = time.monotonic() - t0
    r1 = resource.getrusage(resource.RUSAGE_SELF)
    m = win.stop()
    side = {"path": a.path, "load_format": fmt, "extra": extra, "init_s": round(t_init, 3), "first_token_s": round(t_first, 3),
            "first_token": out[0].outputs[0].text}

    sums = llm.collective_rpc("compute_weight_checksums")
    side["checksums"] = sums
    # Without --ref this load is the reference: it defines the checksums later rows are held to.
    oracle = "n/a"
    if a.ref:
        ref = json.load(open(a.ref))["checksums"]
        oracle = "ok" if json.dumps(ref, sort_keys=True) == json.dumps(sums, sort_keys=True) else "MISMATCH"
    if a.check == "logprobs":
        g = llm.generate(PROMPTS, SamplingParams(temperature=0.0, max_tokens=64, logprobs=20))
        side["logprobs"] = [[{str(t): lp.logprob for t, lp in step.items()} for step in o.outputs[0].logprobs] for o in g]
        side["tokens"] = [list(o.outputs[0].token_ids) for o in g]
        side["logprobs_sha256"] = hashlib.sha256(json.dumps(side["logprobs"], sort_keys=True).encode()).hexdigest()

    with open(a.out + ".json", "a") as f:
        f.write(json.dumps(side) + "\n")
    cols = [c for c in open(a.schema).read().splitlines() if c and not c.startswith("#")][0].split(",")
    row = {c: "" for c in cols}
    for kv in a.meta:
        k, v = kv.split("=", 1)
        row[k] = v
    if not row.get("commit"):
        # Same source as bench/paths/lib/common.sh: S3-staged trees carry no .git.
        try:
            row["commit"] = next(l.split("=", 1)[1].strip() for l in open("/var/lib/adit/versions") if l.startswith("adit="))
        except (OSError, StopIteration):
            pass
    ckpt = sum(json.loads(l)["size"] for l in open(a.manifest) if l.strip()) if a.manifest else None
    load = load_stats(a.log, marker) if a.log else {}
    efa = m["efa_rx_bytes"] if m["efa_rx_bytes"] is not None else 0
    # VmPin and MRs are per process, and vLLM's workers are other processes: the driver's would read
    # as zero pinning, so they are left unmeasured here. Fills and the page cache are host-wide.
    law1_note = (adit.law1_note(m["cpu_dram_fill_bytes"], m["wall_s"], null_bps, m["page_cache_delta_bytes"], None, None)
                 + " (fills host-wide over load to first token, startup included)"
                 if law1 else "law1: adit-py has no fill events (rebuild adit-py)")
    timing = []
    if "weights_load_s" in load:
        timing.append(f"weights_load_s={load['weights_load_s']:.3f} (vLLM 'Model loading took', max over {load['ranks']} ranks)")
        timing.append(f"startup_s={t_first - load['weights_load_s']:.3f} (first token minus weight load: startup, compile, first token)")
    elif a.log:
        timing.append("weights_load_s=unavailable (no 'Model loading took' line after this run's marker)")
    if "loader_load_s" in load:
        timing.append(f"loader_load_s={load['loader_load_s'][0]:.3f}-{load['loader_load_s'][1]:.3f} over {load['loader_ranks']} ranks")
    if ckpt and efa:
        timing.append(f"amplification={efa / ckpt:.2f}x (efa_rx_bytes / checkpoint bytes)")
    row.update({"bytes": ckpt if ckpt else "",
                "s3_bytes": load.get("bytes_fetched", ""), "s3_requests": load.get("s3_requests", "")})
    row.update({"path": a.path, "workload": a.workload, "run": 1, "wall_s": f"{t_first:.3f}",
                "host_cpu_s": f"{m['host_cpu_s']:.2f}" if m["host_cpu_s"] is not None else "unavailable",
                "proc_cpu_s": f"{(r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime):.2f}",
                "host_mem_read_bytes": m["host_mem_read_bytes"] if m["host_mem_read_bytes"] is not None else "unavailable",
                "host_mem_write_bytes": m["host_mem_write_bytes"] if m["host_mem_write_bytes"] is not None else "unavailable",
                "efa_rx_bytes": m["efa_rx_bytes"] if m["efa_rx_bytes"] is not None else 0,
                "oracle": oracle if a.check == "none" else f"{oracle};logprobs={side['logprobs_sha256'][:16]}",
                "config": f"load_format={fmt};tp={a.tp};" + ";".join(f"{k}={v}" for k, v in extra.items() if k != "proxies"),
                "notes": ("reference load (no --ref): defines the per-tensor checksums; " if not a.ref else "") + f"init_s={t_init:.3f}; first_token_s={t_first:.3f}; " + "".join(t + "; " for t in timing) + "host_cpu_s is host-wide over load to first token (includes vLLM workers, startup and compile); proc_cpu_s is the driver only; " + law1_note})
    new = not os.path.exists(a.out)
    with open(a.out, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, lineterminator="\n")
        if new:
            w.writeheader()
        w.writerow(row)
    print(json.dumps({k: side[k] for k in ("path", "load_format", "init_s", "first_token_s")} | {"oracle": oracle}))
    return 0 if oracle in ("ok", "n/a") else 1


if __name__ == "__main__":
    sys.exit(main())
