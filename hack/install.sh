#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Bootstrap an adit box: EFA, NIXL (pinned, LIBFABRIC plugin), nixlbench and its etcd client,
# Rust, and the adit workspace built against the real NIXL (never the stub).
#
#   sudo bash hack/install.sh proxy    # GPU-less EFA proxy (Ubuntu 24.04 arm64): builds adit-proxy
#   sudo bash hack/install.sh client   # GPU client (DLAMI base: driver, CUDA, EFA preinstalled):
#                                      # builds adit-client and adit-proxy, path A/B tools, adit-py
#
# Knobs: ADIT_REF (default main), ADIT_REPO, ADIT_USER (ubuntu), NIXL_REF (the pinned commit below;
# keep it equal to nixl-sys's rev in Cargo.toml), NIXL_PREFIX (/opt/nvidia/nvda_nixl). The checkout
# is /opt/adit-src/adit; the binaries are linked into /usr/local/bin. Every build sets
# NIXL_NO_STUBS_FALLBACK=1. The log is /var/lib/adit/install.log.
#
# Idempotent: each stage leaves a marker in /var/lib/adit and is skipped next time, so the same
# script bakes an AMI and refreshes a box booted from one. Versions are pinned here and echoed to
# /var/lib/adit/versions for the capability matrix.
#
# Offline (boxes with no internet route, `--no-public-ip`): ADIT_SRC_S3=s3://<bucket>/adit/src/<sha>
# (in ADIT_SRC_REGION, default us-east-1), staged by hack/stage-src.sh, builds adit from that source
# and its vendored crates (cargo --frozen), and NIXL, if its marker is missing, from
# s3://<bucket>/adit/src/nixl-<NIXL_REF>/ (meson --wrap-mode=nodownload); every other stage must
# already be marked done in the AMI, or the script refuses. The one exception is the client's path tools (pip): offline they come from a wheelhouse
# staged by hack/stage-wheels.sh (ADIT_WHEELS_S3, default s3://<bucket>/adit/src/wheels-py<XY>-cu<N>);
# without one, an offline client gets adit's binaries only (no path A/B tools, no adit-py), recorded
# as pathtools=absent.
set +e
set -uo pipefail
echo "opts=$-"

ROLE=${1-}
[[ $ROLE == proxy || $ROLE == client ]] || { echo "usage: $0 proxy|client" >&2; exit 2; }
# NIXL is pinned to an upstream main commit (Scott, 2026-10-23): it has the LIBFABRIC fixes adit
# needs and no release has them yet: sender-keyed notifications (ai-dynamo/nixl#2294, adit #50) and
# the endpoint/CQ lock (#2308, adit #51). Move to the first release containing both.
NIXL_REF=${NIXL_REF:-cf2461e0efd5839a975d325c92c317b827462745}
NIXL_TAG=$NIXL_REF
# v0.15.4 (latest tag) uses GPR_ASSERT, which gRPC 1.73 removed; NIXL builds master. Pinned here.
ETCD_CPP_REF=${ETCD_CPP_REF:-7c6e714f188f9576e25e0350cac4181139eec23e}
# NIXL needs absl/log, newer than Ubuntu 24.04's Abseil; gRPC (for etcd-cpp, for nixlbench) must
# then be built against the same Abseil, or two Abseils meet at runtime. Same recipe and tags as
# NIXL's own contrib/Dockerfile at the pinned tag.
ABSL_TAG=${ABSL_TAG:-lts_2025_08_14}
GRPC_TAG=${GRPC_TAG:-v1.73.0}
NIXL_PREFIX=${NIXL_PREFIX:-/opt/nvidia/nvda_nixl}
ADIT_REPO=${ADIT_REPO:-https://github.com/scttfrdmn/adit.git}
ADIT_REF=${ADIT_REF:-main}
ADIT_USER=${ADIT_USER:-ubuntu}
ADIT_SRC_S3=${ADIT_SRC_S3-}
ADIT_SRC_REGION=${ADIT_SRC_REGION:-us-east-1}
SRC=/opt/adit-src
STATE=/var/lib/adit
mkdir -p "$STATE" "$SRC"
LOG=$STATE/install.log
exec > >(tee -a "$LOG") 2>&1

log() { echo "[$(date -u +%FT%TZ)] $*"; }
done_() { [[ -f $STATE/$1.done ]]; }
mark() { touch "$STATE/$1.done"; }
fail() { log "FAILED: $*"; exit 1; }

arch=$(uname -m)
# The AWS CLI's CRT transfer client opens a connection per part: on a p5en, fetching the 3 GB
# wheelhouse exceeded the default 1,024 open files (AWS_ERROR_MAX_FDS_EXCEEDED, #60 follow-up).
ulimit -n "$(ulimit -Hn)"
log "role=$ROLE arch=$arch nixl=$NIXL_TAG prefix=$NIXL_PREFIX"
if [[ -n $ADIT_SRC_S3 ]]; then
    miss=()
    for m in apt awscli efa absl grpc etcdcpp rust bgrun; do
        done_ "$m" || miss+=("$m")
    done
    (( ${#miss[@]} == 0 )) || fail "offline (ADIT_SRC_S3): the AMI lacks stages ${miss[*]}, which need the internet"
    log "offline: adit source from $ADIT_SRC_S3"
fi

if ! done_ apt; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || fail apt-get update
    apt-get install -y build-essential cmake meson ninja-build pkg-config git curl jq unzip \
        libhwloc-dev hwloc libnuma-dev libaio-dev libssl-dev libcurl4-openssl-dev \
        python3-pip python3-venv pybind11-dev libgflags-dev libgtest-dev clang libclang-dev \
        libprotobuf-dev libcpprest-dev etcd-server etcd-client autotools-dev automake libtool zlib1g-dev uuid-dev \
        linux-tools-common "linux-tools-$(uname -r)" numactl rdma-core ibverbs-utils \
        || fail apt-get install
    mark apt
fi

if ! done_ awscli; then
    if ! command -v aws >/dev/null; then
        a=$([[ $arch == aarch64 ]] && echo aarch64 || echo x86_64)
        curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$a.zip" -o /tmp/awscli.zip && unzip -q -o /tmp/awscli.zip -d /tmp && /tmp/aws/install --update || fail awscli
    fi
    mark awscli
fi

if ! done_ efa; then
    if [[ -x /opt/amazon/efa/bin/fi_info ]]; then
        log "EFA already installed (DLAMI)"
    else
        cd /tmp && curl -fsSL https://efa-installer.amazonaws.com/aws-efa-installer-latest.tar.gz | tar xz || fail efa download
        cd aws-efa-installer || fail efa dir
        # The Ubuntu AWS kernel ships the efa module; build it only if it is missing.
        kmod=""
        modinfo efa >/dev/null 2>&1 && kmod="--skip-kmod"
        ./efa_installer.sh -y $kmod --skip-limit-conf || fail efa_installer
    fi
    mark efa
fi
export PATH=/opt/amazon/efa/bin:$PATH

# The EFA installer's own limits file is skipped (--skip-limit-conf), which left memlock at the
# distro default (~15 GiB on c8gn) and refused registrations of >= 16 GiB (#19). Pinned memory
# for NIXL registration is unbounded by design; new login sessions pick this up.
if ! done_ memlock; then
    echo '* - memlock unlimited' >/etc/security/limits.d/90-adit-memlock.conf
    mark memlock
fi

CUDA=""
if [[ $ROLE == client ]]; then
    CUDA=$(ls -d /usr/local/cuda 2>/dev/null)
    [[ -n $CUDA ]] || fail "no /usr/local/cuda on a client box"
    # sudo resets PATH; NIXL's meson needs nvcc for its CUDA kernels.
    export PATH=$CUDA/bin:$PATH
fi

if ! done_ absl; then
    # A distro Abseil left installed makes NIXL's meson refuse (version mix); remove it first.
    apt-get remove -y --purge libabsl-dev libgrpc++-dev protobuf-compiler-grpc 2>/dev/null
    cd "$SRC" && rm -rf abseil-cpp && git clone -q --depth 1 -b "$ABSL_TAG" https://github.com/abseil/abseil-cpp.git || fail absl clone
    cmake -S abseil-cpp -B abseil-cpp/build -G Ninja -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=ON -DABSL_PROPAGATE_CXX_STD=ON -DABSL_ENABLE_INSTALL=ON && ninja -C abseil-cpp/build install || fail absl build
    ldconfig
    mark absl
fi

if ! done_ grpc; then
    cd "$SRC" && rm -rf grpc && git clone -q --recurse-submodules -b "$GRPC_TAG" --depth 1 --shallow-submodules https://github.com/grpc/grpc || fail grpc clone
    cmake -S grpc -B grpc/cmake/build -G Ninja -DgRPC_INSTALL=ON -DgRPC_BUILD_TESTS=OFF -DBUILD_SHARED_LIBS=ON \
        -DCMAKE_CXX_STANDARD=17 -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_PREFIX_PATH=/usr/local \
        -Dabsl_DIR=/usr/local/lib/cmake/absl -DgRPC_SSL_PROVIDER=package -DgRPC_ABSL_PROVIDER=package \
        -DgRPC_PROTOBUF_PROVIDER=module -DgRPC_ZLIB_PROVIDER=package && ninja -C grpc/cmake/build install || fail grpc build
    ldconfig
    mark grpc
fi

if ! done_ etcdcpp; then
    cd "$SRC" && rm -rf etcd-cpp-apiv3 && git clone -q https://github.com/etcd-cpp-apiv3/etcd-cpp-apiv3.git || fail etcd-cpp clone
    cd etcd-cpp-apiv3 && git checkout -q "$ETCD_CPP_REF" || fail etcd-cpp checkout
    sed -i '/^find_dependency(cpprestsdk)$/d' etcd-cpp-api-config.in.cmake
    cmake -B build -G Ninja -DBUILD_ETCD_CORE_ONLY=ON -DCMAKE_BUILD_TYPE=Release -DETCD_CMAKE_CXX_STANDARD=17 \
        -DCMAKE_PREFIX_PATH=/usr/local -DBUILD_ETCD_TESTS=OFF && ninja -C build install || fail etcd-cpp build
    ldconfig
    mark etcdcpp
fi

# The marker names the ref, so a box (or AMI) built at another NIXL rebuilds.
if ! done_ "nixl-$NIXL_REF"; then
    cd "$SRC" && rm -rf nixl && mkdir nixl && cd nixl || fail nixl dir
    opts=(-Dlibfabric_path=/opt/amazon/efa -Detcd_inc_path=/usr/local/include -Detcd_lib_path=/usr/local/lib
        -Dbuild_tests=false -Dbuild_examples=false --buildtype=release --prefix="$NIXL_PREFIX")
    if [[ -n $ADIT_SRC_S3 ]]; then
        # Staged with its meson subprojects already downloaded.
        aws s3 cp --only-show-errors "${ADIT_SRC_S3%/*}/nixl-$NIXL_REF/nixl.tar.gz" /tmp/nixl.tar.gz --region "$ADIT_SRC_REGION" &&
            tar xzf /tmp/nixl.tar.gz --strip-components=1 && rm -f /tmp/nixl.tar.gz || fail "nixl fetch (staged)"
        opts+=(--wrap-mode=nodownload)
    else
        git init -q && git remote add origin https://github.com/ai-dynamo/nixl.git &&
            git fetch -q --depth 1 origin "$NIXL_REF" && git checkout -q FETCH_HEAD || fail nixl fetch
    fi
    [[ -n $CUDA ]] && opts+=(-Dcudapath_inc="$CUDA/include" -Dcudapath_lib="$CUDA/lib64")
    meson setup build "${opts[@]}" || fail nixl meson
    ninja -C build install || fail nixl build
    echo "$NIXL_PREFIX/lib/$arch-linux-gnu" >/etc/ld.so.conf.d/nixl.conf
    echo "$NIXL_PREFIX/lib/$arch-linux-gnu/plugins" >>/etc/ld.so.conf.d/nixl.conf
    echo "$NIXL_PREFIX/lib" >>/etc/ld.so.conf.d/nixl.conf
    ldconfig
    cd benchmark/nixlbench || fail nixlbench dir
    bopts=(-Dnixl_path="$NIXL_PREFIX" -Detcd_inc_path=/usr/local/include -Detcd_lib_path=/usr/local/lib --prefix="$NIXL_PREFIX")
    [[ -n $ADIT_SRC_S3 ]] && bopts+=(--wrap-mode=nodownload)
    [[ -n $CUDA ]] && bopts+=(-Dcudapath_inc="$CUDA/include" -Dcudapath_lib="$CUDA/lib64")
    meson setup build "${bopts[@]}" || fail nixlbench meson
    ninja -C build install || fail nixlbench build
    ln -sf "$NIXL_PREFIX/bin/nixlbench" /usr/local/bin/nixlbench
    mark "nixl-$NIXL_REF"
fi
plugins=$(find "$NIXL_PREFIX" -name 'libplugin_LIBFABRIC*.so' | head -1)
[[ -n $plugins ]] || fail "NIXL LIBFABRIC plugin not built"

if ! done_ rust; then
    sudo -u "$ADIT_USER" -H bash -c 'curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal' || fail rustup
    mark rust
fi

if ! done_ bgrun; then
    cat >/usr/local/bin/bgrun <<'B'
#!/usr/bin/env bash
# bgrun [-o OUT] CMD...: run CMD detached, output to OUT (default /tmp/bgrun.out); poll with tail.
out=/tmp/bgrun.out
if [[ ${1-} == -o ]]; then out=$2; shift 2; fi
: >"$out"
nohup "$@" >>"$out" 2>&1 &
echo "bgrun pid=$! out=$out"
B
    chmod +x /usr/local/bin/bgrun
    mark bgrun
fi

# Path A and B tools on clients: s5cmd, and a Python env with CuPy, KvikIO, the S3 Connector for
# PyTorch, PyTorch and adit-py (the shared GPU oracle). Package names track the CUDA major version.
# hack/stage-wheels.sh installs the same list to build the offline wheelhouse: keep them in step.
if [[ $ROLE == client && -n $ADIT_SRC_S3 ]] && ! done_ pathtools; then
    cu=$(nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9]*\)\..*/\1/p')
    py=$(python3 -c 'import sys; print("%d%d" % sys.version_info[:2])')
    WH=${ADIT_WHEELS_S3:-${ADIT_SRC_S3%/*}/wheels-py$py-cu$cu}
    if aws s3 ls "$WH/requirements.txt" --region "$ADIT_SRC_REGION" >/dev/null 2>&1; then
        log "offline: path tools from $WH"
        rm -rf /opt/adit-wheels && aws s3 cp --recursive --only-show-errors "$WH" /opt/adit-wheels --region "$ADIT_SRC_REGION" || fail "wheelhouse fetch"
        command -v s5cmd >/dev/null || install -m 755 /opt/adit-wheels/s5cmd /usr/local/bin/s5cmd || fail s5cmd
        # Path C's file systems (staged by stage-wheels.sh under tools/), when present.
        if [[ -d /opt/adit-wheels/tools ]]; then
            dpkg -i /opt/adit-wheels/tools/*.deb >/dev/null 2>&1 || apt-get install -y -qq --no-download -f >/dev/null 2>&1 || fail "path C tools (dpkg)"
            command -v lith >/dev/null || install -m 755 /opt/adit-wheels/tools/lith /usr/local/bin/lith || fail lith
        fi
        python3 -m venv /opt/adit-venv || fail venv
        /opt/adit-venv/bin/pip install -q --no-index --find-links /opt/adit-wheels -r /opt/adit-wheels/requirements.txt || fail "pip (wheelhouse)"
        chown -R "$ADIT_USER" /opt/adit-venv
        mark pathtools
    else
        log "offline: no path tools in the AMI and no wheelhouse at $WH; skipping them and adit-py (path A/B and the Python oracle unavailable)"
    fi
elif [[ $ROLE == client ]] && ! done_ pathtools; then
    if ! command -v s5cmd >/dev/null; then
        v=2.3.0
        curl -fsSL "https://github.com/peak/s5cmd/releases/download/v$v/s5cmd_${v}_Linux-64bit.tar.gz" | tar xz -C /usr/local/bin s5cmd || fail s5cmd
    fi
    python3 -m venv /opt/adit-venv || fail venv
    V=/opt/adit-venv/bin/pip
    $V install -q --upgrade pip maturin patchelf || fail pip
    cu=$(nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9]*\)\..*/\1/p')
    $V install -q "cupy-cuda${cu}x" || $V install -q cupy-cuda12x || fail cupy
    $V install -q "kvikio-cu${cu}" || $V install -q kvikio-cu12 || fail kvikio
    $V install -q torch --index-url "https://download.pytorch.org/whl/cu${cu}0" || $V install -q torch || fail torch
    $V install -q s3torchconnector || fail s3torchconnector
    # Path F (#121): NIXL's OBJ (S3) plugin as published, at the release adit pins (NIXL_REF = v1.6.0).
    $V install -q "nixl-cu${cu}==1.6.0" || fail "nixl-cu${cu} (path F)"
    # R4's GPU consumer (bench/workloads/R4/kmer.py): nvCOMP's batched deflate.
    $V install -q "nvidia-libnvcomp-cu${cu}" || fail "nvidia-libnvcomp-cu${cu} (R4)"
    chown -R "$ADIT_USER" /opt/adit-venv
    mark pathtools
fi

# The adit workspace: always refreshed (code changes between runs; the toolchain does not).
frozen="" offline=false
if [[ -n $ADIT_SRC_S3 ]]; then
    log "building adit from $ADIT_SRC_S3"
    st=$(mktemp -d)
    for f in adit.tar.gz vendor.tar.gz cargo-config.toml; do
        aws s3 cp --only-show-errors "$ADIT_SRC_S3/$f" "$st/$f" --region "$ADIT_SRC_REGION" || fail "fetch $ADIT_SRC_S3/$f"
    done
    # The staged tree replaces the checkout but keeps target/ (incremental builds). It has no .git;
    # its commit is in COMMIT.
    mkdir -p "$SRC/adit" && find "$SRC/adit" -mindepth 1 -maxdepth 1 ! -name target -exec rm -rf {} +
    tar xzf "$st/adit.tar.gz" -C "$SRC" || fail "adit extract"
    rm -rf "$SRC/vendor" && tar xzf "$st/vendor.tar.gz" -C "$SRC" || fail "vendor extract"
    mkdir -p "$SRC/adit/.cargo" &&
        sed "s|^directory = .*|directory = \"$SRC/vendor\"|" "$st/cargo-config.toml" >"$SRC/adit/.cargo/config.toml" || fail "cargo config"
    rm -rf "$st"
    chown -R "$ADIT_USER" "$SRC/vendor"
    frozen=--frozen offline=true
else
    log "building adit $ADIT_REF"
    # A tree staged offline has no .git; clone afresh.
    if [[ ! -d $SRC/adit/.git ]]; then
        rm -rf "$SRC/adit"
        git clone -q "$ADIT_REPO" "$SRC/adit" || fail adit clone
    fi
    chown -R "$ADIT_USER" "$SRC/adit"
    sudo -u "$ADIT_USER" -H bash -c "cd $SRC/adit && git fetch -q origin && git checkout -q $ADIT_REF && git reset -q --hard origin/$ADIT_REF 2>/dev/null || git reset -q --hard $ADIT_REF" || fail adit checkout
fi
chown -R "$ADIT_USER" "$SRC/adit"
pkgs="-p adit-proxy"
[[ $ROLE == client ]] && pkgs="-p adit-client -p adit-proxy"
sudo -u "$ADIT_USER" -H bash -c "cd $SRC/adit && NIXL_PREFIX=$NIXL_PREFIX NIXL_NO_STUBS_FALLBACK=1 ~/.cargo/bin/cargo build --release $frozen $pkgs" || fail "adit build (real NIXL)"
if [[ $ROLE == client ]] && done_ pathtools; then
    # adit-py into the path-tools venv, against the real NIXL.
    rm -rf /tmp/adit-wheels
    sudo -u "$ADIT_USER" -H bash -c "cd $SRC/adit/crates/adit-py && NIXL_PREFIX=$NIXL_PREFIX NIXL_NO_STUBS_FALLBACK=1 CARGO_NET_OFFLINE=$offline PATH=\$HOME/.cargo/bin:\$PATH /opt/adit-venv/bin/maturin build -q --release --auditwheel skip -o /tmp/adit-wheels" || fail "adit-py build"
    /opt/adit-venv/bin/pip install -q --force-reinstall /tmp/adit-wheels/adit-*.whl || fail "adit-py install"
    # R1 (#137): vLLM pins its own torch, so it gets its own venv (/opt/r1-venv) from its own
    # wheelhouse (hack/stage-wheels.sh with R1=1: wheels-r1-py<XY>-cu<N>), with adit-py and the
    # adit_vllm plugin (bench/workloads/R1/adit_vllm, entry point vllm.general_plugins) in it.
    if [[ -n $ADIT_SRC_S3 ]]; then
        cu=$(nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9]*\)\..*/\1/p')
        py=$(python3 -c 'import sys; print("%d%d" % sys.version_info[:2])')
        R1WH=${ADIT_R1_WHEELS_S3:-${ADIT_SRC_S3%/*}/wheels-r1-py$py-cu$cu}
        if aws s3 ls "$R1WH/requirements.txt" --region "$ADIT_SRC_REGION" >/dev/null 2>&1; then
            rm -rf /opt/r1-wheels && aws s3 cp --recursive --only-show-errors "$R1WH" /opt/r1-wheels --region "$ADIT_SRC_REGION" || fail "R1 wheelhouse fetch"
            python3 -m venv /opt/r1-venv || fail "R1 venv"
            /opt/r1-venv/bin/pip install -q --no-index --find-links /opt/r1-wheels -r /opt/r1-wheels/requirements.txt || fail "pip (R1 wheelhouse)"
            /opt/r1-venv/bin/pip install -q --force-reinstall --no-deps /tmp/adit-wheels/adit-*.whl || fail "adit-py (R1 venv)"
            /opt/r1-venv/bin/pip install -q --no-index --no-build-isolation --no-deps "$SRC/adit/bench/workloads/R1/adit_vllm" || fail "adit_vllm (R1 venv)"
            chown -R "$ADIT_USER" /opt/r1-venv
            log "R1 venv: vllm $(/opt/r1-venv/bin/python -c 'import vllm; print(vllm.__version__)' 2>/dev/null)"
        else
            log "no R1 wheelhouse at $R1WH: R1 unavailable on this box"
        fi
    fi
fi
# Law 1 (#163): the counters' core-PMU fill events need system-wide perf, and the client AMI ships
# perf_event_paranoid=4. Set -1 now and, through /etc/sysctl.d, for later boots and baked AMIs.
sysctl -qw kernel.perf_event_paranoid=-1 || log "WARNING: perf_event_paranoid not set: fills will be n/a"
echo 'kernel.perf_event_paranoid = -1' >/etc/sysctl.d/90-adit-perf.conf
for b in adit-proxy adit-nixl-probe-init adit-get adit-load adit-nixl-probe-target adit-fetch-bench; do
    [[ -x $SRC/adit/target/release/$b ]] && ln -sf "$SRC/adit/target/release/$b" /usr/local/bin/$b
done

{
    echo "role=$ROLE"
    echo "arch=$arch"
    echo "kernel=$(uname -r)"
    echo "nixl=$NIXL_TAG"
    echo "etcd_cpp=$ETCD_CPP_REF"
    echo "absl=$ABSL_TAG"
    echo "grpc=$GRPC_TAG"
    echo "efa_installer=$(cat /opt/amazon/efa_installed_packages 2>/dev/null | grep -m1 -o 'EFA installer version: [0-9.]*' | awk '{print $4}')"
    echo "libfabric=$(fi_info --version 2>/dev/null | awk '/libfabric:/{print $2}')"
    echo "driver=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)"
    echo "cuda=$(nvcc --version 2>/dev/null | awk -F'release ' '/release/{print $2}' | cut -d, -f1)"
    echo "adit=$(cd $SRC/adit && { git rev-parse --short HEAD 2>/dev/null || cut -c1-7 COMMIT; })"
    echo "adit_src=${ADIT_SRC_S3:-git}"
    [[ $ROLE == client ]] && echo "pathtools=$(done_ pathtools && echo present || echo absent)"
    echo "memlock_new_sessions=$(sudo -u "$ADIT_USER" -i bash -c 'ulimit -l')"
    echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid)"
    echo "perf=$(perf --version 2>/dev/null | awk '{print $3}')"
} >"$STATE/versions"
cat "$STATE/versions"
log "install complete"
