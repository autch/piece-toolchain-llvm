# Top-level Makefile for S1C33 LLVM backend development.
#
# After any change to the backend source, run `make` from the repo root.
# This rebuilds the backend + clang (so clang-22 picks up the new codegen),
# then regenerates the sysroot (tools/crt) so CRT/pceapi are always fresh.
#
# Targets:
#   all      -- default: build LLVM/clang, then regenerate sysroot
#   llvm     -- ninja only (skip sysroot regeneration)
#   sysroot  -- regenerate tools/crt sysroot only
#   tests    -- run S1C33 lit tests
#   clean    -- clean build artefacts and sysroot

BUILD_DIR := build
# Directory holding the built LLVM tools. Override for build layouts that
# place binaries elsewhere, e.g. MSVC puts them under build/Release/bin.
BIN       ?= $(BUILD_DIR)/bin
NINJA     := ninja -C $(BUILD_DIR)

.PHONY: all llvm sysroot tests clean

all: llvm sysroot

llvm:
	$(NINJA) clang llc lld llvm-ar llvm-ranlib llvm-nm llvm-objdump llvm-objcopy \
		llvm-strip

sysroot:
	$(MAKE) -C tools/crt all

# Development builds need the tests configured in: LLVM_INCLUDE_TESTS is ON
# by default, as in README.md / docs/setup.md (only the end-user builds in
# the Dockerfile and docs/building-for-windows.md turn it OFF).  The tests
# are run with llvm-lit directly rather than through ninja check-* targets,
# so this only needs the tools below and the lit.site.cfg.py files that
# such a configure writes.
TEST_TOOLS := clang llc lld llvm-mc llvm-objdump llvm-readobj llvm-readelf \
	llvm-ar llvm-nm FileCheck not count split-file
LIT_SITE_CFGS := $(BUILD_DIR)/test/lit.site.cfg.py \
	$(BUILD_DIR)/tools/clang/test/lit.site.cfg.py \
	$(BUILD_DIR)/tools/lld/test/lit.site.cfg.py

tests:
	@for f in $(LIT_SITE_CFGS); do \
	  if [ ! -f $$f ]; then \
	    echo "error: $$f is missing; configure $(BUILD_DIR) once with" \
	         "-DLLVM_INCLUDE_TESTS=ON to generate the lit configuration" >&2; \
	    exit 1; \
	  fi; \
	done
	$(NINJA) $(TEST_TOOLS)
	$(BIN)/llvm-lit -sv \
		$(BUILD_DIR)/test/CodeGen/S1C33 \
		$(BUILD_DIR)/test/MC/S1C33 \
		$(BUILD_DIR)/tools/clang/test/CodeGen/S1C33 \
		$(wildcard llvm/clang/test/Driver/s1c33-*) \
		llvm/clang/test/Sema/s1c33-interrupt-handler-attr.c \
		llvm/clang/test/Preprocessor/s1c33-target-defines.c \
		$(patsubst llvm/lld/test/%,$(BUILD_DIR)/tools/lld/test/%,$(wildcard llvm/lld/test/ELF/s1c33-*.s))

clean:
	$(MAKE) -C tools/crt clean
