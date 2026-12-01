# toolchains

Prebuilt C++26 toolchains for the [dotfiles-v2](https://github.com/ray-manaloto/dotfiles-v2) environments: the Mac host, the Tart VM, and the Ubuntu dev containers on the Mac and on pc.

- **Built locally.** The owner's machines build each archive: pc (linux-amd64) and the Mac (darwin-arm64, linux-arm64). The build recipe comes from cpp-standard's `toolchains/p2996/build.sh`. Each archive is uploaded to a draft release.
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
