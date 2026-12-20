#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Path C: FUSE mount + cuFile compatibility mode. The workload's bucket is mounted read-only in its
# native key layout by lith and by Mountpoint for Amazon S3; gpuload.py reads every manifest object
# through KvikIO CuFile with KVIKIO_COMPAT_MODE=ON (POSIX pread into a host bounce buffer, then a
# copy to the GPU) and checks it on the GPU against the manifest. First run: the 8xH200 block (#137,
# #151), where whole-file tasks ran 112-135x faster than 16 MiB tasks on Mountpoint.
#
# Path knobs (tune before measuring, law 3; see C/README.md for where each best value comes from):
#   MOUNTS          file systems to run (default "lith mountpoint")
#   MNT             mount root (default /mnt/adit-C); each FS mounts at $MNT/<fs>/<PREFIX> so that
#                   object key K is the file $MNT/<fs>/K, which is what gpuload --dir expects
#   PREFIX          key prefix to root the mount at (default: the longest common directory of the
#                   manifest's keys; "" mounts the bucket root)
#   NIC_GBPS        Mountpoint --maximum-throughput-gbps (default: network card 0's baseline from
#                   DescribeInstanceTypes, else the table below; empty = Mountpoint auto-detect)
#   LITH_FLAGS      extra `lith mount` flags (default empty: lith defaults, sized by lith itself, with
#                   --nic-gbps NIC_GBPS when known: on the block's p5e, DescribeInstanceTypes was denied
#                   to the instance profile and lith estimated 50 Gbps for a 100 Gbps card 0, which
#                   made its inflight-bytes budget the binding limit, scttfrdmn/lith#465)
#   LITH_ARMS       lith arms, ';'-separated flag sets added to LITH_FLAGS, one mount each (default
#                   ";--inflight-bytes 5000000000": lith's defaults, then a 5 GB in-flight budget, the
#                   second arm lith asked for on lith#465 to test whether that budget binds)
#   LITH_PPROF      lith --pprof listen address (default 127.0.0.1:6060; empty = off)
#   LITH_PROFILE    KvikIO threads/concurrency cells whose run 1 captures a CPU profile of lith from
#                   LITH_PPROF (default "64/64", lith#465); LITH_PROFILE_S seconds (default 20) after
#                   LITH_PROFILE_DELAY_S (default 3). Profiled rows say so in config ("pprof=20s").
#   MP_FLAGS        extra `mount-s3` flags (default "--max-threads 128": Mountpoint serves 16
#                   concurrent file operations by default, below the files in flight swept here)
#   LITH_INDEX      lith index file (default $MNT/lith-<workload>.lithidx; built before any run,
#                   outside the measured window, build time recorded in the header)
#   KVIKIO_THREADS  KvikIO thread pools to sweep (default "32 64 128")
#   TASK_MIB        KvikIO task sizes to sweep (default "whole": the largest object in the
#                   manifest, so each file is read in order by one thread; smaller tasks read one
#                   file at scattered offsets, which defeats the mounts' sequential prefetch, #151)
#   CONCURRENCY     objects in flight, swept (default "32 64")
#   REMOUNT         1 = unmount and remount before every run (default: 1 when COLD=1). drop_caches
#                   clears the kernel page cache but not a FUSE daemon's own memory: lith's
#                   in-process block cache survives it, so a cold run needs a fresh daemon.
#   INSTALL         1 = install missing lith / mount-s3 binaries (install_tools below); default 0
#
# Every row's config gets ";fs=<fs>;mount=<flags>" appended by this script (gpuload's own config
# column is left as gpuload wrote it, then suffixed), and each mount writes a "# mount: ..." line
# into OUT before its rows.
P=C
source "$(dirname "$0")/../lib/common.sh"
MANIFEST=${MANIFEST:?manifest JSONL}
MOUNTS=${MOUNTS:-lith mountpoint}
MNT=${MNT:-/mnt/adit-C}
KVIKIO_THREADS=${KVIKIO_THREADS:-32 64 128}
TASK_MIB=${TASK_MIB:-whole}
CONCURRENCY=${CONCURRENCY:-32 64}
LITH_FLAGS=${LITH_FLAGS-}
LITH_ARMS=${LITH_ARMS-;--inflight-bytes 5000000000}
LITH_PPROF=${LITH_PPROF-127.0.0.1:6060}
LITH_PROFILE=${LITH_PROFILE-64/64} LITH_PROFILE_S=${LITH_PROFILE_S:-20} LITH_PROFILE_DELAY_S=${LITH_PROFILE_DELAY_S:-3}
LITH_ARM= # the arm being run; set by the loop below
MP_FLAGS=${MP_FLAGS---max-threads 128}
LITH_INDEX=${LITH_INDEX:-$MNT/lith-$WORKLOAD.lithidx}
REMOUNT=${REMOUNT:-$COLD}
INSTALL=${INSTALL:-0}
PY=${PY:-/opt/adit-venv/bin/python}

# --- tools -----------------------------------------------------------------------------------------

arch_deb() { case $(uname -m) in aarch64) echo arm64 ;; *) echo x86_64 ;; esac; }
arch_go() { case $(uname -m) in aarch64) echo arm64 ;; *) echo amd64 ;; esac; }

# Only ever called with INSTALL=1. Sources: lith README ("Download the static binary"), Mountpoint
# release bucket (the same URL lith's hack/devbox.sh uses, per-arch).
LITH_VERSION=${LITH_VERSION:-v1.18.4}
install_tools() {
    # Offline boxes (no internet route): hack/install.sh installs these from the staged wheelhouse
    # (tools/, by hack/stage-wheels.sh); use that copy when it is there.
    local T=/opt/adit-wheels/tools
    if [[ -d $T ]]; then
        command -v mount-s3 >/dev/null 2>&1 || sudo dpkg -i "$T"/*.deb >/dev/null || { log "mount-s3 install (staged) failed"; return 1; }
        command -v lith >/dev/null 2>&1 || sudo install -m 755 "$T/lith" /usr/local/bin/lith || { log "lith install (staged) failed"; return 1; }
    fi
    if ! command -v lith >/dev/null 2>&1; then
        log "installing lith $LITH_VERSION (linux_$(arch_go))"
        curl -fsSL "https://github.com/scttfrdmn/lith/releases/download/$LITH_VERSION/lith_linux_$(arch_go)" -o /tmp/lith \
            && chmod +x /tmp/lith && sudo mv /tmp/lith /usr/local/bin/lith
        [[ $? == 0 ]] || { log "lith install failed"; return 1; }
    fi
    if ! command -v mount-s3 >/dev/null 2>&1; then
        log "installing mount-s3 (latest, $(arch_deb))"
        curl -fsSL "https://s3.amazonaws.com/mountpoint-s3-release/latest/$(arch_deb)/mount-s3.deb" -o /tmp/mount-s3.deb \
            && sudo apt-get install -y -qq /tmp/mount-s3.deb >/dev/null
        [[ $? == 0 ]] || { log "mount-s3 install failed"; return 1; }
    fi
}

need_tool() { # need_tool <fs>
    local bin; case $1 in lith) bin=lith ;; mountpoint) bin=mount-s3 ;; *) log "unknown fs $1"; return 1 ;; esac
    command -v "$bin" >/dev/null 2>&1 && return 0
    log "$bin not found. Install it, or rerun with INSTALL=1:"
    case $1 in
        lith) log "  curl -L https://github.com/scttfrdmn/lith/releases/latest/download/lith_linux_$(arch_go) -o lith && chmod +x lith && sudo mv lith /usr/local/bin/" ;;
        mountpoint) log "  curl -fsSL -o mount-s3.deb https://s3.amazonaws.com/mountpoint-s3-release/latest/$(arch_deb)/mount-s3.deb && sudo apt-get install -y ./mount-s3.deb" ;;
    esac
    return 1
}

if [[ $INSTALL == 1 ]]; then install_tools || exit 1; fi
command -v fusermount3 >/dev/null 2>&1 || command -v fusermount >/dev/null 2>&1 || { log "no fusermount3/fusermount (apt-get install fuse3)"; exit 1; }
for fs in $MOUNTS; do need_tool "$fs" || exit 1; done
[[ -x $PY ]] || { log "no $PY"; exit 1; }

# --- layout ----------------------------------------------------------------------------------------

mbucket=$(jq -r -s 'map(.bucket)|unique|if length==1 then .[0] else "MIXED" end' "$MANIFEST")
[[ $mbucket == "$BUCKET" ]] || { log "manifest bucket '$mbucket' != BUCKET '$BUCKET'; refusing"; exit 1; }
if [[ -z ${PREFIX+x} ]]; then
    # Longest common directory (ends in "/") of every key; "" if the keys share none.
    PREFIX=$(jq -r -s '[.[].key|split("/")|.[:-1]] as $d
        | [range(0; ($d|map(length)|min) + 1) | . as $n | select(($d|map(.[:$n])|unique|length) == 1)] | max as $n
        | $d[0][:$n] | if length==0 then "" else join("/")+"/" end' "$MANIFEST")
fi
[[ -z $PREFIX || $PREFIX == */ ]] || PREFIX="$PREFIX/"
bad=$(jq -r --arg p "$PREFIX" 'select(.key|startswith($p)|not)|.key' "$MANIFEST" | head -1)
[[ -z $bad ]] || { log "key '$bad' is not under PREFIX '$PREFIX'; refusing"; exit 1; }
sudo mkdir -p "$MNT" && sudo chown "$(id -u):$(id -g)" "$MNT" || { log "cannot create $MNT"; exit 1; }

if [[ -z ${NIC_GBPS+x} ]]; then
    # NetworkInfo.NetworkCards[0].BaselineBandwidthInGbps: card 0 carries the primary ENA, the one
    # S3 traffic leaves through on a multi-card (EFA) instance. On the block's p5e the call failed
    # (no output, and Mountpoint fell back to its own detection), so fall back to a table read from
    # DescribeInstanceTypes on 2026-12-20, and log why the call failed.
    NIC_GBPS=$(aws ec2 describe-instance-types --region "$REGION" --instance-types "$CLIENT_INSTANCE" \
        --query 'InstanceTypes[0].NetworkInfo.NetworkCards[0].BaselineBandwidthInGbps' --output text 2>/tmp/C-nic.err)
    if ! [[ $NIC_GBPS =~ ^[0-9.]+$ ]]; then
        case $CLIENT_INSTANCE in
            p5.48xlarge | p5e.48xlarge | g6e.12xlarge) NIC_GBPS=100 ;;
            p5en.48xlarge | p6-b200.48xlarge) NIC_GBPS=200 ;;
            p6-b300.48xlarge) NIC_GBPS=350 ;;
            g7e.12xlarge) NIC_GBPS=400 ;;
            *) NIC_GBPS= ;;
        esac
        log "DescribeInstanceTypes failed ($(head -c 200 /tmp/C-nic.err | tr '\n' ' ')); card-0 baseline from the table: ${NIC_GBPS:-unknown, Mountpoint auto-detects}"
    fi
fi
NIC_GBPS=${NIC_GBPS%%.*} # --maximum-throughput-gbps takes an integer (UNVERIFIED)

LITH_VER=$(lith version 2>/dev/null | head -1)
MP_VER=$(mount-s3 --version 2>/dev/null | head -1)
log "prefix='$PREFIX' mnt=$MNT nic_gbps=${NIC_GBPS:-auto} remount=$REMOUNT lith='$LITH_VER' mount-s3='$MP_VER'"

# OUT starts with its own comment block and the schema header, so gpuload (which writes a header
# only into an empty file) never writes one mid-file.
if [[ ! -s $OUT ]]; then
    {
        echo "# path C: FUSE + cuFile compat. instance=$CLIENT_INSTANCE region=$REGION bucket=$BUCKET prefix=$PREFIX commit=$COMMIT"
        echo "# manifest=$MANIFEST cold=$COLD remount=$REMOUNT lith=$LITH_VER mount-s3=$MP_VER"
        grep -v '^#' bench/schema/paths.csv | grep -m1 .
    } >"$OUT"
fi

# --- mount / unmount -------------------------------------------------------------------------------

MOUNTED= # mountpoint currently mounted by this script, for the EXIT trap
mp_of() { echo "$MNT/$1${PREFIX:+/${PREFIX%/}}"; }

mount_opts() { # the flags in force for <fs>, as recorded in config
    case $1 in
        lith) echo "lith mount --daemon --region $REGION --index-file $LITH_INDEX --metrics 127.0.0.1:9101${LITH_PPROF:+ --pprof $LITH_PPROF}${NIC_GBPS:+ --nic-gbps $NIC_GBPS} $LITH_FLAGS $LITH_ARM" ;;
        mountpoint) echo "mount-s3 --read-only --region $REGION${PREFIX:+ --prefix $PREFIX}${NIC_GBPS:+ --maximum-throughput-gbps $NIC_GBPS} $MP_FLAGS" ;;
    esac
}

wait_mounted() { # wait_mounted <mp> <want 0|1>
    local i
    for i in $(seq 1 60); do
        if mountpoint -q "$1"; then [[ $2 == 1 ]] && return 0; else [[ $2 == 0 ]] && return 0; fi
        sleep 0.5
    done
    return 1
}

do_mount() { # do_mount <fs>
    local mp; mp=$(mp_of "$1")
    mkdir -p "$mp" || { log "mkdir $mp failed"; return 1; }
    mountpoint -q "$mp" && { log "$mp already mounted; refusing"; return 1; }
    local url="s3://$BUCKET${PREFIX:+/${PREFIX%/}}"
    case $1 in
        # lith runs in the foreground unless --daemon; --daemon returns once the mount is ready.
        lith) lith mount "$url" "$mp" --daemon --region "$REGION" --index-file "$LITH_INDEX" \
                  --metrics 127.0.0.1:9101 ${LITH_PPROF:+--pprof "$LITH_PPROF"} ${NIC_GBPS:+--nic-gbps "$NIC_GBPS"} \
                  $LITH_FLAGS $LITH_ARM ;;
        # mount-s3 daemonizes by default.
        mountpoint) mount-s3 "$BUCKET" "$mp" --read-only --region "$REGION" ${PREFIX:+--prefix "$PREFIX"} \
                  ${NIC_GBPS:+--maximum-throughput-gbps "$NIC_GBPS"} $MP_FLAGS ;;
    esac
    local st=$?
    [[ $st == 0 ]] || { log "$1 mount exited $st"; return 1; }
    wait_mounted "$mp" 1 || { log "$1 mount not ready at $mp"; return 1; }
    MOUNTED="$1 $mp"
}

do_umount() { # unmounts $MOUNTED, if any
    [[ -n $MOUNTED ]] || return 0
    local fs=${MOUNTED%% *} mp=${MOUNTED#* }
    if [[ $fs == lith ]]; then lith umount "$mp" >/dev/null 2>&1; fi
    mountpoint -q "$mp" && { fusermount3 -u "$mp" 2>/dev/null || fusermount -u "$mp" 2>/dev/null || sudo umount "$mp"; }
    wait_mounted "$mp" 0 || { log "could not unmount $mp"; return 1; }
    MOUNTED=
}
trap 'do_umount' EXIT

# lith index: built once, before any run, outside the measured window (lith answers listing and
# stat from it with zero S3 calls; Mountpoint has no equivalent and LISTs/HEADs on lookup).
if [[ " $MOUNTS " == *" lith "* && ! -s $LITH_INDEX ]]; then
    t0=$(date +%s.%N)
    lith index build "s3://$BUCKET${PREFIX:+/${PREFIX%/}}" --index-file "$LITH_INDEX" --region "$REGION"
    st=$?
    [[ $st == 0 ]] || { log "lith index build exited $st"; exit 1; }
    echo "# lith index: built $LITH_INDEX in $(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}') s (outside the measured window)" >>"$OUT"
fi

# Append gpuload's rows from $1 to OUT with ";fs=<fs>;mount=<flags>" suffixed to config, and the
# run column set to this script's run number (gpuload numbers its own --runs loop, always 1 here).
append_rows() { # append_rows <tmpcsv> <fs> <flags> <run>
    $PY -I -c '
import csv, sys
src, out, extra, run = sys.argv[1:5]
rows = [r for r in csv.reader(l for l in open(src) if not l.startswith("#"))]
if len(rows) < 2:
    sys.exit("no rows")
i, j = rows[0].index("config"), rows[0].index("run")
with open(out, "a", newline="") as f:
    w = csv.writer(f, lineterminator="\n")
    for r in rows[1:]:
        r[i], r[j] = r[i] + extra, run
        w.writerow(r)
' "$1" "$OUT" ";fs=$2;mount=$(echo "$3" | tr ',' ' ' | tr -s ' ')" "$4"
}

# --- runs ------------------------------------------------------------------------------------------

# TASK_MIB=whole: one task per object, sized to the largest object in the manifest (MiB, rounded up).
whole_mib=$(jq -s 'map(.size) | max | (. + 1048575) / 1048576 | floor' "$MANIFEST")
[[ $whole_mib =~ ^[0-9]+$ && $whole_mib -gt 0 ]] || { log "cannot size TASK_MIB=whole from $MANIFEST"; exit 1; }
TASK_MIB=${TASK_MIB//whole/$whole_mib}
log "sweep: threads='$KVIKIO_THREADS' task_mib='$TASK_MIB' concurrency='$CONCURRENCY' mp_flags='$MP_FLAGS' lith_arms='$LITH_ARMS' lith_profile='$LITH_PROFILE'"

# One entry per mount: "<fs>|<arm index>|<arm flags>"; lith gets one per LITH_ARMS entry.
ARMS=()
for fs in $MOUNTS; do
    if [[ $fs == lith ]]; then
        IFS=';' read -ra la <<<"$LITH_ARMS"; [[ ${#la[@]} -gt 0 ]] || la=("")
        for i in "${!la[@]}"; do ARMS+=("lith|$((i + 1))|${la[$i]}"); done
    else
        ARMS+=("$fs|1|")
    fi
done

rc=0
for arm in "${ARMS[@]}"; do
    fs=${arm%%|*}; rest=${arm#*|}; ai=${rest%%|*}; LITH_ARM=${rest#*|}
    flags=$(mount_opts "$fs")
    echo "# mount: fs=$fs mp=$(mp_of "$fs") dir=$MNT/$fs cmd=$flags" >>"$OUT"
    [[ $REMOUNT == 1 ]] || { do_mount "$fs" || { rc=1; continue; }; }
    for th in $KVIKIO_THREADS; do for ts in $TASK_MIB; do for cc in $CONCURRENCY; do
        for r in $(seq 1 "$RUNS"); do
            if [[ $REMOUNT == 1 ]]; then do_mount "$fs" || { rc=1; break 4; }; fi
            cold
            tmp=$(mktemp "${TMPDIR:-/tmp}/adit-C.XXXXXX.csv")
            tag=a$ai-t$th-ts$ts-c$cc-r$r prof_pid='' prof=''
            if [[ $fs == lith && -n $LITH_PPROF && $r == 1 && " $LITH_PROFILE " == *" $th/$cc "* ]]; then
                # /debug/pprof/profile answers a gzipped pprof proto, the same as go tool pprof -proto.
                prof=" pprof=${LITH_PROFILE_S}s"
                (sleep "$LITH_PROFILE_DELAY_S"; curl -s --max-time $((LITH_PROFILE_S + 30)) \
                    "http://$LITH_PPROF/debug/pprof/profile?seconds=$LITH_PROFILE_S" \
                    -o "${OUT%.csv}.lith-cpu-$tag.pb.gz") &
                prof_pid=$!
            fi
            $PY bench/paths/lib/gpuload.py --mode cufile --compat on --dir "$MNT/$fs" --manifest "$MANIFEST" \
                --threads "$th" --task-size-mib "$ts" --concurrency "$cc" --devices "$DEVICES" --region "$REGION" \
                "${META[@]}" "${CONSUME_ARGS[@]}" --out "$tmp" | tail -1 | sed "s/^/$fs r$r /"
            st=${PIPESTATUS[0]}
            if [[ -n $prof_pid ]]; then
                wait "$prof_pid" || log "lith profile capture exited $? ($tag)"
                [[ -s ${OUT%.csv}.lith-cpu-$tag.pb.gz ]] || log "lith profile empty ($tag)"
            fi
            if [[ $fs == lith ]]; then
                curl -s http://127.0.0.1:9101/metrics >"${OUT%.csv}.lith-metrics-$tag.txt"
            fi
            append_rows "$tmp" "$fs" "$flags$prof" "$r" || { log "no row from gpuload (exit $st)"; rc=1; }
            rm -f "$tmp"
            if [[ $st != 0 ]]; then
                # gpuload exits 1 on an oracle mismatch or short read: law 2 stops the gate.
                log "gpuload exited $st ($fs threads=$th task=$ts conc=$cc run=$r); stopping"
                exit 1
            fi
            if [[ $REMOUNT == 1 ]]; then do_umount || { rc=1; break 4; }; fi
        done
    done; done; done
    do_umount || rc=1
done
log "done: $OUT (rc=$rc)"
exit $rc
