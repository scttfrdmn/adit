#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Path F: NIXL's OBJ (S3) plugin on the GPU host (#121). gpuload.py --mode nixlobj reads each
# manifest object through NIXL's S3 CRT engine into a pinned, NIXL-registered host buffer, then
# copies it to the GPU, and checks it on the GPU by the same oracle as every other path. On AWS the
# OBJ engines take DRAM only (VRAM needs cuObject), so this path uses the GPU host's ENA, CPU and
# memory. Its credentials are the instance role's (the OBJ backend signs requests itself).
#
# Path knobs (swept before measuring, law 3):
#   OBJ_GBPS       OBJ backend throughput_target_gbps to sweep (default "100 200"): sizes the CRT's
#                  connection count; the client ENA (200 Gb/s on p5en) is the ceiling
#   CHUNK_MIB      bytes per NIXL read / pinned slot, swept (default "64 256")
#   CONCURRENCY    objects in flight, swept (default "8 32")
#   PY             Python with the path tools, adit-py and the nixl-cu13 wheel (default /opt/adit-venv/bin/python)
#
# NIXL comes from the published nixl-cu13 wheel (in the path-tools wheelhouse), which bundles the
# OBJ plugin and the AWS SDK; it is separate from the source-built NIXL that adit itself links. The
# manifest needs `bucket` and `key` (no presigned url).
P=F
source "$(dirname "$0")/../lib/common.sh"
PLAN=${PLAN:?manifest JSONL (bucket, key, size, part_size, composite)}
OBJ_GBPS=${OBJ_GBPS:-100 200}
CHUNK_MIB=${CHUNK_MIB:-64 256}
CONCURRENCY=${CONCURRENCY:-8 32}
PY=${PY:-/opt/adit-venv/bin/python}
$PY -c 'import nixl_cu13._api' 2>/dev/null || $PY -c 'import nixl._api' 2>/dev/null ||
    { log "FAILED: no NIXL Python API in $PY (the nixl-cu13 wheel; hack/install.sh pathtools)"; exit 1; }
for g in $OBJ_GBPS; do for c in $CHUNK_MIB; do for n in $CONCURRENCY; do
    cold
    $PY bench/paths/lib/gpuload.py --mode nixlobj --manifest "$PLAN" --obj-gbps "$g" --obj-chunk-mib "$c" \
        --concurrency "$n" --devices "$DEVICES" --region "$REGION" --runs "$RUNS" "${META[@]}" "${CONSUME_ARGS[@]}" --out "$OUT" | tail -n +2
    rc=${PIPESTATUS[0]}
    [[ $rc == 0 ]] || { log "FAILED: gpuload nixlobj exit $rc (gbps=$g chunk=$c concurrency=$n)"; exit 1; }
done; done; done
log "done: $OUT"
