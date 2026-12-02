#!/usr/bin/env bash
# Build the darwin-arm64 clang-p2996 archive natively on an Apple-silicon Mac
# and leave <out>/clang-p2996-<commit>-darwin-arm64.tar.zst plus its manifest.
#
#   build-darwin.sh [--work DIR] [--out DIR] [--jobs N] [--link-jobs N]
#                   [--flang-jobs N] [--configure-only]
#
# Needs: Xcode Command Line Tools (Apple clang, ld64, Python3.framework 3.9),
# cmake, ninja, swig, zstd, git and Python 3.11+ on PATH, and a code-signing
# identity for lldb's debugserver (see the README; name it with
# LLDB_CODESIGN_IDENTITY, default lldb_codesign). sccache is used when present.
# --work is kept between runs (sources, build tree, caches); default ./work-darwin.
set -euo pipefail
unset CDPATH
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work="$PWD/work-darwin" out="$PWD/out" jobs="$(sysctl -n hw.ncpu)" link_jobs=2 flang_jobs=2 configure_only=no
while [[ $# -gt 0 ]]; do
  case "$1" in
    --work)
      work="${2:?--work needs a value}"
      shift 2
      ;;
    --out)
      out="${2:?--out needs a value}"
      shift 2
      ;;
    --jobs)
      jobs="${2:?--jobs needs a value}"
      shift 2
      ;;
    --link-jobs)
      link_jobs="${2:?--link-jobs needs a value}"
      shift 2
      ;;
    --flang-jobs)
      flang_jobs="${2:?--flang-jobs needs a value}"
      shift 2
      ;;
    --configure-only)
      configure_only=yes
      shift
      ;;
    *) die "unknown argument $1" ;;
  esac
done

positive_int --jobs "$jobs"
positive_int --link-jobs "$link_jobs"
positive_int --flang-jobs "$flang_jobs"
[[ "$(uname -sm)" == "Darwin arm64" ]] || die "build-darwin.sh runs on an Apple-silicon Mac"
for tool in cmake ninja swig zstd git xcrun codesign; do
  command -v "$tool" >/dev/null || die "$tool not found on PATH"
done
identity="${LLDB_CODESIGN_IDENTITY:-lldb_codesign}"
identities="$(security find-identity -v -p codesigning)" || die "security find-identity failed"
grep -Fq "\"$identity\"" <<<"$identities" ||
  die "no valid code-signing identity '$identity' in the keychain (README: Code-signing identity for lldb)"

framework="$(pin darwin.python_framework)"
python="$framework/$(pin darwin.python_executable)"
[[ -x "$python" ]] || die "$python missing: run xcode-select --install"
sdk="$(xcrun --show-sdk-path)"
target="$(pin darwin.deployment_target)"
runtime_sdk="$(pin darwin.runtime_sdk)"
[[ -d "$runtime_sdk" ]] || die "$runtime_sdk missing: run xcode-select --install"

mkdir -p "$work" "$out"
# Absolute paths: CMake resolves a relative prefix or source dir against the build tree.
work="$(cd "$work" && pwd -P)" out="$(cd "$out" && pwd -P)"
[[ "$work" != *[[:space:]]* && "$work" != *,* ]] || die "--work must not contain whitespace or commas (LLVM's runtimes install script and the generated -Wl, driver configs cannot take them)"
[[ "$out/" != "$work/"* && "$work/" != "$out/"* ]] || die "--out and --work must not be inside one another"
# The build tree is keyed by the compiler in use: ninja does not notice a changed
# compiler at an unchanged path.
build="$work/build-$("$(xcrun -f clang)" --version | cksum | cut -d" " -f1)"
name="$ARCHIVE_STEM-darwin-arm64"
prefix="$work/prefix/$name"
lock_dir "$work/.lock" "$work"
# Snapshot what this build consumes; recorded only once the install passed smoke.
recipe_fp="$(recipe_fingerprint darwin)" || die "cannot read the recipe inputs"
prepare_sources "$work" "$HERE/patches/common" "$HERE/patches/darwin"

# sccache when present; otherwise clear any launcher cached in a reused build tree.
launcher=(-DCMAKE_C_COMPILER_LAUNCHER= -DCMAKE_CXX_COMPILER_LAUNCHER=)
if command -v sccache >/dev/null; then
  launcher=(-DCMAKE_C_COMPILER_LAUNCHER=sccache -DCMAKE_CXX_COMPILER_LAUNCHER=sccache)
fi

# The runtimes are configured with the same SDK, architecture and deployment
# target as the compilers; their rpath is relative to the installed binary.
rt_args="-DLLVM_INCLUDE_DOCS=OFF;-DCMAKE_OSX_ARCHITECTURES=arm64;-DCMAKE_OSX_DEPLOYMENT_TARGET=$target;-DCMAKE_OSX_SYSROOT=$sdk;-DCMAKE_INSTALL_RPATH=@loader_path/../lib"

load_common_cmake_args "$work" "$prefix"
# Python for lldb is the Command Line Tools framework (never a Homebrew or
# mise Python), found by root dir with frameworks disabled, and its directory
# is on the install rpath so liblldb loads it on any Mac with the tools.
nice -n 15 cmake -S "$work/src/llvm" -B "$build" "${COMMON_CMAKE_ARGS[@]}" \
  -DCMAKE_C_COMPILER="$(xcrun -f clang)" -DCMAKE_CXX_COMPILER="$(xcrun -f clang++)" \
  "${launcher[@]}" \
  -DCMAKE_DISABLE_PRECOMPILE_HEADERS=ON \
  -DCMAKE_OSX_ARCHITECTURES=arm64 "-DCMAKE_OSX_DEPLOYMENT_TARGET=$target" "-DCMAKE_OSX_SYSROOT=$sdk" \
  "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local" \
  "-DCMAKE_INSTALL_RPATH=@loader_path/../lib;$(dirname "$(dirname "$(dirname "$framework")")")" \
  "-DLLVM_ENABLE_RUNTIMES=libc;libunwind;libcxxabi;libcxx;compiler-rt;openmp;flang-rt" \
  "-DLLVM_TARGETS_TO_BUILD=AArch64;X86" \
  -DLLDB_USE_SYSTEM_DEBUGSERVER=OFF "-DLLDB_CODESIGN_IDENTITY=$identity" \
  "-DPython3_EXECUTABLE=$python" "-DPython3_ROOT_DIR=$framework" -DPython3_FIND_FRAMEWORK=NEVER \
  "-DSWIG_EXECUTABLE=$(command -v swig)" \
  -DLLDB_ENABLE_LUA=OFF -DMLIR_ENABLE_BINDINGS_PYTHON=OFF \
  -DLLVM_BUILD_LLVM_DYLIB=ON -DLLVM_LINK_LLVM_DYLIB=ON -DCLANG_LINK_CLANG_DYLIB=ON \
  -DLLVM_INSTALL_TOOLCHAIN_ONLY=OFF \
  -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF \
  -DLLVM_INCLUDE_DOCS=OFF \
  -DLIBCXX_INCLUDE_TESTS=OFF -DLIBCXXABI_INCLUDE_TESTS=OFF -DLIBUNWIND_INCLUDE_TESTS=OFF -DCOMPILER_RT_INCLUDE_TESTS=OFF \
  -DCOMPILER_RT_ENABLE_IOS=OFF -DCOMPILER_RT_ENABLE_WATCHOS=OFF -DCOMPILER_RT_ENABLE_TVOS=OFF -DCOMPILER_RT_ENABLE_XROS=OFF \
  -DLIBCXX_ENABLE_SHARED=ON -DLIBCXX_ENABLE_STATIC=ON -DLIBCXXABI_ENABLE_SHARED=ON -DLIBCXXABI_ENABLE_STATIC=ON \
  -DLIBUNWIND_ENABLE_SHARED=ON -DLIBUNWIND_ENABLE_STATIC=ON -DLIBCXXABI_USE_LLVM_UNWINDER=ON \
  -DCOMPILER_RT_BUILD_SANITIZERS=ON -DCOMPILER_RT_BUILD_PROFILE=ON \
  -DDARWIN_osx_ARCHS=arm64 -DDARWIN_osx_BUILTIN_ARCHS=arm64 "-DDARWIN_macosx_CACHED_SYSROOT=$sdk" \
  "-DRUNTIMES_CMAKE_ARGS=$rt_args" "-DBUILTINS_CMAKE_ARGS=$rt_args" \
  "-DLLVM_PARALLEL_COMPILE_JOBS=$jobs" "-DLLVM_PARALLEL_LINK_JOBS=$link_jobs" "-DFLANG_PARALLEL_COMPILE_JOBS=$flang_jobs"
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
nice -n 15 ninja -C "$build" -j"$jobs" install

# Installing rewrites debugserver's rpaths after it was signed, which breaks
# the signature: sign it again.
if [[ -f "$prefix/bin/debugserver" ]]; then
  codesign --force --sign "$identity" --preserve-metadata=identifier,entitlements,flags,runtime "$prefix/bin/debugserver"
fi

# Config files: a stable SDK path (present on every Mac with the Command Line
# Tools and in a Tart VM) and link-only rpaths relative to the config file, so
# an extracted archive finds its own libc++ and libunwind wherever it lives.
triple=arm64-apple-darwin
printf '%s\n' "-isysroot $runtime_sdk" >"$prefix/bin/$triple.cfg"
# Config files cannot test for -nostdlib, so -lunwind (which pairs the prefix's
# libc++ with its libunwind) goes only in the C++ driver's config: a C link,
# freestanding or not, never gets it.
printf '%s\n' "@$triple.cfg" '$-Wl,-L<CFGDIR>/../lib' '$-Wl,-rpath,<CFGDIR>/../lib' >"$prefix/bin/$triple-clang.cfg"
printf '%s\n' "@$triple.cfg" '$-Wl,-L<CFGDIR>/../lib' '$-Wl,-rpath,<CFGDIR>/../lib' '$-Wl,-lunwind' >"$prefix/bin/$triple-clang++.cfg"
# The flang driver does not search the compiler-rt directory, where libflang_rt lives.
clang_dir="$(cd "$prefix"/lib/clang/* && basename "$PWD")"
printf '%s\n' "@$triple.cfg" '$-Wl,-L<CFGDIR>/../lib' '$-Wl,-rpath,<CFGDIR>/../lib' \
  "\$-Wl,-L<CFGDIR>/../lib/clang/$clang_dir/lib/darwin" >"$prefix/bin/$triple-flang.cfg"

"$HERE/smoke.sh" "$prefix"
printf '%s\n' "$recipe_fp" >"$prefix.recipe-sha256"
RECIPE_WORK_LOCKED=1 "$HERE/pack.sh" darwin-arm64 "$prefix" "$out"
