#!/usr/bin/env bash
# Smoke-test an installed or extracted clang-p2996 prefix (Linux or macOS).
#
#   smoke.sh <prefix> [include-what-you-use version]
#
# Run it on the install tree after a build, and again on the extracted archive
# (ideally on another machine) to prove the tree relocates: the clang config
# files must find the prefix's own libc++, libc++abi and libunwind without
# SDKROOT, LD_LIBRARY_PATH or any rpath flag on the command line. It needs only
# this directory's smoke.cpp (and pins.toml, if no version is given), not Python.
set -euo pipefail
unset CDPATH
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

prefix="$(cd "${1:?prefix}" && pwd -P)"
bin="$prefix/bin"
iwyu_version="${2:-$(sed -n '/^\[iwyu\]/,/^\[/s/^version *= *"\(.*\)"/\1/p' "$HERE/pins.toml")}"
[[ -n "$iwyu_version" ]] || {
  echo "FAIL: no include-what-you-use version" >&2
  exit 1
}
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unset SDKROOT LD_LIBRARY_PATH DYLD_LIBRARY_PATH
cd "$work"

failed=0
check() { # <label> <function>
  if "$2" >"$work/check.log" 2>&1; then
    echo "smoke PASS: $1"
  else
    echo "smoke FAIL: $1" >&2
    tail -20 "$work/check.log" >&2
    failed=1
  fi
}

# Each check is one && chain: errexit is off while `if` runs a function, so a
# failing step in the middle must fail the chain, not be skipped.
reflection() {
  "$bin/clang++" -std=c++26 -freflection-latest "$HERE/smoke.cpp" -o refl && ./refl
}
own_libcxx() { # the binary must find the prefix's libc++ (rpath on macOS, ldd on Linux)
  local loaded
  if [[ "$(uname -s)" == Darwin ]]; then
    # The SDK's libc++ has an absolute install name, so an @rpath/libc++ load
    # can only resolve to a directory on the binary's rpath: require that
    # directory to be the prefix's.
    local deps cmds
    deps="$(otool -L ./refl)" && grep -q '@rpath/libc++\.1\.dylib' <<<"$deps" || return 1
    cmds="$(otool -l ./refl)" || return 1
    loaded="$(grep -A2 LC_RPATH <<<"$cmds" | grep -m1 ' path ')"
  else
    # libc++ must be loaded; libc++abi and libunwind, when loaded, must be the
    # prefix's too, or a host copy could mask an incomplete archive.
    local lib line libs
    libs="$(ldd ./refl)" || return 1 # captured once: no SIGPIPE from an early grep exit
    loaded="$(grep -m1 'libc++\.so' <<<"$libs")" || return 1
    for lib in 'libc++abi\.so' 'libunwind\.so'; do
      line="$(grep -m1 "$lib" <<<"$libs" || true)"
      [[ -z "$line" || "$line" == *"$prefix/"* ]] || return 1
    done
  fi && echo "$loaded" && [[ "$loaded" == *"$prefix/"* ]]
}
freestanding_c() { # a -nostdlib C link must not gain libunwind from the driver config
  [[ "$(uname -s)" == Darwin ]] || return 0
  printf 'int main(void) { return 0; }\n' >fs.c &&
    "$bin/clang" -nostdlib fs.c -lSystem -o fs &&
    deps="$(otool -L fs)" && ! grep -q libunwind <<<"$deps"
}
asan() {
  printf 'int main() { int *p = new int[2]; delete[] p; return p[1]; }\n' >uaf.cpp &&
    "$bin/clang++" -fsanitize=address uaf.cpp -o uaf &&
    ! ./uaf 2>asan.txt &&
    grep -q heap-use-after-free asan.txt
}
ubsan() {
  printf '#include <climits>\nint main(int argc, char**) { int x = INT_MAX; x += argc; return x == 0; }\n' >ub.cpp &&
    "$bin/clang++" -fsanitize=undefined -fno-sanitize-recover=all ub.cpp -o ub &&
    ! ./ub 2>ubsan.txt &&
    grep -q 'signed integer overflow' ubsan.txt
}
iostream() {
  printf '#include <iostream>\nint main() { std::cout << "iostream ok\\n"; }\n' >io.cpp &&
    "$bin/clang++" -std=c++26 io.cpp -o io &&
    out="$(./io)" && grep -qx 'iostream ok' <<<"$out"
}
iwyu() {
  local out
  out="$("$bin/include-what-you-use" --version)" || return 1
  grep -E "(^| )${iwyu_version//./\\.}( |\$)" <<<"$out"
}
tools() {
  "$bin/clangd" --version &&
    "$bin/clang-tidy" --version &&
    "$bin/clang-format" --version &&
    "$bin/mlir-opt" --version &&
    "$bin/llvm-bolt" --version
}
lldb_python() { # liblldb's embedded Python must load and run
  local out
  out="$("$bin/lldb" -b -o 'script print(1 + 1)' </dev/null)" && grep -qx 2 <<<"$out"
}
flang() {
  printf 'program p\nprint *, "flang ok"\nend program\n' >fl.f90 &&
    "$bin/flang" fl.f90 -o fl &&
    out="$(./fl)" && grep -q 'flang ok' <<<"$out"
}

echo "prefix: $prefix"
version="$("$bin/clang++" --version)"
head -1 <<<"$version"
check "reflection (-freflection-latest) builds and runs" reflection
check "the program's rpath points into the prefix" own_libcxx
check "a freestanding -nostdlib C link has no libunwind" freestanding_c
check "AddressSanitizer reports a heap-use-after-free" asan
check "UBSan reports a signed overflow" ubsan
check "<iostream> program builds and runs" iostream
check "include-what-you-use reports $iwyu_version" iwyu
check "clangd, clang-tidy, clang-format, mlir-opt, llvm-bolt run" tools
check "lldb runs embedded Python" lldb_python
check "flang builds and runs a program" flang
[[ $failed -eq 0 ]] || exit 1
echo "smoke OK"
