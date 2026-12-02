# Build image for the Linux clang-p2996 archives. build-linux.sh passes every
# value from pins.toml as a build argument; nothing is pinned here.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

ARG LLVM_VER
ARG LLVM_ASSET
ARG LLVM_SHA256

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=5 \
    && apt-get install -y --no-install-recommends -o Acquire::Retries=5 \
        ca-certificates curl git build-essential cmake ninja-build sccache zstd \
        python3 python3-dev swig libedit-dev libxml2-dev zlib1g-dev libzstd-dev \
        libncurses-dev libffi-dev liblzma-dev \
    && rm -rf /var/lib/apt/lists/*

# The compiler that builds LLVM: the official LLVM release, checked against the
# pinned digest (the distro's newest clang is older than the one this was built with).
RUN curl -fsSLo /tmp/llvm.tar.zst "https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VER}/${LLVM_ASSET}" \
    && echo "${LLVM_SHA256}  /tmp/llvm.tar.zst" | sha256sum -c - \
    && mkdir /opt/llvm-bootstrap \
    && zstd -dc --long=30 /tmp/llvm.tar.zst | tar -C /opt/llvm-bootstrap --strip-components=1 -xf - \
    && rm /tmp/llvm.tar.zst \
    && /opt/llvm-bootstrap/bin/clang --version | head -1 | grep -F "clang version ${LLVM_VER%%.*}."

ENV PATH=/opt/llvm-bootstrap/bin:${PATH}
