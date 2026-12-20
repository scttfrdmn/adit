#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# EFA roofline (#155): the client's write-only ingest ceiling. Every proxy k writes MIB from its
# registered host DRAM into GPU k on the client at once, with the NIXL-only probes, so no S3, HTTP
# or adit-proxy is involved. All initiators start at the same wall-clock instant. The rate is read
# on the client: a sampler sums every EFA device's rdma_write_recv_bytes every ~50 ms (one pread per
# device; forking a cat per device per sample stretched the period to ~133 ms), and the roofline is
# the peak over a 0.5 s window. The client summarises its own samples: SSM RunCommand returns at most
# about 24,000 characters, which cut the first run's sample files at 666 lines (#155). Set RAW_S3 to an
# s3:// prefix to keep the raw samples. Per-pair agent setup (connect, metadata, registering MIB of
# DRAM) varies by a second or more, so every initiator gets the same `--start-at` instant, LEAD_S
# seconds after launch, and posts its first write only then; the span is taken from the probes' own
# start_wall/end_wall, from the first write posted to the last completed. A pair whose setup ran past
# the barrier reports late_s > 0 (column max_late_s) and its writes did not fully overlap. START_AT=0
# drops the flag for probe binaries built before it and falls back to the shell's wall clock, which
# includes setup. Per-device deltas show which rails carried the bytes.
#
#   ADIT_SPAWN=... bash hack/roofline.sh <client-box> <client-ip> <proxy-box>... [MIB=32768 INFL=64 RUNS=3 LEAD_S=60]
#
# adit-proxy must be stopped on the proxies (the probes use the EFA devices themselves; health.sh does
# the same). Writes bench/runs/roofline-<utc>/roofline.csv plus raw per-pair lines.
set +e
set -uo pipefail
echo "opts=$-"
CLIENT=$1 CIP=$2; shift 2; PROXIES=("$@")
MIB=${MIB:-32768} INFL=${INFL:-64} RUNS=${RUNS:-3} LEAD_S=${LEAD_S:-60} START_AT=${START_AT:-1}
SPAWN=${ADIT_SPAWN:-spawn} RAW_S3=${RAW_S3-}
OUT=${OUT:-bench/runs/roofline-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$OUT"
on() { local box=$1; shift; timeout 900 "$SPAWN" connect "$box" --user ubuntu -- "$*" 2>&1 | grep -v -E 'newer version|releases/tag|^$|Looking up|Found instance|Connecting|Permanently|SSM|private only|Running on'; }
SAMPLER_B64=aW1wb3J0IGdsb2IsIG9zLCBzeXMsIHRpbWUKZmRzID0gW29zLm9wZW4ocCwgb3MuT19SRE9OTFkpIGZvciBwIGluIHNvcnRlZChnbG9iLmdsb2IoIi9zeXMvY2xhc3MvaW5maW5pYmFuZC8qL3BvcnRzLzEvaHdfY291bnRlcnMvcmRtYV93cml0ZV9yZWN2X2J5dGVzIikpXQpvdXQgPSBvcGVuKHN5cy5hcmd2WzFdLCAidyIsIGJ1ZmZlcmluZz0xKQp3aGlsZSBUcnVlOgogICAgdCA9IHRpbWUudGltZSgpCiAgICBvdXQud3JpdGUoZiJ7dDouNmZ9IHtzdW0oaW50KG9zLnByZWFkKGYsIDY0LCAwKSkgZm9yIGYgaW4gZmRzKX1cbiIpCiAgICB0aW1lLnNsZWVwKG1heCgwLjAsIDAuMDUgLSAodGltZS50aW1lKCkgLSB0KSkpCg==
SUMMARY_B64=aW1wb3J0IHN5cwpzID0gW3R1cGxlKG1hcChmbG9hdCwgbC5zcGxpdCgpKSkgZm9yIGwgaW4gb3BlbihzeXMuYXJndlsxXSkgaWYgbGVuKGwuc3BsaXQoKSkgPT0gMl0KY2ggPSBbaSBmb3IgaSBpbiByYW5nZSgxLCBsZW4ocykpIGlmIHNbaV1bMV0gIT0gc1tpIC0gMV1bMV1dCmRlZiBwZWFrKHcpOgogICAgcCwgaiA9IDAuMCwgMAogICAgZm9yIGkgaW4gcmFuZ2UobGVuKHMpKToKICAgICAgICB3aGlsZSBqIDwgbGVuKHMpIGFuZCBzW2pdWzBdIC0gc1tpXVswXSA8IHc6IGogKz0gMQogICAgICAgIGlmIGogPCBsZW4ocyk6IHAgPSBtYXgocCwgKHNbal1bMV0gLSBzW2ldWzFdKSAqIDggLyAoc1tqXVswXSAtIHNbaV1bMF0pIC8gMWU5KQogICAgcmV0dXJuIHAKZHQgPSBzb3J0ZWQoc1tpXVswXSAtIHNbaSAtIDFdWzBdIGZvciBpIGluIHJhbmdlKDEsIGxlbihzKSkpIG9yIFswLjBdCmFjdCA9IHNbY2hbLTFdXVswXSAtIHNbY2hbMF0gLSAxXVswXSBpZiBjaCBlbHNlIDAuMApwcmludChmIlNVTU1BUlkgbj17bGVuKHMpfSBkdF9tZWRfbXM9e2R0W2xlbihkdCkgLy8gMl0gKiAxZTM6LjBmfSBieXRlcz17aW50KHNbLTFdWzFdIC0gc1swXVsxXSkgaWYgcyBlbHNlIDB9IGFjdGl2ZV9zPXthY3Q6LjNmfSBwZWFrMDU9e3BlYWsoMC41KTouMmZ9IHBlYWsxPXtwZWFrKDEuMCk6LjJmfSBwZWFrMj17cGVhaygyLjApOi4yZn0iKQo=
crx='for d in /sys/class/infiniband/*; do echo $(basename $d) $(cat $d/ports/1/hw_counters/rdma_write_recv_bytes); done'
N=${#PROXIES[@]}
echo "run,pairs,mib_per_pair,inflight,total_bytes,span_s,gbps_span,peak_gbps_0.5s,peak_gbps_1s,active_s,client_bytes,sample_ms,min_pair_gbps,max_pair_gbps,failed,client_rails_used,span_source,max_late_s" >"$OUT/roofline.csv"
for p in "${PROXIES[@]}"; do on "$p" "pkill -x adit-proxy; true" >/dev/null & done; wait
for run in $(seq 1 "$RUNS"); do
    on "$CLIENT" "pkill -f 'adit-nixl-probe-targe[t]'; true" >/dev/null
    on "$CLIENT" "for k in \$(seq 0 $((N - 1))); do bgrun -o /tmp/rl-t\$k.out adit-nixl-probe-target --mib $MIB --device \$k --listen 0.0.0.0:\$((8481 + k)) --agent-name rl-\$k-$run --timeout-s 600 >/dev/null; done; sleep 10; $crx" >"$OUT/client-ctr0-$run.txt"
    # pkill in its own call: a command line that also starts the sampler would match its own shell.
    on "$CLIENT" "pkill -f '[r]l-sample.py'; true" >/dev/null
    on "$CLIENT" "echo $SAMPLER_B64 | base64 -d >/tmp/rl-sample.py; echo $SUMMARY_B64 | base64 -d >/tmp/rl-summary.py; bgrun -o /tmp/rl-sample-$run.err python3 /tmp/rl-sample.py /tmp/rl-sample-$run.txt" >/dev/null
    # One instant for every initiator: past the slowest spawn connect plus agent setup. The probe
    # sleeps after its setup and before its first write; this host's clock and the proxies' are
    # chrony-synced to the Amazon Time Sync Service.
    t0=$(( $(date +%s) + LEAD_S ))
    sa=""; [[ $START_AT == 1 ]] && sa="--start-at $t0"
    for k in "${!PROXIES[@]}"; do
        on "${PROXIES[$k]}" "s=\$(date +%s.%N); adit-nixl-probe-init --target $CIP:$((8481 + k)) --mib $MIB --chunk-mib 8 --concurrency $INFL --agent-name rl-init-$k-$run $sa 2>&1 | grep -E '^(INIT|TARGET|# start-at)' | tr '\n' ' '; echo \" start=\$s end=\$(date +%s.%N)\"" >"$OUT/pair-$k-$run.txt" &
    done
    wait
    sleep 5
    on "$CLIENT" "$crx" >"$OUT/client-ctr1-$run.txt"
    on "$CLIENT" "pkill -f '[r]l-sample.py'; true" >/dev/null
    on "$CLIENT" "python3 /tmp/rl-summary.py /tmp/rl-sample-$run.txt; cat /tmp/rl-sample-$run.err" >"$OUT/client-summary-$run.txt"
    [[ -n $RAW_S3 ]] && on "$CLIENT" "aws s3 cp --quiet /tmp/rl-sample-$run.txt ${RAW_S3%/}/client-sample-$run.txt && echo raw-ok" >>"$OUT/client-summary-$run.txt"
    python3 - "$OUT" "$run" "$N" "$MIB" "$INFL" <<'PY' | tee -a "$OUT/roofline.csv"
import re, sys
out, run, n, mib, infl = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
st, en, g, late, failed, src = [], [], [], [], 0, set()
for k in range(n):
    t = open(f"{out}/pair-{k}-{run}.txt").read()
    # The probe's own wall clock (first write posted, last completed) when it reports one; else the
    # shell's, which includes agent setup.
    m = re.search(r"start_wall=([\d.]+) end_wall=([\d.]+) late_s=([\d.]+)", t)
    if m: src.add("probe"); late.append(float(m[3]))
    else: m = re.search(r"(?<!_)start=([\d.]+) end=([\d.]+)", t); src.add("shell")
    if not m: failed += 1; continue
    st.append(float(m[1])); en.append(float(m[2]))
    gb = re.search(r"gbps=([\d.]+)", t); g.append(float(gb[1]) if gb else 0.0)
    if "failed=0" not in t or "TARGET PASS" not in t: failed += 1
def ctr(f): return {l.split()[0]: int(l.split()[1]) for l in open(f) if len(l.split()) == 2 and l.split()[1].isdigit()}
a, b = ctr(f"{out}/client-ctr0-{run}.txt"), ctr(f"{out}/client-ctr1-{run}.txt")
used = sum(1 for d in b if b[d] > a.get(d, 0))
sm = re.search(r"SUMMARY .*", open(f"{out}/client-summary-{run}.txt").read())
kv = dict(x.split("=") for x in sm[0].split()[1:]) if sm else {}
peak = float(kv.get("peak05", 0.0))
total = n * mib * (1 << 20)
span = max(en) - min(st) if st else 0
print(f"{run},{n},{mib},{infl},{total},{span:.3f},{(total * 8 / span / 1e9) if span else 0:.2f},{peak:.2f},{kv.get('peak1', 0)},{kv.get('active_s', 0)},{kv.get('bytes', 0)},{kv.get('dt_med_ms', 0)},{min(g) if g else 0:.2f},{max(g) if g else 0:.2f},{failed},{used}/{len(b)},{'+'.join(sorted(src))},{max(late) if late else ''}")
PY
done
echo "done: $OUT"
