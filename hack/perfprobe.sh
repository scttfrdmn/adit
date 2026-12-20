#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Law-1 instrument probe (#31, #163): can this instance count host memory traffic with perf, the
# way adit's counters (crates/adit-client/src/counters.rs) read it? That is `perf stat -a -x , -e
# <events> -o <file>` as a child spanning the window, stopped with SIGINT; each count is multiplied
# by 64 bytes and binned by "read"/"write" in the event name. On the 8xH200 block (p5e, AMD EPYC
# 7R13) no events were passed, so every row says host_mem_* unavailable.
#
# Run on a box from the client AMI, on the full-host size of the GPU host's CPU family (non-metal,
# like the GPU host): c6a.48xlarge (EPYC 7R13, as p5e) and c7i.48xlarge (Sapphire Rapids, as p5en).
# It records perf_event_paranoid, the PMUs the kernel exposes, and every memory-controller event
# perf lists. Then, for each candidate event set (the uncore memory-controller sets, plus a core-PMU
# set per vendor that serves as the positive control), it counts three windows:
#   null   sleep 5
#   write  dd 16 GiB from /dev/zero into tmpfs (>= 16 GiB of DRAM writes: page zeroing and the copy)
#   read   dd the same 16 GiB from tmpfs to /dev/null (>= 16 GiB of DRAM reads)
# A set resolves when its counts open and the write and read windows each exceed the null window by
# at least 80% of 16 GiB: the probe shows it could see the effect (law 7) before anyone trusts a
# null from it. Results go to s3://$BUCKET/adit/perfprobe/$RUN/<instance-type>/, also on EXIT.
#
#   spawn launch ... --command "aws s3 cp s3://BUCKET/adit/bin/perfprobe.sh /tmp/ && RUN=<id> bash /tmp/perfprobe.sh"
# shellcheck disable=SC2024  # the redirect targets are the login user's own files; only the command needs root
set +e
set -uo pipefail
echo "opts=$-"
BUCKET=${BUCKET:-scttfrdmn-lith-bench} REGION=${REGION:-us-east-1} RUN=${RUN:-$(date -u +%Y%m%dT%H%M%SZ)}
GIB=${GIB:-16}
O=/tmp/perfprobe
rm -rf "$O" && mkdir -p "$O" || exit 1
exec > >(tee -a "$O/probe.log") 2>&1
log() { echo "[$(date -u +%FT%TZ)] perfprobe: $*"; }

tok=$(curl -s -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 300' http://169.254.169.254/latest/api/token)
md() { curl -s -H "X-aws-ec2-metadata-token: $tok" "http://169.254.169.254/latest/meta-data/$1"; }
ITYPE=$(md instance-type) IREG=$(md placement/region) AMI=$(md ami-id) IID=$(md instance-id)
DEST=s3://$BUCKET/adit/perfprobe/$RUN/${ITYPE:-unknown}
push() { aws s3 cp --quiet --recursive "$O" "$DEST/" --region "$REGION" && log "pushed $DEST/"; }
trap 'rm -f /dev/shm/perfprobe.dat; push' EXIT

# Region check before any I/O (law 7).
breg=$(curl -sI "https://$BUCKET.s3.amazonaws.com/" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-amz-bucket-region"{print $2}')
log "instance=$ITYPE id=$IID region=$IREG ami=$AMI bucket_region=$breg"
[[ $breg == "$IREG" && $IREG == "$REGION" ]] || { log "region mismatch: bucket $breg, instance $IREG, REGION $REGION"; exit 1; }

{
    echo "kernel=$(uname -r)"
    echo "cpu=$(lscpu | sed -n 's/^Model name: *//p' | head -1)"
    echo "sockets=$(lscpu | sed -n 's/^Socket(s): *//p') nproc=$(nproc) mem_gib=$(free -g | awk '/^Mem:/{print $2}')"
    echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid) kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict)"
    echo "hypervisor=$(lscpu | sed -n 's/^Hypervisor vendor: *//p')"
} | tee "$O/facts.txt"
for d in /sys/bus/event_source/devices/*; do
    echo "$(basename "$d") type=$(cat "$d/type" 2>/dev/null) events=$(ls "$d/events" 2>/dev/null | wc -l)"
done | tee "$O/pmus.txt"
sudo dmesg 2>/dev/null | grep -i -E 'perf|pmu|uncore|amd_df|amd_umc|imc' >"$O/dmesg-pmu.txt"

# perf for the running kernel; the AMI may not carry it.
perf_ok() { sudo perf stat -e task-clock -- true >/dev/null 2>&1; }
if ! perf_ok; then
    log "perf missing or not for $(uname -r); installing linux-tools"
    sudo DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null 2>&1
    sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y "linux-tools-$(uname -r)" linux-tools-common >"$O/perf-install.txt" 2>&1
    log "linux-tools install exited $?"
fi
perf_ok || { log "perf unusable after install"; echo "PERFPROBE instance=$ITYPE perf=unusable" | tee "$O/verdict.txt"; exit 1; }
sudo perf version | tee -a "$O/facts.txt"
sudo perf list --no-desc >"$O/perf-list.txt" 2>&1
sudo perf list metric >"$O/perf-list-metric.txt" 2>&1
grep -i -E 'cas_count|imc|umc|dram|data_fabric|amd_df' "$O/perf-list.txt" | awk '{print $1}' | sort -u >"$O/mem-events.txt"
log "memory-controller events listed: $(wc -l <"$O/mem-events.txt")"

# Candidate sets: the ones counters.rs documents, the per-family aliases, and whatever perf lists.
declare -A SETS=(
    [intel_imc]="uncore_imc/cas_count_read/,uncore_imc/cas_count_write/"
    [intel_alias]="unc_m_cas_count.rd,unc_m_cas_count.wr"
    [amd_umc]="amd_umc/umc_cas_cmd.rd/,amd_umc/umc_cas_cmd.wr/"
)
# Core-PMU sets: the positive control (they open wherever the core PMU does, so a set that sees the
# 16 GiB shows the windows work), and a candidate fallback that counts DRAM traffic the cores cause:
# fills from DRAM (AMD) or L3 misses (Intel), and on Intel dirty L2 evictions. NIC DMA into host memory is not core
# traffic and is not counted by these. 64 B per count.
case $(lscpu | sed -n 's/^Vendor ID: *//p') in
    # Offcore-response (ocr.*) events need MSRs a KVM guest does not get (ENXIO on c7i.48xlarge,
    # 2026-12-20); the architectural LLC-miss event and L2 dirty evictions open.
    GenuineIntel) SETS[intel_core]="longest_lat_cache.miss,l2_lines_out.non_silent" ;;
    AuthenticAMD) SETS[amd_core]="ls_any_fills_from_sys.mem_io_local,ls_any_fills_from_sys.mem_io_remote,l2_pf_miss_l2_l3" ;;
esac
listed=$(grep -E 'dram_channel_data_controller|cas_count|umc_cas' "$O/mem-events.txt" | head -16 | paste -sd, -)
[[ -n $listed ]] && SETS[listed]=$listed

window() { # window <set> <name> <cmd...>: counters.rs's invocation around one command
    local set=$1 name=$2; shift 2
    local f="$O/perf-$set-$name.csv"
    sudo perf stat -a -x , -e "${SETS[$set]}" -o "$f" &
    local pid=$!
    sleep 0.3
    "$@" >/dev/null 2>&1
    sudo pkill -INT -P "$pid" perf 2>/dev/null || sudo kill -INT "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    [[ -s $f ]] || { echo "$name seen=0 rd=0 wr=0 total=0 unsupported: perf did not open the set"; return; }
    # bytes as counters.rs bins them (read / write by name), plus the sum of every count.
    awk -F, -v name="$name" '!/^#/ && NF > 2 {
        if ($1 !~ /^[0-9.]+$/) { bad = bad " " $3 "=" $1; next }
        b = $1 * 64; tot += b; seen = 1
        if ($3 ~ /read/) rd += b; else if ($3 ~ /write/) wr += b
    } END { printf "%s seen=%d rd=%.0f wr=%.0f total=%.0f%s\n", name, seen, rd, wr, tot, (bad ? " unsupported:" bad : "") }' "$f"
}

want=$((GIB << 30))
for set in "${!SETS[@]}"; do
    log "set $set: ${SETS[$set]}"
    rm -f /dev/shm/perfprobe.dat
    null=$(window "$set" null sleep 5)
    wr=$(window "$set" write dd if=/dev/zero of=/dev/shm/perfprobe.dat bs=1M count=$((GIB * 1024)))
    rd=$(window "$set" read dd if=/dev/shm/perfprobe.dat of=/dev/null bs=1M)
    rm -f /dev/shm/perfprobe.dat
    printf '%s\n%s\n%s\n' "$null" "$wr" "$rd" | tee "$O/windows-$set.txt"
    v=$(printf '%s\n%s\n%s\n' "$null" "$wr" "$rd" | awk -v want="$want" '
        { for (i = 2; i <= NF; i++) { split($i, kv, "="); x[$1, kv[1]] = kv[2] } }
        END {
            opened = x["null", "seen"] && x["write", "seen"] && x["read", "seen"]
            dw = x["write", "wr"] - x["null", "wr"]; dr = x["read", "rd"] - x["null", "rd"]
            dt_w = x["write", "total"] - x["null", "total"]; dt_r = x["read", "total"] - x["null", "total"]
            split_ok = opened && dw >= 0.8 * want && dr >= 0.8 * want
            total_ok = opened && dt_w >= 0.8 * want && dt_r >= 0.8 * want
            printf "opened=%s write_delta_wr=%.0f read_delta_rd=%.0f write_delta_total=%.0f read_delta_total=%.0f want=%d resolves_rw=%s resolves_total=%s",
                opened ? "yes" : "no", dw, dr, dt_w, dt_r, want, split_ok ? "yes" : "no", total_ok ? "yes" : "no"
        }')
    echo "PERFPROBE instance=$ITYPE set=$set $v" | tee -a "$O/verdict.txt"
done
push
log "done"
