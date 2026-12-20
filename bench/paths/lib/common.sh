# SPDX-License-Identifier: Apache-2.0
# Sourced by every bench/paths/<P>/run.sh: the shared contract (README.md).
set +e
set -uo pipefail
echo "opts=$-"
P=${P:?path letter}
WORKLOAD=${1-}
[[ -n $WORKLOAD ]] || { echo "usage: $0 <workload>" >&2; exit 2; }
RUNS=${RUNS:-3}
COLD=${COLD:-1}
REGION=${REGION:-us-east-1}
BUCKET=${BUCKET:-scttfrdmn-lith-bench}
mkdir -p bench/runs
OUT=${OUT:-bench/runs/$P-$WORKLOAD-$(date -u +%Y%m%dT%H%M%SZ).csv}
if [[ -z ${CLIENT_INSTANCE-} ]]; then
    tok=$(curl -s -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
    CLIENT_INSTANCE=$(curl -s -H "X-aws-ec2-metadata-token: $tok" http://169.254.169.254/latest/meta-data/instance-type)
fi
# GPUs every GPU path reads into (gpuload round-robins objects over them). Default: all of them, so
# paths compare at equal client (the block's C, D and R4 B and F rows read into GPU 0 only, #163).
DEVICES=${DEVICES:-$(nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null | paste -sd, -)}
DEVICES=${DEVICES:-0}
COMMIT=${COMMIT:-$(awk -F= '/^adit=/{print $2}' /var/lib/adit/versions 2>/dev/null)}
# The DLAMI carries several CUDA toolkits, and ld.so resolves libcufile.so.0 from an older one
# (12.8) ahead of the active toolkit's (13.2). NIXL's OBJ plugin (path F) then fails to load, since
# 13.2's libcuobjclient needs symbols of 13.2's libcufile. KvikIO (paths B, C and D) loads libcufile
# too. Put the active toolkit's libraries first for every path.
CUDA_LIB=$(readlink -f /usr/local/cuda 2>/dev/null)/targets/$(uname -m)-linux/lib
[[ -d $CUDA_LIB ]] && export LD_LIBRARY_PATH=$CUDA_LIB${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
log() { echo "[$(date -u +%FT%TZ)] $P $WORKLOAD: $*"; }
aditctl region-check --bucket "$BUCKET" --region "$REGION" || { log "region check failed; refusing to run"; exit 1; }
# Each drop's status line goes to ${OUT%.csv}.cold, one per cold rung, so every cold=1 row has its
# evidence (#70); a failed drop is also logged to stderr.
cold() {
    [[ $COLD == 1 ]] || return 0
    local r st
    r=$(sudo bash hack/drop-caches.sh 2>&1)
    st=$?
    echo "$r" >>"${OUT%.csv}.cold"
    (( st == 0 )) || log "WARNING: $r" >&2
    return 0
}
# R4's GPU consumer (#24, #163): CONSUME=kmer hands every object whose oracle passed to kmer.py's
# spectrum on its GPU, outside the measured window, once per key per OUT. Spectra go to
# ${OUT%.csv}.consume.jsonl for bench/workloads/R4/compare.py; BAI_DIR holds <basename>.bai files.
CONSUME_ARGS=()
[[ -n ${CONSUME-} ]] && CONSUME_ARGS=(--consume "$CONSUME" --consume-out "${OUT%.csv}.consume.jsonl" ${BAI_DIR:+--bai-dir "$BAI_DIR"})
META=(--meta "path=$P" --meta "workload=$WORKLOAD" --meta "cold=$COLD" --meta "client_instance=$CLIENT_INSTANCE" --meta "commit=$COMMIT")
log "runs=$RUNS cold=$COLD region=$REGION bucket=$BUCKET out=$OUT commit=$COMMIT"
