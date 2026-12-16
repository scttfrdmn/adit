#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Stage a Hugging Face model repository into the bench bucket for R1 (#24, #137), then build its
# oracle manifest. Run on a box in the bucket's region that has an internet route (a small public
# box; no GPU needed). Every file streams from the HF CDN straight into S3, uploaded with SHA-256
# checksums at 8 MiB parts so S3 stores the same composite our manifest computes; hack/manifest-s3.py
# then re-reads each .safetensors shard from S3 and must match S3's stored checksum (a neutral
# instrument). The bench bucket expires objects after 7 days: re-stage within a week of a session.
#
#   MODEL=Qwen/Qwen2.5-72B-Instruct BUCKET=scttfrdmn-lith-bench REGION=us-east-1 bash hack/stage-model.sh
#
# Knobs: MODEL (default Qwen/Qwen2.5-72B-Instruct), REVISION (default main; the resolved commit is
# recorded), PREFIX (default adit/models/<model>), JOBS (parallel uploads, default 8). Outputs
# s3://$BUCKET/$PREFIX/<files>, s3://$BUCKET/adit/manifests/<name>.jsonl and stage-model.log next to it.
set +e
set -uo pipefail
echo "opts=$-"
MODEL=${MODEL:-Qwen/Qwen2.5-72B-Instruct}
REVISION=${REVISION:-main}
BUCKET=${BUCKET:-scttfrdmn-lith-bench}
REGION=${REGION:-us-east-1}
NAME=${NAME:-$(basename "$MODEL" | tr '[:upper:]' '[:lower:]')}
PREFIX=${PREFIX:-adit/models/$NAME}
JOBS=${JOBS:-8}
W=${W:-/tmp/stage-model}
log() { echo "[$(date -u +%FT%TZ)] stage-model: $*" | tee -a "$W/stage-model.log"; }
fail() { log "FAILED: $*"; exit 1; }
rm -rf "$W" && mkdir -p "$W" || exit 1
trap 'aws s3 cp --only-show-errors "$W/stage-model.log" "s3://$BUCKET/adit/manifests/$NAME.stage-model.log" --region "$REGION"' EXIT

br=$(curl -fsSI "https://$BUCKET.s3.amazonaws.com/" | tr -d '\r' | sed -n 's/^x-amz-bucket-region: //Ip')
[[ $br == "$REGION" ]] || fail "bucket region '$br' != $REGION"
# The resolved commit pins exactly what was staged.
api=$(curl -fsSL "https://huggingface.co/api/models/$MODEL/revision/$REVISION") || fail "HF API"
sha=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["sha"])' <<<"$api")
python3 -c 'import json,sys; [print(s["rfilename"]) for s in json.load(sys.stdin)["siblings"]]' <<<"$api" >"$W/files.txt"
log "$MODEL @ $sha: $(wc -l <"$W/files.txt") files -> s3://$BUCKET/$PREFIX/"
aws configure set default.s3.multipart_chunksize 8MB
aws configure set default.s3.multipart_threshold 8MB

up() { # up <file>: HF CDN -> S3, SHA-256 checksummed parts
    local f=$1
    curl -fsSL "https://huggingface.co/$MODEL/resolve/$sha/$f" |
        aws s3 cp - "s3://$BUCKET/$PREFIX/$f" --checksum-algorithm SHA256 --region "$REGION" --only-show-errors &&
        echo "staged $f" || { echo "FAILED $f"; return 1; }
}
export -f up; export MODEL sha BUCKET PREFIX REGION
xargs -P "$JOBS" -I{} bash -c 'up "$@"' _ {} <"$W/files.txt" | tee -a "$W/stage-model.log"
n_fail=$(grep -c '^FAILED' "$W/stage-model.log")
[[ $n_fail == 0 ]] || fail "$n_fail files failed to stage"

grep '\.safetensors$' "$W/files.txt" | sed "s|^|$PREFIX/|" >"$W/keys.txt"
python3 -I "$(dirname "$0")/manifest-s3.py" --bucket "$BUCKET" --keys "$W/keys.txt" --region "$REGION" --jobs "$JOBS" \
    --out "$W/$NAME.jsonl" 2>&1 | tee -a "$W/stage-model.log"
rc=${PIPESTATUS[0]}
[[ $rc == 0 ]] || fail "manifest-s3.py exit $rc"
aws s3 cp --only-show-errors "$W/$NAME.jsonl" "s3://$BUCKET/adit/manifests/$NAME.jsonl" --region "$REGION" || fail "manifest upload"
log "done: $MODEL @ $sha, $(wc -l <"$W/keys.txt") shards, manifest s3://$BUCKET/adit/manifests/$NAME.jsonl"
