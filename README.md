# toolchains

Prebuilt C++26 toolchains for the [dotfiles-v2](https://github.com/ray-manaloto/dotfiles-v2) environments: the Mac host, the Tart VM, and the Ubuntu dev containers on the Mac and on a remote Linux host.

- **Built locally.** The owner's machines build each archive with the recipe in [`clang-p2996/`](clang-p2996): linux-amd64 on a remote Linux host, darwin-arm64 and linux-arm64 on the Mac. Each archive is uploaded to a draft release.
- **Signed here.** [`publish.yml`](.github/workflows/publish.yml) compiles nothing. It signs a [packslip](https://packslip.dev) bundle with this workflow's identity, attests the archives, and publishes the release.
- **Installed with mise.**

  ```toml
  [tools]
  "packslip:github.com/ray-manaloto/toolchains/clang-p2996" = "21.20261103.0"
  ```

  mise verifies the signer and each download's digest before installing.

| Tool | Upstream | Version scheme |
|---|---|---|
| clang-p2996 | [bloomberg/clang-p2996](https://github.com/bloomberg/clang-p2996) (P2996 reflection), with libc++ and compiler-rt (sanitizers, profile) | `<llvm-major>.<upstream commit date>.<rebuild>` |

## Building clang-p2996

Everything is in [`clang-p2996/`](clang-p2996). [`pins.toml`](clang-p2996/pins.toml) holds every pin: the p2996 commit, include-what-you-use 0.25 (built in-tree as an LLVM external project), the bootstrap compiler, and the `bin` list. Patches live in `patches/{common,linux,darwin}` and are applied to the pinned commit; a reused source tree is checked against commit plus patches before it is built. A build takes hours (about 100 minutes for linux-arm64 with 6 CPUs and 14 GiB, about 10 hours for darwin-arm64) and stops at an error rather than guessing.

| Platform | Entry point | Where it runs |
|---|---|---|
| linux-amd64, linux-arm64 | `build-linux.sh` | Docker on a machine of that architecture; the architecture is the Docker server's |
| darwin-arm64 | `build-darwin.sh` | natively on an Apple-silicon Mac |

Both take `--work DIR` (sources, build tree, sccache; keep it between runs), `--out DIR`, `--jobs`, `--link-jobs`, `--flang-jobs` and `--configure-only` (configure, then stop; the cheap way to check a change). flang compiles use several GB each, so `--flang-jobs` is capped separately.

```sh
clang-p2996/build-linux.sh  --work ~/p2996/linux --out ~/p2996/out --memory 14g --jobs 6 --flang-jobs 1 --link-jobs 2
clang-p2996/build-darwin.sh --work ~/p2996/mac   --out ~/p2996/out
```

Each script builds, installs, runs `smoke.sh` on the install tree, then `pack.sh`. Rerun `smoke.sh <prefix>` on an extracted archive on another machine to prove it relocates. `pack.sh` writes `clang-p2996-<commit8>-<platform>.tar.zst` (one top-level directory of the same name, entries owned by root) and `...manifest.json`, and `manifest.py` first checks that the layout is right and that every `bin` name resolves to exactly one shallowest match, as packslip resolves it.

Prerequisites: Docker (a daemon on the same machine) and Python 3.11+ for Linux; the container brings everything else. For macOS: Python 3.11+ first on PATH (the Command Line Tools python3 is 3.9 and too old for the scripts; `smoke.sh` alone does not need Python), the Xcode Command Line Tools (Apple clang, ld64 and the Python3.framework that lldb links), cmake, ninja, swig, zstd, git, optionally sccache, and a code-signing identity.

### Code-signing identity for lldb

`debugserver` must be signed for lldb to attach to processes. Create a self-signed identity once with LLVM's `lldb/scripts/macos-setup-codesign.sh` (it creates a "lldb_codesign" certificate in the login keychain), or point `LLDB_CODESIGN_IDENTITY` at another identity's name. `build-darwin.sh` stops early if the identity is absent from `security find-identity -p codesigning`.

### Handing the archives to publish.yml

1. Create a draft release `clang-p2996-v<version>` (the tag is `<tool>-v<version>`) and upload all three `*.tar.zst` archives. Build all three from the same checkout of this repository into a fresh `--out` per release (each manifest records the pins, patch hashes and a `recipe_sha256` build fingerprint; the two Linux manifests must carry the same `recipe_sha256`, and darwin's differs by design), so a release never mixes recipe revisions. `pins.toml` holds the version of the first release, `21.20261103.0`, which is already published; `publish.yml` only accepts a draft, so a rebuild of the same pins needs a new, unused version (for example `21.20261103.1`; it is only a publish input) and its own tag. Use that version and tag in the commands below. The manifests are build records and need not be uploaded.
2. Point the draft at the commit that will run the workflow: `gh release edit <tag> --target <sha-of-main>`.
3. Run the workflow from `main` with inputs `tool=clang-p2996`, `tag=<tag>`, `version=<version>` and `bin` set to the space-separated `bin` list in `pins.toml`:

   ```sh
   gh workflow run publish.yml --ref main -f tool=clang-p2996 -f tag=clang-p2996-v<version> \
     -f version=<version> \
     -f bin='clang clang++ clangd clang-tidy clang-format lldb lldb-dap include-what-you-use flang mlir-opt opt llvm-bolt'
   ```

### What the build deliberately does

- Linux bootstraps with an official LLVM release tarball pinned by sha256 in `pins.toml`, on an Ubuntu base pinned by digest; no compiler comes from a package repository.
- Clang config files next to the driver add link-only, config-relative rpaths, so programs built with the extracted archive find its libc++ and libunwind with no flags.
- macOS targets 15.0, links lldb's Python against the Command Line Tools framework (so no libpython is bundled), and re-signs `debugserver` after install.
- Known gaps: on Linux `lldb` and `lldb-dap` load the host's libpython, libxml2 and terminal libraries (smoke runs in the build image, which has them), so a consumer image needs the matching runtime packages (for Ubuntu 26.10: `libpython3.14`, `libxml2`, `libncurses`); on macOS the prefix's libunwind is linked by the `clang++` driver config (config files cannot test for `-nostdlib`), so a freestanding link through `clang++` still gets it while `clang` links do not; rootless Docker (host UID mapped to container root) is not supported by `build-linux.sh`, which runs the container as the host UID; an archive must be extracted under a path without commas or whitespace (the generated `-Wl,` driver configs cannot carry them); changing this checkout or a `--work` directory while a build or pack runs is not supported (the scripts lock against concurrent runs, not against edits); zstd is off in the macOS build, LLVM itself is built without libxml2 and libedit there (lldb still links the SDK's own copies), and MLIR Python bindings are off everywhere.

## New scripts

Pushes are checked for new one-off scripts and copied code (hk step `script-reuse`). Use an existing tool or shared code instead; with a good reason, add `Reuse-Justification: <reason>` to the last paragraph of a commit message. Nobody has to approve it. To check before a push: `hk run pre-push --step script-reuse </dev/null`.
