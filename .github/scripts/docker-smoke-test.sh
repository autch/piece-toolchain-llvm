#!/bin/sh
# Smoke-test a built toolchain image: every shipped tool starts, and
# app/hello builds to a .pex using only the image's own sysroot and
# llvm-c33.makefile (no --sysroot, no paths into this repository).
#
#   .github/scripts/docker-smoke-test.sh <image>
set -eu

image=$1
repo=$(cd "$(dirname "$0")/../.." && pwd)

docker run --rm -v "$repo/app/hello:/src:ro" "$image" sh -euxc '
  for t in clang clang++ ld.lld llvm-ar llvm-ranlib llvm-nm llvm-objdump \
           llvm-objcopy llvm-strip llvm-readelf llvm-size llvm-symbolizer \
           llvm-addr2line llvm-cxxfilt clangd clang-format lldb; do
    "$t" --version >/dev/null
  done
  piece-emu --help >/dev/null
  piece-emu-headless-system --help >/dev/null
  command -v ppack mkpfi pfar asm33conv >/dev/null

  # The driver finds the sysroot by itself (DEFAULT_SYSROOT).
  printf "#include <stdio.h>\nint main(void){return 0;}\n" > /tmp/t.c
  clang -c /tmp/t.c -o /tmp/t.o

  cp -r /src /work/hello
  cd /work/hello
  sed -i "s|^include .*llvm-c33.makefile|include \$(C33HOME)/llvm-c33.makefile|" Makefile
  make
  test -s hello_l.pex
  llvm-readelf -h hello.elf >/dev/null
'
echo "smoke test passed: $image"
