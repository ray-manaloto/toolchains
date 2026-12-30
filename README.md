# toolchains

Prebuilt C++26 toolchains for the [dotfiles-v2](https://github.com/ray-manaloto/dotfiles-v2) environments: the Mac host, the Tart VM, and the Ubuntu dev containers on the Mac and on a remote Linux host.

- **Built on GitHub.** [The watcher](.github/workflows/watch-p2996.yml) checks Bloomberg's `p2996` branch. [The publish workflow](.github/workflows/publish.yml) builds and tests all three platforms from one recipe revision.
- **Signed here.** The existing `publish.yml@refs/heads/main` identity signs the [packslip](https://packslip.dev) bundle and attests each archive. A separate job publishes the release.
- **Installed with mise.**

  ```toml
  [tools]
  "packslip:github.com/ray-manaloto/toolchains/clang-p2996" = "21.20261103.0"
  ```

  mise verifies the signer and each download's digest before installing.

| Tool | Upstream | Version scheme |
|---|---|---|
| clang-p2996 | [bloomberg/clang-p2996](https://github.com/bloomberg/clang-p2996) (P2996 reflection), with libc++ and compiler-rt (sanitizers, profile) | `<llvm-major>.<upstream commit date>.<rebuild>` |

## Automatic releases

Every 15 minutes, the watcher compares the full upstream SHA with the Linux amd64 manifest of the highest published version. It dispatches the newest descendant on `main` and logs a comparison link covering intermediate commits. The release version uses the upstream UTC commit date. A second change on the same date increments the rebuild number. A history rewrite, date regression or LLVM major change stops automation for review.

The release tag identifies the recipe revision. Each clean checkout sets only `source.commit` and `tool.version` in `pins.toml` for that run. The three published manifests record the effective pins. No bot writes to `main` or changes consumer pins.

- Read-only jobs build natively on `ubuntu-26.04`, `ubuntu-26.04-arm` and `xcode-27`. Each runs `smoke.sh` before packing. Linux tests the extracted archive in the build image with only the extracted files and recipe mounted. The full Mac build runs in one job.
- A fresh job recomputes all three manifests. A second, read-only Mac checks out the smoke tests and runs them on the extracted Mac archive from that verified distribution. Signing requires these checks to pass and uses the same artifact ID.
- Publication requires the signed bundle, all six files and an unused tag. The publisher checks the tag and both branch heads before and after uploading to a draft, then publishes that attempt’s draft by ID. A branch can still move between the final check and publication. A failure leaves earlier releases available. An interrupted upload can leave a draft. Check the run link in its notes and the release state before retrying.
- [The shared retry policy](.github/workflows/retry-macos.yml) restarts unassigned hosted jobs only when GitHub reports an acquisition timeout. Each publication has its own six attempts, even when several use the same commit. At the limit the policy opens one tracking issue for that run. A build failure needs diagnosis. The watcher checks all available pages of dispatch history for `main` and skips the same source and recipe pair. Rerun the failed jobs while the three-day artifacts are available, or rerun all jobs. A fix on `main` makes an unpublished tip eligible again.

The default branch must have scheduling enabled. The built-in GitHub token needs permission to dispatch and retry workflows, publish tags and releases, and create attestations. The signer uses GitHub OIDC. No repository secret or personal signing identity is required. A public repository with 60 days of inactivity may need [scheduling re-enabled](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule).

The Mac VM creates a one-day identity for `debugserver`. GitHub discards its keychain with the VM. Packslip authenticates the archive. Another Mac must separately trust the debugger for process attachment. The LLDB smoke check exercises embedded Python only.

## Building clang-p2996 locally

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

### Publishing a local draft

1. For a rebuild, find the highest published `clang-p2996-v<version>` by numeric version and assign its tag to `published_tag`. Automatic releases leave the pins on `main` unchanged. Read the full source SHA from that release’s Linux amd64 manifest.

   ```sh
   gh release download "$published_tag" --pattern 'clang-p2996-*-linux-amd64.manifest.json' --output - |
     jq -er '.source.commit // .commit'
   ```

2. Before building, set `source.commit` in your local `clang-p2996/pins.toml` to that SHA and set `tool.version` to the new version with the rebuild number incremented. The publisher rejects a source behind or divergent from the highest published version.
3. Build all three platforms with those pins into a fresh `--out`. Test each extracted archive. Create a draft release `clang-p2996-v<version>` and upload the three `*.tar.zst` archives and their matching `*.manifest.json` files. Use the new version throughout.
4. Point the draft at the commit that will run the workflow with `gh release edit <tag> --target <sha-of-main>`.
5. Leave `source` empty. Run the workflow from `main` with inputs `tool=clang-p2996`, `tag=<tag>`, `version=<version>` and `bin` set to the space-separated `bin` list in `pins.toml`.

   ```sh
   gh workflow run publish.yml --ref main -f tool=clang-p2996 -f tag=clang-p2996-v<version> \
     -f version=<version> \
     -f bin='clang clang++ clangd clang-tidy clang-format lldb lldb-dap include-what-you-use flang mlir-opt opt llvm-bolt'
   ```

If publication failed after uploading the signed bundle, confirm the release is still a draft and rerun only the failed jobs. The publisher reuses a complete upload with the same SHA-256 digest. It stops if the bundle differs or its digest is unavailable.

### What the build deliberately does

- Linux bootstraps with an official LLVM release tarball pinned by sha256 in `pins.toml`, on an Ubuntu base pinned by digest; no compiler comes from a package repository.
- Clang config files next to the driver add link-only, config-relative rpaths, so programs built with the extracted archive find its libc++ and libunwind with no flags.
- macOS targets 15.0, links lldb's Python against the Command Line Tools framework (so no libpython is bundled), and re-signs `debugserver` after install.
- Known gaps: on Linux `lldb` and `lldb-dap` load the host's libpython, libxml2 and terminal libraries (smoke runs in the build image, which has them), so a consumer image needs the matching runtime packages (for Ubuntu 26.10: `libpython3.14`, `libxml2`, `libncurses`); on macOS the prefix's libunwind is linked by the `clang++` driver config (config files cannot test for `-nostdlib`), so a freestanding link through `clang++` still gets it while `clang` links do not; rootless Docker (host UID mapped to container root) is not supported by `build-linux.sh`, which runs the container as the host UID; an archive must be extracted under a path without commas or whitespace (the generated `-Wl,` driver configs cannot carry them); changing this checkout or a `--work` directory while a build or pack runs is not supported (the scripts lock against concurrent runs, not against edits); zstd is off in the macOS build, LLVM itself is built without libxml2 and libedit there (lldb still links the SDK's own copies), and MLIR Python bindings are off everywhere.

## New scripts

Pushes are checked for new one-off scripts and copied code (hk step `script-reuse`). Use an existing tool or shared code instead; with a good reason, add `Reuse-Justification: <reason>` to the last paragraph of a commit message. Nobody has to approve it. To check before a push: `hk run pre-push --step script-reuse </dev/null`.
