# CLAUDE.md — S1C33000 LLVM Backend Project

## What This Project Is

An LLVM backend for the EPSON S1C33000 32-bit RISC CPU core, targeting the Aquaplus P/ECE (S1C33209 SoC). The goal is to rebuild the P/ECE development environment on LLVM/Clang, producing binaries that can link with existing P/ECE SDK libraries and call kernel APIs with full ABI compatibility.

## Language Rules for Generated Files

- **`llvm/`, `newlib/` and `tools/`**: All code, comments, docstrings, error messages, git commit messages, and any text written into files under these directories must be in **English only**. No Japanese.
- **`docs/`**: Japanese is allowed (reference documents are in Japanese).
- **`sdk/`**: This directory contains reference material only. **Do not modify any files under `sdk/`.**

## Source File Encoding: Shift_JIS for P/ECE-Touching Code

Some source files in this project must be saved in **Shift_JIS (CP932)** rather than UTF-8. Two reasons drive this:

1. **String literals destined for the P/ECE display system** (e.g., `pceFontPrintf`, `pceFontPutStr`) — the BIOS font renderer reads bytes as Shift_JIS directly and does not transcode. The bytes in the string literal must be SJIS.
2. **Files originally authored by EPSON / OeRSTED** (P/ECE SDK provenance) often carry SJIS comment blocks at the top — copyright notices, change logs, design notes in Japanese. When we adopt such a file into `tools/crt/` (or anywhere else under `tools/`), we keep the original encoding so the comments remain readable to humans who know the SDK.

Examples currently in the tree:
- `tools/crt/version_check.c` — SDK-derived; SJIS comments + SJIS strings for `pceFontPrintf`
- `tools/crt/memcpy.s`, `tools/crt/memset.s` — SDK-derived; SJIS comments
- `tools/crt/defnotify.c` — newly authored by us; pure ASCII (no SJIS needed)
- (any future SDK-derived or P/ECE-display-touching source)

Concretely:

- Save the file as **Shift_JIS (CP932)**, not UTF-8. `file <path>` should report `Non-ISO extended-ASCII text` (or similar) rather than `UTF-8`.
- Do NOT use `\xNN`-escape sequences as a substitute for direct SJIS source. They produce identical bytes at runtime, but lose editability and are easy to transcribe wrong.
- Do NOT re-encode SDK-derived files to UTF-8 when editing — that corrupts SJIS comments AND any embedded SJIS string literals.
- **Clang does NOT support `-fexec-charset=`**, so the "UTF-8 source + transcode-on-compile" pattern available with GCC is unavailable. Authoring (or preserving) the source as Shift_JIS is the only practical workflow.

For purely new-authored files (no SDK provenance, no P/ECE display strings), the existing English-only language rule applies and the encoding is plain ASCII / UTF-8 — these don't need any SJIS handling. When we *write new code* the comments are English and the issue does not arise; the SJIS rule mainly bites when we are touching SDK-derived sources.

### Editing SJIS files transparently

When the editor / tool chain is UTF-8-centric and you must read or modify an SJIS file:

```sh
iconv -f CP932 -t UTF-8 file.c > /tmp/file.utf8.c   # read as UTF-8
# (review or hand-edit /tmp/file.utf8.c if needed)
iconv -f UTF-8 -t CP932 /tmp/file.utf8.c > file.c   # write back as SJIS
```

If you only need to inspect bytes (e.g., to verify a string literal compiles to the expected SJIS bytes), `xxd file.c` shows the raw bytes regardless of encoding. After any edit, re-run `file <path>` to confirm it is still `Non-ISO extended-ASCII text` and not `UTF-8 text`.

## Critical Context

Read `DESIGN_SPEC.md` first — it contains all architecture details, design decisions, ABI specifications, and implementation phasing. Do not deviate from the decisions documented there without explicit discussion.

## Key Architecture Facts (Quick Reference)

- 16-bit fixed-length instructions, 32-bit registers × 16 (R0–R15)
- 28-bit address space (256MB), little-endian
- `ext` prefix instruction extends immediates (max 2 × ext before any instruction)
- **ext does NOT change the signedness of the target instruction's immediate** — signed instructions get sign-extension, unsigned instructions get zero-extension (see "ext Immediate Signedness Rules" section below)
- Hardware guarantees atomicity of ext+target instruction sequences (trap-masked)
- Delayed branch with strict slot constraints (1-cycle, no memory, no ext, no branch)
- No hardware divider; step-division sequence (div0s/div1/div2s/div3s)
- S1C33209 has optional hardware multiplier and MAC unit

## ABI (S5U1C33000C — DO NOT use S5U1C33001C ABI)

- **Args**: R12→R13→R14→R15 (overflow to stack)
- **Return**: R10 (R10+R11 for 64-bit)
- **Callee-saved**: R0–R3
- **Scratch**: R4–R7, R9
- **Reserved**: R8 (カーネルテーブルベース = 0x0)
- **sret**: struct return pointer passed implicitly in R12
- **Frame**: SP-based, no frame pointer

The S5U1C33001C (gnu33) convention exists only as an opt-in (`-mabi=gnu33` / `-mattr=+gnu33-abi`: args R6–R9, return R4/R5, R15 reserved, R8 allocatable, r8-abs off). It is never the default, and the driver rejects it for `s1c33-*-piece` triples. See DESIGN_SPEC §3.6.

## Design Decisions (Non-Negotiable)

1. **R9 is a scratch (caller-saved) register, same as R4–R7.** The P/ECE kernel's interrupt handler saves all GPRs via `pushn %r15` / `popn %r15` (INT_BEGIN/INT_END macros), so R9 is safe to use as a scratch register even during interrupts. The pceapi SDK stubs already treat R9 as caller-saved (ext33 ABI convention). Unlike the original design decision to keep R9 as Reserved, R9 is now in the allocatable register pool for better register pressure.

2. **ext instruction generation follows pessimistic-then-relax strategy.** Code generation emits maximum-size sequences (ext+ext+op), then MC-layer relaxation shrinks them.

3. **R8 is the kernel table base pointer, always 0x0.** The P/ECE kernel sets R8 = 0x0 before calling any application callback. pceapi stubs use `ext N / ld.w %r9, [%r8]` to fetch kernel function pointers from address N. User-compiled code must never modify R8. R8 is Reserved to enforce this. Future kernel compilation will need assembly startup code that explicitly sets R8 = 0.

    **The fact that R8 == 0 is exploited as an optimization** (commit `08608bab3ac0`, 2026-04): global load/store is folded to `ext sym@ah / ext sym@al / ld.* [%r8]` (6 bytes; 26-bit absolute address split as bits[25:13]/bits[12:0]) instead of the older 8-byte materialize-then-indirect-load pattern. Implemented via `*_ABS` pseudos, the `S_ABS_AH/AL` MC specifiers (`sym@ah`/`sym@al`), the `R_S1C33_REL_AH/AL` relocations (numbers reused from gcc33 SRF), and the `FeatureR8AbsGlobal` subtarget feature (default on for `s1c33-*-piece` triples only, since R8 == 0 is a P/ECE kernel guarantee; bare-metal `s1c33-none-elf` defaults off and can opt in with `-mattr=+r8-abs`). What's **NOT** implemented is a MIPS-style movable GP that points at user `.sdata` — R8 stays fixed at 0 (the kernel guarantee).

4. **Interrupt handlers** use `__attribute__((interrupt_handler))` generating `pushn %r15` / `popn %r15` / `reti`. When the handler may change ALR/AHR (it multiplies, calls anything, or contains inline asm), ALR/AHR are saved as well, exactly like the kernel's `INT_BEGIN2` / `INT_END2` (`pushn %r15; ld.w %r0,%alr; ld.w %r1,%ahr; pushn %r1` … `popn %r1; ld.w %ahr,%r1; ld.w %alr,%r0; popn %r15; reti`).

5. **as33/pp33/ext33 assembly syntax is NOT supported.** We generate standard LLVM assembly. The `^H/^M/^L` operators, `@rh/@rm/@rl` modifiers, and `x`-prefixed mnemonics are handled internally, not as assembly syntax.
   Standard LLVM assembly does support direct PC-relative delayed calls such as
   `call.d 4`, `call.d -3`, and `call.d label`.

## Reference Documentation

All reference documents are in the `docs/` directory:

**Always check `docs/s1c33000_quick_reference.md` first** before opening any PDF. It is a machine-readable, verified summary of instruction encodings, register conventions, memory map, and trap table. Only fall back to the PDFs when the quick reference does not cover what you need (e.g., peripheral registers, SRF format details, interrupt application notes).

| File | What it contains | When to consult |
|---|---|---|
| `s1c33000_quick_reference.md` | **Instruction set, encoding, register map, memory map, trap table** — quick reference | **First stop for all CPU/ISA questions** |
| `S1C33000_コアCPUマニュアル_2001-03.pdf` | Instruction set, encoding, pipeline, traps | Encoding edge cases not covered by quick reference |
| `S1C33_Family_Cコンパイラパッケージ.pdf` | ABI (§6.5), ext33/pp33/as33 specs, SRF format (Appendix) | Calling convention, register usage, stack frame, SRF→ELF conversion |
| `S1C33209_201_222テクニカルマニュアル_PRODUCT_FUNCTION.pdf` | Memory map, peripherals | Linker script, multiplier features |
| `S1C33_family_スタンダードコア用アプリケーションノート.pdf` | Interrupt handling patterns, boot sequence | Interrupt handler codegen, trap table layout |
| `errata.md` | CPU/compiler/library errata | Hardware bugs (jp.d %rb), alignment traps, C library issues |

These PDFs are in Japanese. Key sections are summarized in DESIGN_SPEC.md and `s1c33000_quick_reference.md`, but consult the originals for encoding details, bit-field layouts, and edge cases not found there.

## Build Workflow

After any change to the backend source (`llvm/llvm/lib/Target/S1C33/`), always run from the **repo root**:

```bash
make        # rebuilds clang + llc + lld, then regenerates tools/crt sysroot
make tests  # runs S1C33 lit tests
```

Do **not** use `ninja llc` alone — clang-22 links against `libLLVMS1C33CodeGen.a` separately and will silently use the old codegen until `clang` is rebuilt. `tools/crt` must also be regenerated any time the calling convention, frame layout, or codegen changes.

## Implementation Order

Follow the phasing in DESIGN_SPEC.md §8:

1. **Phase 1** — TableGen + basic instruction definitions → `llc` outputs assembly text
2. **Phase 2** — Calling convention + frame lowering → functions compile correctly
3. **Phase 3** — MC layer (assembler + relaxation) → ELF object output
4. **Phase 4** — Optimizations (delay slot filler, GP, interrupts, step division, MAC)
5. **Phase 5** — SRF→ELF conversion tool + linker script → can link with P/ECE SDK libraries
6. **Phase 6** — P/ECE SDK integration tests → full application build verified

**Current status**: Phase 6 complete. mini_nocrt / minimal / hello / print / jien / fpkplay / pmdplay all verified on real P/ECE hardware (2026-03). Post-Phase-6:
- compiler-rt Phase 1 ✅ (fp.lib/idiv.lib replaced)
- newlib Phase 1 ✅ (standard C headers from newlib)
- **newlib Phase 2 Stage A ✅ (2026-04-28)**: `libc.a` / `libm.a` built from the newlib submodule and linked ahead of EPSON SDK libs (`-lc -lm -lio -llib -lmath -lstring -lctype`); newlib's `printf` / `malloc` / `sin` / `strtod` / `strtok` beat the buggy `lib.lib` versions. Heap layout: `_pceheapstart` / `_pceheapsize` (kernel pceHeap zone) + newlib sbrk above (no upper bound check); `_def_vbuff` aliases SYSERRVBUFF (0x13c000) so no 11 KB BSS waste per app. Linker symbols documented in `docs/piece-symbols.md`. Verified on real P/ECE hardware: pmdplay including system menu invocation (2026-04-28).
- **newlib Phase 2 Stage B ✅ (2026-05-15)**: gcc33-era EPSON SDK libraries (`-lio -llib -lmath -lstring -lctype`) dropped from the link line and no longer generated in sysroot. On-hardware verification across all sample apps (BlackWings, odemaru, fpkplay, pmdplay, ...) showed zero residual references to the SRF-converted .a files. `tools/crt/Makefile` no longer reads `sdk/lib/{io,lib,math,string,ctype}.lib`. `ctype_table.o` is also retired since newlib's `libc.a` defines `_ctype_[]` itself. The only remaining build-time read of `sdk/` is the `regen-builtins-asm` development target (not in `all`), which still extracts fp.lib / idiv.lib assembly for compiler-rt's recovered builtins.
- **From-source ports of simple / sprite libraries ✅ (2026-05-15)**: `tools/simple/` and `tools/sprite/` now build their `.a` from C / `.s` source (replacing the previous SRF-converted libraries). `tools/asm33conv/asm33conv.py` expands the as33 extended mnemonics (xld / xadd / xsub / xand / xoor / xcmp / xjp / xjr* / xcall / xsll / xsra / xsrl, `[label]` absolute addressing via R8=0, and the byte→word scaling for `%sp` operands) into standard LLVM assembly. P/ECE SDK headers (`pclsprite.h`, `simple.h`, `thread.h`) are now sourced from their library directories; the remaining five SDK-derived headers (`PIECE_Bmp.h`, `PIECE_Std.h`, `draw.h`, `piece.h`, `smcvals.h`) plus the patched `s1c33cpu.h` live under `tools/crt/include/`. `sdk/include/` is reference material only.

Within each phase, write lit tests alongside the implementation. Every instruction encoding, every calling convention edge case, every relaxation pattern should have a test.

## P/ECE SDK Integration (Critical Path)

The project's end goal is not just a compiler — it must link with existing P/ECE SDK binaries. Key points:

- **fp.lib and idiv.lib** have been **replaced** by `libclang_rt.builtins-s1c33.a` (compiler-rt Phase 1). The SRF originals remain in `sdk/` for reference only. All float ops, integer division, and 64-bit integer runtime (`__fixsfdi` etc.) are now provided by compiler-rt.
- **Standard C headers** come from the **newlib** submodule (`newlib/`). P/ECE-specific headers (11 files) still from `sdk/include/`.
- **Kernel APIs** (pceLCDTrans, pcePadGet, etc.) live at fixed addresses in ROM. Symbol addresses come from `pcekn.sym`. Define these in the linker script or a header.
- **Application entry** is via callbacks: the app implements `pceAppInit()` / `pceAppProc()` / `pceAppExit()`, which the kernel calls.
- **Build pipeline**: `.c → clang → .o (ELF)` + (sysroot .a from `tools/crt/Makefile`: `gen_pceapi.py` for `libpceapi`, newlib build for `libc`/`libm`, compiler-rt build for `libclang_rt.builtins-s1c33`, source builds under `tools/{simple,sprite,muslib,pceshim}/`) → `ld.lld` → `.elf` → `ppack` → `.pex`

## Reference Backends

When unsure how to implement something, look at these existing backends in priority order:

- **RISC-V** (`llvm/lib/Target/RISCV/`) — MC relaxation, ELF relocation splitting
- **AVR** (`llvm/lib/Target/AVR/`) — 16-bit instruction encoding, small register set
- **MIPS** (`llvm/lib/Target/Mips/`) — Delay slot handling, GP register
- **Lanai** (`llvm/lib/Target/Lanai/`) — Clean, minimal backend structure

## Coding Conventions

- Target name in code: `S1C33` (e.g., `S1C33TargetMachine`, `S1C33InstrInfo`)
- Triple: `s1c33-none-piece` (P/ECE apps; the build default) / `s1c33-none-elf` (bare metal, no P/ECE runtime, r8-abs off)
- All files go under `llvm/lib/Target/S1C33/`
- Use TableGen for anything TableGen can express (instructions, registers, calling conventions)
- Comment non-obvious encoding decisions with reference to the CPU manual section

## ext Immediate Signedness Rules — CRITICAL

**ext does NOT change the signedness of the target instruction's immediate.** If the target instruction takes a signed immediate (sign6/sign8), ext+instruction produces a sign-extended combined value. If the target instruction takes an unsigned immediate (imm6), ext+instruction produces a zero-extended combined value. Getting this wrong causes silent data corruption that is extremely difficult to debug.

### Signed immediate instructions (sign6 / sign8)

These instructions treat their immediate field as **signed**. With ext, the combined value is **sign-extended**:

| Instruction | Immediate | With 1 ext | With 2 ext |
|---|---|---|---|
| `ld.w %rd, sign6` | sign_ext_6 → 32bit | sign_ext_19(ext13:sign6) | sign_ext_32(ext13:ext13:sign6) |
| `and %rd, sign6` | sign_ext_6 | sign_ext_19 | sign_ext_32 |
| `or %rd, sign6` | sign_ext_6 | sign_ext_19 | sign_ext_32 |
| `xor %rd, sign6` | sign_ext_6 | sign_ext_19 | sign_ext_32 |
| `not %rd, sign6` | sign_ext_6 | sign_ext_19 | sign_ext_32 |
| `cmp %rd, sign6` | sign_ext_6 | sign_ext_19 | sign_ext_32 |
| `jr** sign8` (all cond. branches, incl. `.d`) | sign_ext_8 | sign_ext_21 | sign_ext_32 |
| `call sign8` (incl. `call.d`) | sign_ext_8 | sign_ext_21 | sign_ext_32 |
| `jp sign8` (incl. `jp.d`) | sign_ext_8 | sign_ext_21 | sign_ext_32 |

### Unsigned immediate instructions (imm6 / imm10)

**Everything else** uses unsigned immediates. With ext, the combined value is **zero-extended**:

| Instruction | Immediate | With 1 ext | With 2 ext |
|---|---|---|---|
| `add %rd, imm6` | zero_ext_6 → 32bit | zero_ext_19(ext13:imm6) | zero_ext_32(ext13:ext13:imm6) |
| `sub %rd, imm6` | zero_ext_6 | zero_ext_19 | zero_ext_32 |
| `ld.* %rd, [%sp+imm6]` | zero_ext_6 (scaled) | zero_ext_19 | zero_ext_32 |
| `ld.* [%sp+imm6], %rs` | zero_ext_6 (scaled) | zero_ext_19 | zero_ext_32 |
| `add %sp, imm10` | zero_ext_10 | — | — |
| `sub %sp, imm10` | zero_ext_10 | — | — |

### ext with register-indirect memory (Class 1): UNSIGNED displacement

`ld.* %rd, [%rb]` and `ld.* [%rb], %rs` have **no** immediate field in the base encoding. When ext is prepended, the ext13 value provides a byte displacement that is **unsigned** (zero-extended):

- `ext imm13 / ld.w %rd, [%rb]` → EA = rb + zero_ext(imm13)
- Range: **[0, 8191]** bytes. **Negative offsets are NOT possible.**

This means the backend must **never** fold a negative constant offset into an ext+load/store pattern. If the optimizer computes `base - N`, it must use a separate `sub` instruction, not a negative ext displacement. Violating this causes the CPU to access `base + (8192 - N)` instead of `base - N`, producing silent wrong data reads.

**gcc33 never uses negative ext offsets for memory access.** It always recomputes addresses from scratch using positive offsets. This is correct behavior, not a missed optimization.

### ext with register-register ALU (Class 1): 3-operand, UNSIGNED

`ext imm13 / op %rd, %rs` converts the 2-operand register-register form into a **3-operand** operation:
- `%rd = %rs <op> zero_ext(imm13)` (the ext value replaces the ALU operand, NOT %rs)
- The immediate from ext is **unsigned**
- With 2 exts: 26-bit unsigned immediate (ext hi13 / ext lo13 / op %rd, %rs)

This is distinct from the 2-operand immediate form `op %rd, sign6/imm6` where `%rd = %rd <op> imm6`.

**Implemented.** The backend selects `*_rri` pseudos (ADD_rri, SUB_rri, AND_rri, OR_rri, XOR_rri) for immediates outside the 2-operand range. These are expanded by ExpandExtPseudos to ext(s) + `*_rr_ext` (real Class 1 ALU with isCodeGenOnly=1). The 3-operand form saves a register copy when rd ≠ rs. For SUB, DAGCombiner canonicalizes `sub x, C` to `add x, -C`, so a `negImmZExt26Over63` pattern redirects to SUB_rri.

### Backend implementation

- **InstrInfo.td**: Memory offset pseudos (`*_ri_off`) use `immZExt13` (not `immSExt13`), range [0, 8191]
- **ExpandExtPseudos.cpp**: `emitExtForImm()` takes `SignedImm6` parameter — true for sign6 instructions (and/or/xor/not/cmp/ld.w-imm), false for imm6 instructions (add/sub)
- **eliminateFrameIndex**: SP-relative offsets are always non-negative (assert enforced)

## Common Pitfalls

- **Two ABIs exist** — S5U1C33000C vs S5U1C33001C. We use S5U1C33000C. If you see R6–R9 as args or R4/R5 as return, you're looking at the wrong ABI.
- **`jp.d %rb` is FORBIDDEN** — Hardware bug: delay slot not executed when DMA is active (unavoidable in practice). Use `jp %rb` (non-delayed) instead. `call.d %rb` and `ret.d` are safe.
- **ext atomicity** — ext+target sequences are trap-masked by hardware. But multi-instruction sequences (ext+ext+ld.w %rN, symbol + ld.w %rM, [%rN]) are NOT fully atomic — the gap after the ext-protected sequence is interruptible. On P/ECE this is safe because the kernel's interrupt handler saves all GPRs via `pushn %r15` / `popn %r15`.
- **Address space is 28 bits** — Pointers are 32-bit in LLVM but the upper 4 bits are ignored by hardware. Be careful with address calculations.
- **Delayed branch slot constraints** — Not every instruction can fill the slot. When in doubt, emit `nop`.
- **pushn/popn operate on ranges** — `pushn %rN` pushes R0 through RN. `popn %rN` pops RN through R0. They are not single-register operations.
- **Unaligned access traps** — S1C33000 requires alignment for word/halfword access. memcpy/memset lowering and packed struct access must use byte loads/stores when alignment is not guaranteed.
- **Nearly all ALU instructions clobber PSR flags** — add, sub, and, or, xor, not, shifts and rotates update N/Z/V/C. Every such instruction needs `Defs = [PSR]` in TableGen. This is critical for correct instruction scheduling around conditional branches. **Loads do NOT touch the flags — including the immediate load `ld.w %rd, sign6`** (core CPU manual §4: every flag is "-"; EPSON's fpp.lib relies on it between `cmp` and `jrge`). `MOV_ri6/19/32` and `LDW_SYM_EXT*` therefore have no PSR def; adding one back breaks rematerialization, because the generic remat check rejects any physical-register def.
- **64-bit integer runtime is incomplete in EPSON's SDK** — `__fixsfdi`, `__fixunssfdi`, `__floatdisf`, `__cmpdi2` were never implemented. compiler-rt must provide these. 64-bit args use register pairs: R12(lo)+R13(hi) for first arg, R14(lo)+R15(hi) for second.
- **Division is expensive** — 35 instructions for a single div. Default to library call (`__divsi3`), not inline expansion, to avoid code size explosion.
- **EPSON's C library (lib.lib / math.lib) has known bugs** — sin(), strtok(), pow(), strtod(), ispunct() were broken in the gcc33-era SDK libs. Resolved by newlib Phase 2 Stage B (2026-05): the SRF-converted `libio / liblib / libmath / libstring / libctype` are no longer built into sysroot or referenced from the link line. `-lc -lm` (newlib) is now the sole standard C/math source. Historical context retained here because the symbol map of legacy apps and the gcc33-built kernel SDK still exhibits the same bug surface.
- **Shift/rotate instructions do NOT support ext** — Manual states "シフト・ローテート命令を除き、ext命令による即値拡張が行えます". Max shift amount is 8 bits (imm4 mapping: 0000=0, ..., 0111=7, 1xxx=8). Shift > 8 must be split into multiple instructions in ISelDAGToDAG using MachineNodes (NOT PerformDAGCombine, which gets re-combined).
- **Class 1 memory ext displacement is UNSIGNED — negative offsets silently break** — `ext imm13 / ld.* [%rb]` zero-extends imm13. If the optimizer folds a negative offset (e.g., -2 → ext 8190), the CPU reads address `rb + 8190` instead of `rb - 2`. This caused pmdplay O1 bugs (parts not playing, loops stopping). The fix: use `immZExt13` (not `immSExt13`) in DAG patterns so negative offsets are never folded. See "ext Immediate Signedness Rules" section above.
- **SP-relative offsets are in scaled units, not bytes** — `ld.w [%sp+imm6]`: imm6 is in word units (×4). `ld.h`: halfword units (×2). `ld.b`: byte units (×1). `add/sub %sp, imm10`: word units (×4). The byte offset from eliminateFrameIndex must be divided by the scale factor before encoding. gcc33 encodes `ld.w [%sp+0xd]` for byte offset 52 (13 words × 4).
- **PC-relative relocations use branch instruction address as base** — For ext+ext+call/call.d/jp/jp.d patterns, REL_H/REL_M/REL_L all use the branch/call instruction's address (not the ext instruction's address) as PC reference. Same for REL21.
- **Conditional branch PC = instruction's own address, NOT next instruction** — S1C33 manual: `target = instr_addr + 2 × sign8`. `applyFixup` for `fixup_s1c33_pc_rel_8` uses `Offset = Value` (not `Value - 2`). The `Value - 2` form is only correct for `fixup_s1c33_pc_rel_21` where the fixup sits on the ext instruction 2 bytes before the branch. Getting this wrong causes back-edges to land 2 bytes off, potentially inside ext+ld pairs, causing loop-invariant hoisted loads to read 0.
- **crt0 must be compiled with -O1** — At `-O0`, the BSS-clearing loop counter lives at `[SP+0]`. If the kernel places SP at `bss_end`, the loop overwrites its own stack variable while clearing BSS, causing silent corruption. `tools/crt/Makefile` already sets `-O1` in `CFLAGS_CRT` — do not override it.
- **Backend uses SHT_RELA (not SHT_REL)** — `HasRelAddend=true` in `S1C33ELFObjectWriter.cpp`. Addends are stored in the `r_addend` field of RELA entries. This is essential for correctness with ELF mergeable sections (`.rodata.str1.1` etc.) where split relocations (ABS_H/M/L) with SHT_REL would each carry only partial addend bits, causing wrong merge lookups. All sysroot libraries (via srf2elf) also use SHT_RELA.
- **eliminateFrameIndex must remap opcodes for byte/halfword** — When a FrameIndex appears in LDUB_ri/LDB_ri/LDH_ri/LDUH_ri/STB_ri/STH_ri, the opcode must be changed to the SP-relative variant (LDUB_sp etc). LDW/STW were handled but byte/halfword were missing.
- **double args: no split across register/stack** — If only 1 register remains when a double arg arrives, both halves go to stack. No splitting one half to register and one to stack. Implemented via CCCustom handler.
- **Variadic function ABI: last named arg + varargs on stack** — When calling a variadic function, every named argument EXCEPT the last is passed per the normal CC (R12→R15, overflow to stack); the **last named argument and all variadic arguments** go on the stack, contiguously. This is because the SDK's stdarg.h uses `&(lastparm)` to get the stack address, which requires the last named arg + varargs to be in contiguous stack memory — but earlier named args (e.g. `sprintf`'s destination buffer) stay in registers, exactly as the gcc33-built kernel/SDK expect. The earlier "ALL args on the stack" rule was only accidentally correct for `printf` (whose sole named arg IS the last one) and silently corrupted `sprintf`/`fprintf`/etc. This cannot be expressed in TableGen (the CC has no notion of "last named param"), so it is implemented in C++ in `LowerCall` / `LowerFormalArguments`, which split the arg list at the last named parameter and run `CC_S1C33` on the register part. Do NOT implement a "spill register args in callee prologue" pattern like ARM/MIPS — the caller handles everything.
- **ret.d delay slot must not contain popn** — `ret.d` reads the return address from `[SP]` AFTER the delay slot executes. If `popn %rN` is in the delay slot (which restores SP), the return address is read from the wrong stack position. The delay slot filler excludes `popn` from `ret.d` slots.
- **Struct-by-value args go entirely on stack (§6.5.4)** — For `callee(struct _foo foo, int d)`, only `d` uses R12; `foo` is passed entirely via stack. Structs do NOT consume register slots. **Both** sides must agree: `LowerCall` (caller) excludes byval args from CC analysis and stores struct words directly to the outgoing stack area after the CC-assigned scalar stack args; `LowerFormalArguments` (callee) must mirror this — exclude byval args from CC analysis and hand ISel a FrameIndex pointer into the incoming stack area at the matching offset. The callee side was originally missing: byval pointers were run through the normal CC and expected in R12 while the caller put the struct on the stack, so any function receiving a struct by value (e.g. odemaru's `PDW_DrawBmpEx(DRAW_OBJECT2)`) read garbage. Existing tests only covered the caller side; `byval-struct.ll` now also tests callees.
- **`*_sp` memory ops must be rewritten to `*_ri` when their FrameIndex needs a register** — A bare `load (frameindex)` is selected (via Pat) as the SP-relative `LDW_sp` etc., which is correct *only while the frame index stays a (Target)FrameIndex*. But if that same frame index is also used as a value — e.g. a byval struct whose later fields are reached via GEP — `Select(ISD::FrameIndex)` must materialise it into a register through `ADJFI`. `ReplaceNode(FI, ADJFI)` then drops the ADJFI *register* into the `LDW_sp` immediate slot, producing `ld.w %rd, [%sp+%rN]` — invalid; the encoder degrades it to `[%sp+0]` and reads an uninitialised slot. The fix (`S1C33ISelDAGToDAG.cpp`): when `Select(ISD::FrameIndex)` decides it needs an ADJFI, it first collects every already-selected `*_sp` user and rebuilds each as its register-indirect `*_ri` form (`spToRiOpcode` map) taking the ADJFI register. This was the odemaru `PDW_DrawBmp` alignment-exception bug: `dobj.src` (byval struct field 0) read `[%sp+0]`, became an odd pointer, and faulted the kernel's halfword read in `pceLCDDrawObject`. Regression test: `recv_byval_large` in `byval-struct.ll`.
- **The stack is only 4-byte aligned and never realigned** — every `call` pushes a 4-byte return address, so SP % 8 alternates between call depths. `S1C33FrameLowering` therefore reports a non-realignable stack (frame objects clamped to 4), `S1C33ClampAllocaAlign` lowers over-aligned static allocas to 4 before ISel (otherwise SelectionDAG makes them dynamic allocations, which we cannot select), and clang's `allowsLargerPreferedTypeAlignment()` is false so `long long`/`double` locals are `align 4`. If an `align 8` frame object ever survives, the DAG folds `FI + 4` into `FI | 4` and silently hits the wrong word when SP % 8 == 4 (this broke `__moddi3` and most -O0 i64 code until 2026-12).
- **MinGlobalAlign=32 matches gcc33** — All global variables are aligned to at least 4 bytes. Without this, `const unsigned char[]` arrays (bitmap data) can land at odd addresses, causing unaligned access traps when SDK library code does halfword/word access on them. Set via `MinGlobalAlign=32` in the Clang target and `-a:0:32` in the data layout string.

## Default Library Link Order

Original P/ECE SDK convention (gcc33 era; for historical reference):
```
crt0.o crti.o [user .o files]
-lpceapi -lio -llib -lmath -lstring -lctype -lfp -lidiv
```

**Current order (BareMetal.cpp; newlib Phase 2 Stage B, 2026-05)**:
```
crt0.o crti.o [user .o files]
-lclang_rt.builtins-s1c33                 ← compiler-rt (replaced fp.lib / idiv.lib)
--start-group
  -lcxxrt
  -lpceapi                                 ← P/ECE kernel API stubs
  -lpceshim                                ← rand/srand/__assert_func shims (avoid newlib's malloc/stdio cascade)
  -lc -lm                                  ← newlib libc / libm
--end-group
```
The gcc33-era `-lio -llib -lmath -lstring -lctype` were dropped in Stage B and the SRF→ELF conversion of these libraries is no longer performed by `tools/crt/Makefile`. Libraries not in this list (`-lmuslib`, `-lsimple`, `-lsprite`, `-ldefinst`) are not included by default; apps link them explicitly.
