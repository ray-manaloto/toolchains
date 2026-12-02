#!/usr/bin/env bash
# Build the Linux clang-p2996 archive for the machine's own architecture
# (amd64 or arm64) in a container, and leave <out>/clang-p2996-<commit>-linux-<arch>.tar.zst
# plus its manifest. Needs docker, git and Python 3.11+ on the host.
#
#   build-linux.sh [--work DIR] [--out DIR] [--jobs N] [--link-jobs N]
#                  [--flang-jobs N] [--memory SIZE] [--configure-only]
#
# --work   kept between runs: sources, build tree and the sccache cache (default ./work-linux)
# --out    where the archive and manifest land (default ./out)
# --memory docker --memory limit (also sets --memory-swap), e.g. 14g
# The docker daemon must share this machine's filesystem (Docker Desktop, Colima,
# OrbStack, native); for a remote daemon run this script on that host.
set -euo pipefail
unset CDPATH
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work="$PWD/work-linux" out="$PWD/out" memory="" configure_only=""
jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
link_jobs=4 flang_jobs=""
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
    --memory)
      memory="${2:?--memory needs a value}"
      shift 2
      ;;
    --configure-only)
      configure_only=--configure-only
      shift
      ;;
    *) die "unknown argument $1" ;;
  esac
done
positive_int --jobs "$jobs"
positive_int --link-jobs "$link_jobs"
flang_jobs="${flang_jobs:-$((jobs / 4 > 0 ? jobs / 4 : 1))}"
positive_int --flang-jobs "$flang_jobs"

case "$(docker version --format '{{.Server.Arch}}')" in
  amd64 | x86_64) arch=amd64 ;;
  arm64 | aarch64) arch=arm64 ;;
  *) die "unsupported docker server architecture" ;;
esac
image="clang-p2996-build:$arch"
mkdir -p "$work" "$out"
# Absolute paths: docker reads a bare name as a volume, and bind mounts need them.
work="$(cd "$work" && pwd -P)" out="$(cd "$out" && pwd -P)"
[[ "$out/" != "$work/"* && "$work/" != "$out/"* ]] || die "--out and --work must not be inside one another"

# Pins come from pins.toml; the Dockerfile holds none.
iid="$(mktemp -t clang-p2996-iid.XXXXXX)"
trap 'rm -f "$iid"' EXIT
docker build --load --platform "linux/$arch" -t "$image" --iidfile "$iid" \
  --build-arg "BASE_IMAGE=$(pin bootstrap.image)" \
  --build-arg "LLVM_VER=$(pin bootstrap.llvm_version)" \
  --build-arg "LLVM_ASSET=$(pin "bootstrap.llvm_$arch.asset")" \
  --build-arg "LLVM_SHA256=$(pin "bootstrap.llvm_$arch.sha256")" \
  - <"$HERE/Dockerfile" # no build context: the Dockerfile copies nothing from it

limits=()
[[ -z "$memory" ]] || limits=(--memory "$memory" --memory-swap "$memory")
# container=docker marks the environment for the tools inside; no extra privileges.
# Run the image id this invocation built, not the tag another build may move.
image_id="$(cat "$iid")"
[[ "$image_id" == sha256:* ]] || die "docker build did not report an image id"
docker run --platform "linux/$arch" --rm --init -e container=docker -e "BUILD_KEY=${image_id#sha256:}" ${limits[@]+"${limits[@]}"} \
  --user "$(id -u):$(id -g)" \
  -v "$work:/work" -v "$out:/out" -v "$HERE:/recipe:ro" \
  "$image_id" /recipe/container-build.sh \
  --jobs "$jobs" --link-jobs "$link_jobs" --flang-jobs "$flang_jobs" ${configure_only:+"$configure_only"} \
  </dev/null
