# syntax=docker/dockerfile:1
#
# P/ECE application development image: clang/lld/lldb/clangd for S1C33,
# the s1c33-none-piece sysroot (crt0, pceapi, picolibc, compiler-rt,
# muslib, simple, definst, sprite), ppack, asm33conv, and piece-emu.
#
#   docker build -t llvm-c33 .
#   docker run --rm -it -v "$PWD":/work -w /work llvm-c33
#
# Layout inside the image (PREFIX=/opt/llvm-c33):
#   bin/                      clang, ld.lld, llvm-*, lldb, clangd, ppack,
#                             asm33conv, piece-emu*, mkpfi, pfar
#   lib/clang/<ver>/include   clang resource headers
#   sysroot/s1c33-none-piece  the default --sysroot (DEFAULT_SYSROOT is
#                             relative to bin/, so no flag is needed)
#   llvm-c33.makefile         drop-in for the app Makefiles'
#                             `include .../llvm-c33.makefile`

ARG PREFIX=/opt/llvm-c33

# ---------------------------------------------------------------------------
# Stage 1: the LLVM toolchain
# ---------------------------------------------------------------------------
FROM debian:trixie AS llvm
ARG PREFIX

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential cmake ninja-build mold python3 \
      zlib1g-dev libedit-dev libxml2-dev \
  && rm -rf /var/lib/apt/lists/*

COPY llvm /src/llvm

# Components an app developer uses; nothing else is built or installed.
#   lldb needs libxml2 to read piece-emu's gdb-remote target.xml.
#   Python scripting is off so the runtime needs no libpython.
RUN cmake -G Ninja -S /src/llvm/llvm -B /build \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=${PREFIX} \
      -DLLVM_TARGETS_TO_BUILD= \
      -DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD=S1C33 \
      -DLLVM_DEFAULT_TARGET_TRIPLE=s1c33-none-piece \
      -DDEFAULT_SYSROOT=../sysroot/s1c33-none-piece \
      "-DLLVM_ENABLE_PROJECTS=clang;clang-tools-extra;lld;lldb" \
      -DLLVM_USE_LINKER=mold \
      -DLLVM_PARALLEL_LINK_JOBS=1 \
      -DLLVM_BUILD_TESTS=OFF \
      -DLLVM_INCLUDE_TESTS=OFF \
      -DLLVM_INCLUDE_BENCHMARKS=OFF \
      -DLLVM_INCLUDE_EXAMPLES=OFF \
      -DLLVM_OPTIMIZED_TABLEGEN=ON \
      -DLLVM_ENABLE_ZSTD=OFF \
      -DLLDB_ENABLE_PYTHON=OFF \
      -DLLDB_ENABLE_LUA=OFF \
      -DLLDB_ENABLE_LZMA=OFF \
      -DLLDB_ENABLE_CURSES=OFF \
      -DLLDB_ENABLE_LIBEDIT=ON \
      -DLLDB_ENABLE_LIBXML2=ON \
      "-DLLVM_DISTRIBUTION_COMPONENTS=clang;clang-resource-headers;lld;clangd;clang-format;llvm-ar;llvm-ranlib;llvm-nm;llvm-objdump;llvm-objcopy;llvm-strip;llvm-readobj;llvm-readelf;llvm-size;llvm-symbolizer;llvm-addr2line;llvm-cxxfilt;lldb;liblldb"

RUN ninja -C /build -j4 install-distribution-stripped

# ---------------------------------------------------------------------------
# Stage 2: ppack, the sysroot, and the P/ECE libraries, built with stage 1
# ---------------------------------------------------------------------------
FROM debian:trixie AS sysroot
ARG PREFIX

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential cmake ninja-build meson python3 zlib1g-dev \
      libedit2 libxml2 \
  && rm -rf /var/lib/apt/lists/*

COPY --from=llvm ${PREFIX} ${PREFIX}
COPY picolibc /src/picolibc
COPY llvm/compiler-rt /src/llvm/compiler-rt
COPY tools /src/tools
COPY llvm-c33.makefile /src/

RUN cmake -G Ninja -S /src/tools/ppack -B /src/tools/ppack/_build \
      -DCMAKE_BUILD_TYPE=Release \
  && ninja -C /src/tools/ppack/_build \
  && cp /src/tools/ppack/_build/ppack /src/tools/ppack/ppack

# tools/crt builds the sysroot under /src/sysroot; the app libraries
# install into the same place through llvm-c33.makefile.
RUN make -C /src/tools/crt BIN=${PREFIX}/bin \
  && make -C /src/tools/simple BIN=${PREFIX}/bin \
  && make -C /src/tools/sprite BIN=${PREFIX}/bin

# The image's llvm-c33.makefile points at the installed layout.
RUN mkdir -p ${PREFIX}/sysroot \
  && cp -a /src/sysroot/s1c33-none-piece ${PREFIX}/sysroot/ \
  && install -m 755 /src/tools/ppack/ppack ${PREFIX}/bin/ \
  && install -m 755 /src/tools/asm33conv/asm33conv.py ${PREFIX}/bin/asm33conv \
  && sed -e 's|$(C33HOME)/build/bin|$(C33HOME)/bin|' \
         -e 's|$(C33HOME)/tools/ppack/ppack|$(C33HOME)/bin/ppack|' \
         /src/llvm-c33.makefile > ${PREFIX}/llvm-c33.makefile

# ---------------------------------------------------------------------------
# Stage 3: piece-emu, pinned by commit
# ---------------------------------------------------------------------------
FROM debian:trixie AS piece-emu
ARG PIECE_EMU_REPO=https://github.com/autch/piece-emu.git
# main as of 2026-12-18
ARG PIECE_EMU_REV=7396eafbacb71ff30ee3ddfe9d22177d9bbbfc94

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential cmake ninja-build git ca-certificates libcli11-dev \
  && rm -rf /var/lib/apt/lists/*

RUN git init -q /src \
  && git -C /src fetch -q --depth 1 "${PIECE_EMU_REPO}" "${PIECE_EMU_REV}" \
  && git -C /src checkout -q FETCH_HEAD

# Headless frontends and PFI tools only: no SDL3, no libretro core.
RUN cmake -G Ninja -S /src/src -B /build \
      -DCMAKE_BUILD_TYPE=Release \
      -DPIECE_NO_LIBRETRO=ON \
  && ninja -C /build piece-emu piece-emu-headless-system mkpfi pfar

# ---------------------------------------------------------------------------
# Stage 4: runtime
# ---------------------------------------------------------------------------
FROM debian:trixie-slim
ARG PREFIX
ARG PIECE_EMU_REV=7396eafbacb71ff30ee3ddfe9d22177d9bbbfc94

RUN apt-get update && apt-get install -y --no-install-recommends \
      make python3 libedit2 libxml2 zlib1g \
  && rm -rf /var/lib/apt/lists/*

COPY --from=sysroot ${PREFIX} ${PREFIX}
COPY --from=piece-emu /build/piece-emu /build/piece-emu-headless-system \
     /build/tools/mkpfi /build/tools/pfar ${PREFIX}/bin/

ENV PATH=${PREFIX}/bin:${PATH} \
    C33HOME=${PREFIX}
LABEL org.opencontainers.image.title="llvm-c33" \
      org.opencontainers.image.description="LLVM toolchain and SDK for P/ECE (EPSON S1C33)" \
      piece-emu.revision="${PIECE_EMU_REV}"

WORKDIR /work
CMD ["bash"]
