#!/usr/bin/env bash
# Shared helpers for the clang-p2996 recipe; sourced by the build scripts.
# shellcheck shell=bash

unset CDPATH DESTDIR # DESTDIR would redirect the install away from the checked prefix
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PINS="$HERE/pins.toml"

die() {
  echo "FAIL: $*" >&2
  exit 1
}

python3 -I -c 'import tomllib' 2>/dev/null || die "python3 3.11+ (tomllib) must be first on PATH"

# pin <dotted.key>: print a value from pins.toml (arrays are space-joined).
pin() {
  python3 -I -c '
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    v = tomllib.load(f)
for k in sys.argv[2].split("."):
    v = v[k]
print(" ".join(v) if isinstance(v, list) else v)' "$PINS" "$1"
}

# Names derived from the pins: archive and top-level directory are both
# clang-p2996-<first 8 of the commit>-<platform>.
COMMIT="$(pin source.commit)"
IWYU_COMMIT="$(pin iwyu.commit)"
TOOL="$(pin tool.name)"
ARCHIVE_STEM="$TOOL-${COMMIT:0:8}"
export ARCHIVE_STEM

# lock_dir <dir> <what>: take an exclusive lock (a directory) until this
# process exits, so two builds cannot share a work or output directory.
_LOCK_DIRS=()
lock_dir() {
  mkdir "$1" 2>/dev/null || die "$2 is in use by another build (remove $1 if none is running)"
  _LOCK_DIRS+=("$1")
  trap 'rm -rf "${_LOCK_DIRS[@]}"' EXIT
}

# positive_int <option> <value>: a plain decimal integer >= 1.
positive_int() {
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "$1 needs a positive whole number, got '$2'"
}

# fetch_pinned <dir> <repository> <commit> [patch...]: leave <dir> at exactly
# that commit plus the patches. A missing <dir> is built in a uniquely named
# sibling and moved into place only when complete, so an interrupted run is
# retried by running again.
fetch_pinned() {
  local dir="$1" repo="$2" commit="$3" tmp
  shift 3
  [[ ! -e "$dir" || -d "$dir/.git" ]] || die "$dir exists but is not a git checkout: remove it or use a fresh --work"
  if [[ ! -d "$dir/.git" ]]; then
    tmp="$(mktemp -d "$dir.partial.XXXXXX")" || die "cannot create a staging directory next to $dir"
    # Explicit exits: errexit is off inside a subshell that an `if` tests.
    if ! (
      git init -q "$tmp" || exit 1
      git -C "$tmp" fetch -q --depth 1 "$repo" "$commit" || exit 1
      git -C "$tmp" checkout -q FETCH_HEAD || exit 1
      for patch in "$@"; do
        git -C "$tmp" apply --unidiff-zero "$patch" || exit 1
        echo "applied $(basename "$patch")"
      done
    ); then
      rm -rf "$tmp"
      die "could not prepare $dir from $repo at $commit"
    fi
    chmod 755 "$tmp"
    mv "$tmp" "$dir"
  fi
  [[ "$(git -C "$dir" rev-parse HEAD)" == "$commit" ]] || die "$dir is not at $commit"
}

# prepare_sources <work dir> <patch dir>...
# Leaves <work>/src at the pinned p2996 commit plus exactly the patches in the
# given directories (applied in order, each directory's *.patch sorted), and
# <work>/iwyu at the unpatched IWYU commit. A reused tree is checked, not
# trusted: LLVM_FORCE_VC_REVISION stamps the commit into `--version`, so the
# tree must be that commit plus those patches or the build stops.
prepare_sources() {
  local work="$1" p f idx want have status
  shift
  local -a patches=()
  for p in "$@"; do
    for f in "$p"/*.patch; do
      [[ -e "$f" ]] || die "no patches in $p"
      patches+=("$f")
    done
  done
  mkdir -p "$work"
  fetch_pinned "$work/src" "$(pin source.repository)" "$COMMIT" "${patches[@]}"
  # Expected tree: the commit plus the patches, built in a scratch index.
  # Actual tree: everything in the working directory.
  idx="$(mktemp -d)"
  GIT_INDEX_FILE="$idx/want" git -C "$work/src" read-tree "$COMMIT"
  for p in "${patches[@]}"; do
    GIT_INDEX_FILE="$idx/want" git -C "$work/src" apply --cached --unidiff-zero "$p"
  done
  GIT_INDEX_FILE="$idx/have" git -C "$work/src" read-tree "$COMMIT"
  GIT_INDEX_FILE="$idx/have" git -C "$work/src" add -A
  want="$(GIT_INDEX_FILE="$idx/want" git -C "$work/src" write-tree)"
  have="$(GIT_INDEX_FILE="$idx/have" git -C "$work/src" write-tree)"
  rm -rf "$idx"
  [[ "$want" == "$have" ]] || die "$work/src differs from $COMMIT plus the ${#patches[@]} patches"

  fetch_pinned "$work/iwyu" "$(pin iwyu.repository)" "$IWYU_COMMIT" >/dev/null
  # Untracked files of any kind, and ignored mapping files (*.imp are installed).
  status="$(git -C "$work/iwyu" status --porcelain --untracked-files=all)" || die "git cannot read $work/iwyu"
  status+="$(git -C "$work/iwyu" ls-files --others --ignored --exclude-standard -- "*.imp")" || die "git cannot read $work/iwyu"
  [[ -z "$status" ]] || die "$work/iwyu is not a clean checkout of $IWYU_COMMIT"
}

# load_common_cmake_args <work dir> <install prefix>
# Fills the array COMMON_CMAKE_ARGS with the arguments every platform shares.
# (A loop, not mapfile, so it also runs under macOS's bash 3.2.)
load_common_cmake_args() {
  local a
  COMMON_CMAKE_ARGS=()
  while IFS= read -r a; do COMMON_CMAKE_ARGS+=("$a"); done < <(
    printf '%s\n' \
      -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      "-DCMAKE_INSTALL_PREFIX=$2" \
      "-DLLVM_ENABLE_PROJECTS=clang;clang-tools-extra;lld;lldb;mlir;polly;bolt;flang" \
      -DLLVM_EXTERNAL_PROJECTS=iwyu \
      "-DLLVM_EXTERNAL_IWYU_SOURCE_DIR=$1/iwyu" \
      -DIWYU_RESOURCE_RELATIVE_TO=iwyu \
      -DLLVM_ENABLE_ASSERTIONS=ON \
      -DLIBCXX_HARDENING_MODE=extensive \
      -DLLVM_INSTALL_UTILS=ON \
      -DLLDB_ENABLE_PYTHON=ON \
      -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
      -DCLANG_DEFAULT_CXX_STDLIB=libc++ \
      -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
      -DCLANG_INCLUDE_TESTS=OFF \
      "-DLLVM_FORCE_VC_REPOSITORY=$(pin source.repository)" \
      "-DLLVM_FORCE_VC_REVISION=$COMMIT"
  )
}

# write_linux_cfg_files <prefix> <triple>
# Clang config files next to the driver. Clang adds no rpath for its own
# runtimes, so without them a program finds the system libc++ (or no libunwind)
# at run time. Link-only (`$`), relative to the config file (<CFGDIR>), so the
# install can move. Linux writes <triple>-<driver>.cfg for clang, clang++ and
# flang; build-darwin.sh writes its own because it also sets the SDK.
write_linux_cfg_files() {
  local prefix="$1" triple="$2" drv
  for drv in clang clang++ flang; do
    printf '%s\n' "\$-Wl,-rpath,<CFGDIR>/../lib/$triple" >"$prefix/bin/$triple-$drv.cfg"
  done
}

# recipe_fingerprint <os>: digest of the inputs a build consumed (pins.toml and
# the build scripts and Dockerfile for <os>, and the common plus <os> patches). The build scripts record it beside the prefix
# and pack.sh refuses a prefix whose record is missing or stale, so a manifest
# never attributes new pins to binaries built from old ones.
recipe_fingerprint() {
  local build_files=("$HERE/lib.sh")
  case "$1" in
    linux) build_files+=("$HERE/Dockerfile" "$HERE/build-linux.sh" "$HERE/container-build.sh") ;;
    darwin) build_files+=("$HERE/build-darwin.sh") ;;
  esac
  cat "$HERE/pins.toml" "${build_files[@]}" "$HERE"/patches/common/*.patch "$HERE/patches/$1"/*.patch |
    python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}
