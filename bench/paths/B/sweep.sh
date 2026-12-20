#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Path B tuning grid on the GPU client (law 3: tuned before measured): KvikIO RemoteFile over
# presigned URLs into DEVICES, threads x task size x objects in flight, one cold read each, every
# row in OUT with its configuration. The best row's configuration is then used for H-ceiling.
#
#   PLAN=... DEVICES=0,...,7 THREADS="64 256 512" TASK_MIB="16 32" CONC="16 32 64" bash bench/paths/B/sweep.sh T2-64
#
# The example values are the defaults (18 points). They bracket every best cell measured so far:
# 512/16/32 (103.8 Gb/s on p5en, #54), 256/32/16 (93.5) and 64/16/16 (31.7 on p5e, #137). The
# block's p5e grid omitted the first, so B wasn't at its best known configuration there. At the end the
# best row is printed, with a warning for any axis where it sits on the grid's edge: widen that axis
# and rerun before the best cell is used (law 3). DEVICES defaults to 0, BUF_GIB (per GPU) to 64.
P=B
source "$(dirname "$0")/../lib/common.sh"
PLAN=${PLAN:?plan JSONL with presigned urls}
DEVICES=${DEVICES:-0}
BUF_GIB=${BUF_GIB:-64}
PY=${PY:-/opt/adit-venv/bin/python}
THREADS=${THREADS:-64 256 512} TASK_MIB=${TASK_MIB:-16 32} CONC=${CONC:-16 32 64}
for th in $THREADS; do
    for ts in $TASK_MIB; do
        for cc in $CONC; do
            cold
            line=$($PY bench/paths/lib/gpuload.py --mode remotefile --plan "$PLAN" --threads "$th" --task-size-mib "$ts" \
                --concurrency "$cc" --devices "$DEVICES" --buffer-gib "$BUF_GIB" --region "$REGION" --runs 1 \
                "${META[@]}" --out "$OUT" 2>&1 | tail -1)
            echo "threads=$th task_mib=$ts conc=$cc: $(cut -d, -f13-15,23 <<<"$line")"
        done
    done
done
# Best row and grid-edge check (on the rows this sweep wrote: gpuload's config holds threads, task
# size and concurrency).
python3 - "$OUT" "$THREADS" "$TASK_MIB" "$CONC" <<'EOF'
import csv, sys
out, axes = sys.argv[1], [sorted(map(int, a.split())) for a in sys.argv[2:5]]
rows = [r for r in csv.DictReader(l for l in open(out) if not l.startswith("#")) if r.get("path") == "B" and r.get("oracle") == "ok"]
if not rows:
    sys.exit(print("sweep: no ok rows"))
best = max(rows, key=lambda r: float(r["gbps"]))
cfg = dict(kv.split("=", 1) for kv in best["config"].split(";") if "=" in kv)
pt = [int(cfg.get(k, 0)) for k in ("threads", "task_size_mib", "concurrency")]
print(f"sweep best: {best['gbps']} Gb/s at threads={pt[0]} task_mib={pt[1]} conc={pt[2]} ({best['host_cpu_s']} CPU-s)")
for name, v, ax in zip(("THREADS", "TASK_MIB", "CONC"), pt, axes):
    if len(ax) > 1 and v in (ax[0], ax[-1]):
        print(f"sweep WARNING: best {name}={v} is on the grid edge {ax}; widen {name} before using this cell")
EOF
log "done: $OUT"
