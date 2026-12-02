#!/usr/bin/env bash
# Runs inside the build container (started by build-linux.sh): fetch and patch
# the sources, configure, build, install, smoke-test, pack and write the
# manifest. Directories: /work (sources, build tree, sccache; kept between runs),
# /out (the archive and manifest), /recipe (this directory, read-only).
#
#   container-build.sh --jobs N --link-jobs N --flang-jobs N [--configure-only]
#
# flang's own compiles take several GB of memory each, so --flang-jobs is
# capped separately from --jobs.
set -euo pipefail
unset CDPATH

# shellcheck source=lib.sh
source /recipe/lib.sh

jobs="" link_jobs="" flang_jobs="" configure_only=no
while [[ $# -gt 0 ]]; do
  case "$1" in
    --jobs)
      jobs="$2"
      shift 2
      ;;
    --link-jobs)
      link_jobs="$2"
      shift 2
      ;;
    --flang-jobs)
      flang_jobs="$2"
      shift 2
      ;;
    --configure-only)
      configure_only=yes
      shift
      ;;
    *) die "unknown argument $1" ;;
  esac
done
: "${jobs:?--jobs}" "${link_jobs:?--link-jobs}" "${flang_jobs:?--flang-jobs}"

work=/work out=/out
# The build tree is keyed by the build image (set by build-linux.sh): ninja does
# not notice a changed compiler at an unchanged path. sccache stays shared.
build="$work/build-${BUILD_KEY:?BUILD_KEY}"
export HOME="$work/home" SCCACHE_DIR="$work/sccache" SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-40G}"
mkdir -p "$HOME" "$out"

case "$(uname -m)" in
  x86_64) arch=amd64 target=X86 ;;
  aarch64) arch=arm64 target=AArch64 ;;
  *) die "unsupported machine $(uname -m)" ;;
esac
platform="linux-$arch"
name="$ARCHIVE_STEM-$platform"
prefix="$work/prefix/$name"

lock_dir "$work/.lock" "$work"
# Snapshot what this build consumes; recorded only once the install passed smoke.
recipe_fp="$(recipe_fingerprint linux)" || die "cannot read the recipe inputs"
prepare_sources "$work" /recipe/patches/common /recipe/patches/linux

sccache --start-server >/dev/null 2>&1 || true
sccache --zero-stats >/dev/null

# One native LLVM target, taken from the machine, plus NVPTX for OpenMP GPU
# offload (offload builds its NVPTX device runtime only when NVPTX is a target).
# The runtimes offload, openmp and flang-rt build against libstdc++: their
# sources set no C++ library and nothing orders them after libc++'s headers, so
# with the libc++ default they race them.
load_common_cmake_args "$work" "$prefix"
cmake -S "$work/src/llvm" -B "$build" "${COMMON_CMAKE_ARGS[@]}" \
  -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ -DLLVM_USE_LINKER=lld \
  -DCMAKE_C_COMPILER_LAUNCHER=sccache -DCMAKE_CXX_COMPILER_LAUNCHER=sccache \
  "-DLLVM_ENABLE_RUNTIMES=libc;libunwind;libcxxabi;libcxx;compiler-rt;openmp;offload;flang-rt" \
  "-DLLVM_TARGETS_TO_BUILD=$target;NVPTX" \
  -DRUNTIMES_CMAKE_ARGS=-DCMAKE_CXX_FLAGS=-stdlib=libstdc++ \
  -DPython3_EXECUTABLE=/usr/bin/python3 \
  "-DFLANG_PARALLEL_COMPILE_JOBS=$flang_jobs" \
  "-DLLVM_PARALLEL_LINK_JOBS=$link_jobs"
if [[ "$configure_only" == yes ]]; then
  echo "configured (stopping: --configure-only)"
  exit 0
fi

# A fresh prefix, so nothing from an earlier configuration is packed. Only a
# real directory this script made is removed, never one behind a symlink.
[[ ! -L "$work/prefix" && ! -L "$prefix" ]] || die "$work/prefix must not be a symlink"
# This exact prefix is deleted only if this recipe created it (marker inside it),
# so a toolchain someone installed or extracted by hand is never removed.
[[ ! -e "$prefix" || -f "$prefix/.recipe-owned" ]] ||
  die "$prefix exists but was not created by this recipe: move it or use a fresh --work"
mkdir -p "$work/prefix"
rm -f "$prefix.recipe-sha256" # no record while the install is incomplete
rm -rf "$prefix"
mkdir -p "$prefix"
: >"$prefix/.recipe-owned"
# Nested builtins/runtimes builds are separate cmake --build runs: pass the limit on.
export CMAKE_BUILD_PARALLEL_LEVEL="$jobs"
ninja -C "$build" -j"$jobs" install
sccache --show-stats
write_linux_cfg_files "$prefix" "$("$prefix/bin/clang" -print-target-triple)"

"$HERE/smoke.sh" "$prefix"
printf '%s\n' "$recipe_fp" >"$prefix.recipe-sha256"
RECIPE_WORK_LOCKED=1 "$HERE/pack.sh" "$platform" "$prefix" "$out"
