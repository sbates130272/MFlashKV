#!/usr/bin/env bash
# Builds what a MFlashKV tree has that needs neither a GPU nor a NIC: the SSD
# target module against the headers of an Ubuntu kernel, and, where the tree
# has the HIP backend, its libraries and examples for each of HIP_ARCHS. Each
# HIP build that passes is also packed as a tarball.
#
# usage: build.sh SOURCE_DIR
# Runs as root in a rocm/dev-ubuntu-24.04 container. Environment:
#   ROCM_XIO_REF   rocm-xio commit to build against
#   HIP_ARCHS      GPU architectures to build the HIP backend for
#   CI_ARTIFACTS   where the packages go (default $CI_WORK/artifacts)
#   CI_SOURCE      what SOURCE_DIR holds, for the packages' manifests
# Writes one line per step to $CI_RESULTS (default ./results.tsv):
#   step<TAB>pass|fail|skip<TAB>detail
set -uo pipefail

src=$(realpath "${1:?usage: build.sh SOURCE_DIR}")
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
artifacts=${CI_ARTIFACTS:-$work/artifacts}
source_id=${CI_SOURCE:-unknown}
xio_ref=${ROCM_XIO_REF:?ROCM_XIO_REF is not set}
# MI200, MI300, MI350 and MI400.
archs=${HIP_ARCHS:-gfx90a gfx942 gfx950 gfx1250}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

packages() {
    apt-get update -q &&
        apt-get install -y -q --no-install-recommends build-essential git cmake ca-certificates \
            curl kmod libelf-dev libdrm-dev libibverbs-dev ibverbs-providers linux-headers-generic
}
export DEBIAN_FRONTEND=noninteractive
step packages "build tools and Ubuntu kernel headers" packages || exit 1

kdir=$(find /usr/src -maxdepth 1 -name 'linux-headers-*-generic' | sort -V | tail -n 1)
krel=${kdir#/usr/src/linux-headers-}

# ── The SSD target ───────────────────────────────────────────────────────
# OFED= builds against the kernel's own RDMA headers, which is all a
# container has.
target_build() {
    rm -rf "$work/target-$1" && cp -r "$src" "$work/target-$1" &&
        make -C "$work/target-$1/target" TRANSPORT="$1" OFED= KDIR="$kdir" &&
        test -f "$work/target-$1/target/mflashkv_target.ko"
}
step "target verbs" "TRANSPORT=verbs OFED=, kernel $krel" target_build verbs
if [ -f "$src/target/transport_none.h" ]; then
    step "target none" "TRANSPORT=none, kernel $krel" target_build none
else
    record "target none" skip "the tree has no TRANSPORT=none"
fi

# ── The HIP backend ──────────────────────────────────────────────────────
if [ ! -f "$src/src/hip/Makefile" ]; then
    record "hip" skip "the tree has no src/hip"
    exit "$failed"
fi
export PATH=/opt/rocm/bin:$PATH
hip_version=$(hipconfig --version 2>/dev/null || echo unknown)

# pack NAME ARCH ROOT LIBRARY NOTE [FILE...]: the libraries and programs of
# the directory under ROOT that holds LIBRARY, the FILEs, the tree's headers
# and a manifest, as $artifacts/NAME-ARCH.tar.gz.
pack() {
    local name=$1-$2 arch=$2 note=$5 from stage f
    from=$(find "$3" -name "$4" | head -n 1)
    if [ -z "$from" ]; then
        echo "no $4 under $3"
        return 1
    fi
    from=$(dirname "$from")
    shift 5
    stage=$work/pkg/$name
    rm -rf "$stage" && mkdir -p "$stage/lib" "$stage/bin" "$artifacts" &&
        cp -r "$src/include" "$stage/include" && cp "$src/LICENSE" "$stage/" || return 1
    for f in "$from"/* "$@"; do
        [ -f "$f" ] || continue
        case $f in
            *.a) cp "$f" "$stage/lib/" || return 1 ;;
            *.o | *.d) ;;
            *) if [ -x "$f" ]; then cp "$f" "$stage/bin/" || return 1; fi ;;
        esac
    done
    {
        echo "package: $name"
        echo "source: $source_id"
        echo "architecture: $arch"
        echo "hip: $hip_version"
        echo "$note"
        echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$stage/MANIFEST"
    tar -C "$work/pkg" -czf "$artifacts/$name.tar.gz" "$name" && tar -tzf "$artifacts/$name.tar.gz"
}

xio_fetch() {
    rm -rf "$work/rocm-xio" && git init -q "$work/rocm-xio" &&
        git -C "$work/rocm-xio" fetch -q --depth 1 https://github.com/ROCm/rocm-xio.git "$xio_ref" &&
        git -C "$work/rocm-xio" checkout -q FETCH_HEAD
}
step "rocm-xio fetch" "ROCm/rocm-xio ${xio_ref:0:7}" xio_fetch || exit 1

# MFlashKV's HIP Makefile reads the provider defines from this build's
# CMakeCache.txt, so each architecture gets a build of its own.
xio_build() {
    cmake -S "$work/rocm-xio" -B "$work/xio-$1" -DROCM_PATH=/opt/rocm -DOFFLOAD_ARCH="$1" \
        -DGDA_MLX5=ON -DBUILD_CLIENTS=OFF -DBUILD_TESTING=OFF &&
        cmake --build "$work/xio-$1" --target rocm-xio -j "$(nproc)"
}
xio_providers() {
    sed -n 's/^\(GDA_[A-Z0-9]*\):BOOL=ON$/\1/p' "$work/xio-$1/CMakeCache.txt" | tr '\n' ' '
}
# The examples link rocm-xio's device code, so its library goes in the package.
hip_build() {
    make -C "$work/hip-$1" -j "$(nproc)" hip XIO="$work/rocm-xio" XIO_BUILD="$work/xio-$1" ARCH="$1" &&
        pack mflashkv-hip "$1" "$work/hip-$1/build/hip" libmflashkv_hip.a \
            "rocm-xio: $xio_ref, providers $(xio_providers "$1")" "$work/xio-$1/librocm-xio.a"
}
# Local NVMe links alone, which need no rocm-xio.
hip_local_build() {
    make -C "$work/hip-$1" -j "$(nproc)" hip-local ARCH="$1" &&
        pack mflashkv-hip-local "$1" "$work/hip-$1/build/hip-local" libmflashkv_hip.a "rocm-xio: none"
}
lru_build() {
    make -C "$work/hip-$1" -j "$(nproc)" lru-hip ARCH="$1" &&
        pack mflashkv-lru-hip "$1" "$work/hip-$1/build/lru" libmflashkv_lru_hip.a "rocm-xio: none"
}
for arch in $archs; do
    if ! { rm -rf "$work/hip-$arch" && cp -r "$src" "$work/hip-$arch"; }; then
        record "hip $arch" fail "could not copy the tree"
        failed=1
        continue
    fi
    if grep -qs LOCAL_ONLY "$src/src/hip/Makefile"; then
        step "hip-local $arch" "library, examples and package, no rocm-xio, HIP $hip_version" hip_local_build "$arch"
    fi
    if [ -f "$src/lru/hip/Makefile" ]; then
        step "lru-hip $arch" "library, test and package, HIP $hip_version" lru_build "$arch"
    fi
    step "rocm-xio $arch" "library only, mlx5 provider, HIP $hip_version" xio_build "$arch" || continue
    step "hip $arch" "library, examples and package, HIP $hip_version" hip_build "$arch"
done
if compgen -G "$artifacts/*.tar.gz" > /dev/null; then
    (cd "$artifacts" && sha256sum -- *.tar.gz > SHA256SUMS)
fi
exit "$failed"
