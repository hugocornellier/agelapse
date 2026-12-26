# The system the Linux release is built in. A program built on a system runs on
# that one and newer ones, so this is the oldest AgeLapse supports: Ubuntu 22.04
# (glibc 2.35), which also covers Debian 12, Linux Mint 21 and Pop!_OS 22.04.
# See run.sh.
FROM ubuntu:22.04@sha256:f8094bc50f643efc04935a4bc01e4050c7e117cfaefc6653c8215aa876f7762f

ENV DEBIAN_FRONTEND=noninteractive
RUN printf 'Acquire::Retries "5";\n' > /etc/apt/apt.conf.d/80-retries \
  && apt-get update \
  && apt-get install -y --no-install-recommends \
    build-essential ca-certificates clang cmake curl file g++-12 gcc-12 git \
    libclang-dev lld llvm ninja-build patchelf pkg-config python3 unzip xz-utils zip \
    libgtk-3-dev libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
    libmpv-dev libpng-dev libturbojpeg0-dev \
  && rm -rf /var/lib/apt/lists/*
