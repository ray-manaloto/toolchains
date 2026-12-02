#!/usr/bin/env bash
# Pack an installed prefix into the archive publish.yml signs, then write its manifest.
#
#   pack.sh <platform> <prefix> <out dir>      platform: linux-amd64 | linux-arm64 | darwin-arm64
#
# Layout (what packslip downloads and unpacks): <out>/clang-p2996-<commit8>-<platform>.tar.zst,
# one top-level directory with the same stem, entries owned by root:root (uid/gid 0).
# publish.yml picks archives by the `-<platform>.tar.zst` suffix. Needs tar and zstd.
set -euo pipefail
unset CDPATH
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

platform="${1:?platform}" prefix="${2:?prefix}" out="${3:?out dir}"
case "$platform" in
  linux-amd64 | linux-arm64 | darwin-arm64) ;;
  *) die "unknown platform $platform" ;;
esac
stem="$ARCHIVE_STEM-$platform"
[[ -d "$prefix" ]] || die "$prefix is not a directory"
prefix="$(cd "$prefix" && pwd -P)"
[[ "$(basename "$prefix")" == "$stem" ]] || die "prefix directory must be named $stem, got $(basename "$prefix")"
[[ -x "$prefix/bin/clang" ]] || die "$prefix is not an install prefix"
# Hold the build's work lock from validation through archiving so a rebuild cannot
# replace the prefix underneath; a build that already holds it sets RECIPE_WORK_LOCKED.
work_dir="$(dirname "$(dirname "$prefix")")"
if [[ -z "${RECIPE_WORK_LOCKED:-}" && "$(basename "$(dirname "$prefix")")" == prefix ]]; then
  lock_dir "$work_dir/.lock" "$work_dir"
fi
recipe_os="${platform%%-*}"
want="$(recipe_fingerprint "$recipe_os")" || die "cannot read the recipe inputs"
have="$(cat "$prefix.recipe-sha256" 2>/dev/null)" || have=""
[[ -n "$have" && "$have" == "$want" ]] ||
  die "$prefix was not built by this version of the recipe (pins or patches changed, or no record): rebuild it"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
[[ "$out/" != "$prefix/"* ]] || die "the output directory must not be inside the prefix"
lock_dir "$out/.pack-$stem.lock" "$out/$stem"
stage="$(mktemp -d "$out/.stage.XXXXXX")"
trap 'rm -rf "$stage" "${_LOCK_DIRS[@]}"' EXIT
archive="$stage/$stem.tar.zst"

if [[ "$(tar --version 2>&1)" == *'GNU tar'* ]]; then
  owner=(--sort=name --owner=0 --group=0 --numeric-owner)
else # bsdtar (macOS); COPYFILE_DISABLE keeps AppleDouble ._ files out
  owner=(--uid 0 --gid 0 --uname root --gname root --numeric-owner)
  export COPYFILE_DISABLE=1
fi
tar -C "$(dirname "$prefix")" "${owner[@]}" --exclude "$stem/.recipe-owned" -cf - "$stem" | zstd -19 -T0 -q -f -o "$archive"

# The archive is the unit that gets signed: check it before anything uploads it,
# and only then replace the files a previous run left in <out>.
RECIPE_SHA256="$want" python3 -I "$HERE/manifest.py" "$platform" "$archive" "$stage/$stem.manifest.json"
[[ ! -d "$out/$stem.tar.zst" && ! -d "$out/$stem.manifest.json" ]] || die "$out/$stem.tar.zst or its manifest is a directory"
rm -f "$out/$stem.manifest.json" # an interrupted replace leaves no manifest, never a stale one
mv -f "$archive" "$out/$stem.tar.zst"
mv -f "$stage/$stem.manifest.json" "$out/$stem.manifest.json"
ls -l "$out/$stem.tar.zst" "$out/$stem.manifest.json"
