#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Stage the client's path tools for boxes with no internet route (#60 follow-up, H-ceiling): run on
# a box booted from the client AMI that does have one (any small x86 instance; no GPU needed), it
# installs the same packages as hack/install.sh's pathtools stage into a scratch venv, downloads
# exactly those versions as wheels, checks that a fresh venv installs them with --no-index and
# imports them, and uploads the wheelhouse, its requirements.txt, s5cmd and path C's tools
# (mount-s3, lith, fuse3 .debs, under tools/) to
# s3://$BUCKET/adit/src/wheels-py<XY>-cu<N>/, where install.sh looks for it offline.
#
#   BUCKET=scttfrdmn-lith-bench REGION=us-east-1 [R1=1] bash hack/stage-wheels.sh
#
# The box must have nvcc (the client AMI does): the CUDA major version picks the package names.
# W sets the local wheelhouse directory (default /tmp/adit-wheels).
set +e
set -uo pipefail
echo "opts=$-"
BUCKET=${BUCKET:-scttfrdmn-lith-bench}
REGION=${REGION:-us-east-1}
log() { echo "[$(date -u +%FT%TZ)] stage-wheels: $*"; }
fail() { log "FAILED: $*"; exit 1; }

export PATH=/usr/local/cuda/bin:$PATH
cu=$(nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9]*\)\..*/\1/p')
[[ -n $cu ]] || fail "no nvcc: run this on a box from the client AMI"
py=$(python3 -c 'import sys; print("%d%d" % sys.version_info[:2])')
DEST=s3://$BUCKET/adit/src/wheels-py$py-cu$cu
W=${W:-/tmp/adit-wheels}
rm -rf "$W" /tmp/whbuild /tmp/whcheck && mkdir -p "$W" || fail "scratch"
log "python $py, CUDA $cu -> $DEST"

# The same list, names and fallbacks as install.sh's pathtools stage.
python3 -m venv /tmp/whbuild || fail venv
V=/tmp/whbuild/bin/pip
$V install -q --upgrade pip maturin patchelf || fail pip
$V install -q "cupy-cuda${cu}x" || $V install -q cupy-cuda12x || fail cupy
$V install -q "kvikio-cu${cu}" || $V install -q kvikio-cu12 || fail kvikio
TORCH_INDEX=https://download.pytorch.org/whl/cu${cu}0
$V install -q torch --index-url "$TORCH_INDEX" || $V install -q torch || fail torch
$V install -q s3torchconnector || fail s3torchconnector
# Path F (#121): NIXL's OBJ (S3) plugin as published, at the release adit pins (NIXL_REF = v1.6.0).
$V install -q "nixl-cu${cu}==1.6.0" || fail "nixl-cu${cu} (path F)"
# R4's GPU consumer (bench/workloads/R4/kmer.py): nvCOMP's batched deflate.
$V install -q "nvidia-libnvcomp-cu${cu}" || fail "nvidia-libnvcomp-cu${cu} (R4)"
$V freeze --all | grep -vE '^pip==' >"$W/requirements.txt" || fail freeze
log "$(wc -l <"$W/requirements.txt") packages"

# Exactly those versions, as wheels for this platform: `pip wheel` builds any that PyPI has only as
# a source distribution (a plain download left one that needs setuptools to build offline).
$V wheel -q --no-deps -w "$W" -r "$W/requirements.txt" --extra-index-url "$TORCH_INDEX" || fail "pip wheel"
v=2.3.0
curl -fsSL "https://github.com/peak/s5cmd/releases/download/v$v/s5cmd_${v}_Linux-64bit.tar.gz" | tar xz -C "$W" s5cmd || fail s5cmd

# Path C's file systems (#137): Mountpoint for Amazon S3, lith (static binary) and the fuse3 packages
# they need, as files under tools/ for install.sh to install offline.
LITH_VERSION=${LITH_VERSION:-v1.18.1}
mkdir -p "$W/tools" || fail tools
curl -fsSL "https://s3.amazonaws.com/mountpoint-s3-release/latest/x86_64/mount-s3.deb" -o "$W/tools/mount-s3.deb" || fail mount-s3
curl -fsSL "https://github.com/scttfrdmn/lith/releases/download/$LITH_VERSION/lith_linux_amd64" -o "$W/tools/lith" || fail lith
# Path D's nvidia-fs (Lustre GDS needs >= 2.29.4 on kernel 7.0; bench/paths/D/run.sh builds it).
NVFS_VERSION=${NVFS_VERSION:-v2.31.5}
curl -fsSL "https://github.com/NVIDIA/gds-nvidia-fs/archive/refs/tags/$NVFS_VERSION.tar.gz" -o "$W/tools/gds-nvidia-fs.tar.gz" || fail nvidia-fs
(cd "$W/tools" && apt-get download -qq fuse3 libfuse3-3 libfuse2t64 2>/dev/null || apt-get download -qq fuse3 libfuse3-3 libfuse2) || fail "fuse debs"
log "tools: $(ls "$W/tools" | tr '\n' ' ')"

# A fresh venv must install from the wheelhouse alone and import every tool.
python3 -m venv /tmp/whcheck || fail "check venv"
/tmp/whcheck/bin/pip install -q --no-index --find-links "$W" -r "$W/requirements.txt" || fail "offline install check"
# Imports are logged, not required: on a box without a GPU driver loaded a CUDA library may refuse.
/tmp/whcheck/bin/python -c 'import cupy, kvikio, torch, s3torchconnector, maturin; print("imports ok: torch", torch.__version__, "kvikio", kvikio.__version__, "cupy", cupy.__version__)' ||
    log "WARNING: import check failed on this box (no GPU driver?); the install check passed"
/tmp/whcheck/bin/python -c "import nixl_cu${cu}._api" || log "WARNING: nixl_cu${cu} import failed on this box; the install check passed"

aws s3 cp --recursive --only-show-errors "$W" "$DEST/" --region "$REGION" || fail upload

# R=1: R1's vLLM wheelhouse (#137), in its own venv because vLLM pins its own torch. Pinned to the
# vLLM release the adit_vllm loader was written against; runai (path B's comparator) and
# instanttensor (A/D's) come with it.
if [[ ${R1-0} == 1 ]]; then
    VLLM_VERSION=${VLLM_VERSION:-0.35.0}
    W1=${W}-r1; DEST1=s3://$BUCKET/adit/src/wheels-r1-py$py-cu$cu
    rm -rf "$W1" /tmp/r1build /tmp/r1check && mkdir -p "$W1" || fail "R1 scratch"
    python3 -m venv /tmp/r1build || fail "R1 venv"
    /tmp/r1build/bin/pip install -q --upgrade pip setuptools wheel || fail "R1 pip"
    /tmp/r1build/bin/pip install -q "vllm[runai]==$VLLM_VERSION" instanttensor || fail "vllm $VLLM_VERSION"
    /tmp/r1build/bin/pip freeze --all | grep -vE '^pip==' >"$W1/requirements.txt" || fail "R1 freeze"
    /tmp/r1build/bin/pip wheel -q --no-deps -w "$W1" -r "$W1/requirements.txt" || fail "R1 pip wheel"
    python3 -m venv /tmp/r1check && /tmp/r1check/bin/pip install -q --no-index --find-links "$W1" -r "$W1/requirements.txt" || fail "R1 offline install check"
    /tmp/r1check/bin/python -c 'import vllm; print("R1 imports ok: vllm", vllm.__version__)' || log "WARNING: vllm import failed on this box"
    aws s3 cp --recursive --only-show-errors "$W1" "$DEST1/" --region "$REGION" || fail "R1 upload"
    log "staged R1 $(du -sh "$W1" | cut -f1) -> $DEST1"
fi
log "staged $(du -sh "$W" | cut -f1) in $(ls "$W" | wc -l) files -> $DEST"
