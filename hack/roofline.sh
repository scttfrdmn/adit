#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# EFA roofline (#155): the client's write-only ingest ceiling. Every proxy k writes MIB from its
# registered host DRAM into GPU k on the client at once, with the NIXL-only probes, so no S3, HTTP
# or adit-proxy is involved. All initiators start at the same wall-clock instant. The rate is read
# on the client: a sampler sums every EFA device's rdma_write_recv_bytes every ~50 ms, and the
# roofline is the peak over a 0.5 s window. Per-pair agent setup varies by a second or more, so a
# wall-clock span would mostly measure that. Per-device deltas show which rails carried the bytes.
#
#   ADIT_SPAWN=... bash hack/roofline.sh <client-box> <client-ip> <proxy-box>... [MIB=32768 INFL=64 RUNS=3]
#
# adit-proxy must be stopped on the proxies (the probes use the EFA devices themselves; health.sh does
# the same). Writes bench/runs/roofline-<utc>/roofline.csv plus raw per-pair lines.
set +e
set -uo pipefail
echo "opts=$-"
CLIENT=$1 CIP=$2; shift 2; PROXIES=("$@")
MIB=${MIB:-32768} INFL=${INFL:-64} RUNS=${RUNS:-3}
SPAWN=${ADIT_SPAWN:-spawn}
OUT=${OUT:-bench/runs/roofline-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$OUT"
on() { local box=$1; shift; timeout 900 "$SPAWN" connect "$box" --user ubuntu -- "$*" 2>&1 | grep -v -E 'newer version|releases/tag|^$|Looking up|Found instance|Connecting|Permanently|SSM|private only|Running on'; }
crx='for d in /sys/class/infiniband/*; do echo $(basename $d) $(cat $d/ports/1/hw_counters/rdma_write_recv_bytes); done'
N=${#PROXIES[@]}
echo "run,pairs,mib_per_pair,inflight,total_bytes,span_s,gbps_span,peak_gbps_0.5s,min_pair_gbps,max_pair_gbps,failed,client_rails_used" >"$OUT/roofline.csv"
for p in "${PROXIES[@]}"; do on "$p" "pkill -x adit-proxy; true" >/dev/null & done; wait
for run in $(seq 1 "$RUNS"); do
    on "$CLIENT" "pkill -f 'adit-nixl-probe-targe[t]'; true" >/dev/null
    on "$CLIENT" "for k in \$(seq 0 $((N - 1))); do bgrun -o /tmp/rl-t\$k.out adit-nixl-probe-target --mib $MIB --device \$k --listen 0.0.0.0:\$((8481 + k)) --agent-name rl-\$k-$run --timeout-s 600 >/dev/null; done; sleep 10; $crx" >"$OUT/client-ctr0-$run.txt"
    # pkill in its own call: a command line that also starts the sampler would match its own shell.
    on "$CLIENT" "pkill -f '[r]l-sample.sh'; true" >/dev/null
    on "$CLIENT" "printf '%s\n' 'while :; do t=\$(date +%s.%N); s=0; for d in /sys/class/infiniband/*; do s=\$((s + \$(cat \$d/ports/1/hw_counters/rdma_write_recv_bytes))); done; echo \$t \$s; sleep 0.05; done' >/tmp/rl-sample.sh; bgrun -o /tmp/rl-sample-$run.txt bash /tmp/rl-sample.sh" >/dev/null
    t0=$(( $(date +%s) + 25 ))  # a common start a little ahead of the slowest spawn connect
    for k in "${!PROXIES[@]}"; do
        on "${PROXIES[$k]}" "sleep \$(( $t0 - \$(date +%s) )); s=\$(date +%s.%N); adit-nixl-probe-init --target $CIP:$((8481 + k)) --mib $MIB --chunk-mib 8 --concurrency $INFL --agent-name rl-init-$k-$run 2>&1 | grep -E '^(INIT|TARGET)' | tr '\n' ' '; echo \" start=\$s end=\$(date +%s.%N)\"" >"$OUT/pair-$k-$run.txt" &
    done
    wait
    sleep 5
    on "$CLIENT" "$crx" >"$OUT/client-ctr1-$run.txt"
    on "$CLIENT" "pkill -f '[r]l-sample.sh'; true" >/dev/null
    on "$CLIENT" "cat /tmp/rl-sample-$run.txt" >"$OUT/client-sample-$run.txt"
    python3 - "$OUT" "$run" "$N" "$MIB" "$INFL" <<'PY' | tee -a "$OUT/roofline.csv"
import re, sys
out, run, n, mib, infl = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
st, en, g, failed = [], [], [], 0
for k in range(n):
    t = open(f"{out}/pair-{k}-{run}.txt").read()
    m = re.search(r"start=([\d.]+) end=([\d.]+)", t)
    if not m: failed += 1; continue
    st.append(float(m[1])); en.append(float(m[2]))
    gb = re.search(r"gbps=([\d.]+)", t); g.append(float(gb[1]) if gb else 0.0)
    if "failed=0" not in t or "TARGET PASS" not in t: failed += 1
def ctr(f): return {l.split()[0]: int(l.split()[1]) for l in open(f) if len(l.split()) == 2 and l.split()[1].isdigit()}
a, b = ctr(f"{out}/client-ctr0-{run}.txt"), ctr(f"{out}/client-ctr1-{run}.txt")
used = sum(1 for d in b if b[d] > a.get(d, 0))
smp = [tuple(map(float, l.split())) for l in open(f"{out}/client-sample-{run}.txt") if len(l.split()) == 2]
peak = 0.0
for i in range(len(smp)):
    for j in range(i + 1, len(smp)):
        if smp[j][0] - smp[i][0] >= 0.5:
            peak = max(peak, (smp[j][1] - smp[i][1]) * 8 / (smp[j][0] - smp[i][0]) / 1e9)
            break
total = n * mib * (1 << 20)
span = max(en) - min(st) if st else 0
print(f"{run},{n},{mib},{infl},{total},{span:.3f},{(total * 8 / span / 1e9) if span else 0:.2f},{peak:.2f},{min(g) if g else 0:.2f},{max(g) if g else 0:.2f},{failed},{used}/{len(b)}")
PY
done
echo "done: $OUT"
