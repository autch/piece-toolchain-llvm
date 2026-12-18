# AGENTS.md — S1C33000 LLVM Backend

An LLVM/Clang/lld backend for the EPSON S1C33000 32-bit RISC core, targeting the Aquaplus P/ECE (S1C33209 SoC). Output must be ABI-compatible with the gcc33-built P/ECE kernel and SDK. All implementation phases are done and verified on real hardware; current work is fixes, optimization, and toolchain/runtime upkeep.

`DESIGN_SPEC.md` (Japanese) is the source of truth for architecture, ABI and design decisions. Read the relevant section before changing behavior it covers, and discuss before deviating from it. `docs/errata.md` records the hardware/compiler bugs behind most of the rules below. When P/ECE behavior is in question, gcc33 is the reference: divergence from gcc33 is the bug signal.

## Files and languages

- `llvm/`, `newlib/`, `picolibc/`, `tools/`: English only — code, comments, messages, and commit messages. Cite the Japanese manuals by section number only (e.g. "Core CPU Manual §2.5.12"); never quote Japanese text.
- `docs/`: Japanese is allowed.
- `sdk/`: reference material. Do not modify.

### Shift_JIS sources

Two kinds of files stay in Shift_JIS (CP932), not UTF-8:
1. Files with string literals for the P/ECE display (`pceFontPrintf`, `pceFontPutStr`, ...). The BIOS font renderer reads SJIS bytes, and Clang has no `-fexec-charset=`, so the source itself must be SJIS. Do not substitute `\xNN` escapes.
2. Files adopted from the EPSON/OeRSTED SDK that carry SJIS comments (e.g. `tools/crt/version_check.c`, `tools/crt/memcpy.s`, `tools/crt/memset.s`). Keep their encoding when editing.

Edit them through iconv: `iconv -f CP932 -t UTF-8 f > /tmp/x`, edit, `iconv -f UTF-8 -t CP932 /tmp/x > f`. Afterwards `file f` must not say `UTF-8`. Newly written files with no display strings are plain ASCII/UTF-8.

## Targets, CPUs, ABIs

- Triples: `s1c33-none-piece` (P/ECE apps, the build default; R8-absolute globals on) and `s1c33-none-elf` (bare metal; r8-abs off, opt in with `-mattr=+r8-abs`).
- CPUs: `-mcpu=c33std` (default; S1C33209 is an STD core with the hardware multiplier, `-mno-hwmul` removes it) and `-mcpu=c33pe` (C33 PE core, DESIGN_SPEC §2.4).
- ABI is S5U1C33000C:
  - args R12→R13→R14→R15, then stack; 64-bit values use pairs R12(lo)/R13(hi), R14/R15
  - return R10 (R10/R11 for 64-bit); sret pointer implicitly in R12
  - callee-saved R0–R3; scratch R4–R7 and R9
  - R8 reserved (kernel table base, always 0)
  - SP-based frame, no frame pointer
- S5U1C33001C (gnu33) is opt-in only (`-mabi=gnu33` / `-mattr=+gnu33-abi`: args R6–R9, return R4/R5, R15 reserved, R8 allocatable, r8-abs off), never the default, and rejected for `*-piece` triples (DESIGN_SPEC §3.6). Seeing R6–R9 args or an R4/R5 return in default-ABI output means something is using the wrong ABI.
- Only `s1c33-none-piece` is guaranteed compatible with P/ECE. gnu33 and C33 PE get compiler support only; their runtime is the user's job.

## Design decisions (from DESIGN_SPEC §5; discuss before changing)

1. R9 is caller-saved scratch and allocatable. The kernel's interrupt entry saves all GPRs (`pushn %r15`), and the pceapi stubs already treat R9 as scratch.
2. R8 is reserved and always 0 (kernel guarantee). Generated code never writes it. On `*-piece`, global loads/stores use `ext sym@ah / ext sym@al / ld.* [%r8]` (`*_ABS` pseudos, `R_S1C33_REL_AH/AL`, `FeatureR8AbsGlobal`). There is no movable GP for `.sdata`.
3. ext generation is pessimistic-then-relax: codegen emits the longest `ext+ext+op` form and the MC layer shrinks it.
4. `__attribute__((interrupt_handler))` emits `pushn %r15` / `popn %r15` / `reti`. ALR/AHR are saved and restored as well, like the kernel's `INT_BEGIN2`/`INT_END2`, whenever the handler multiplies, calls anything, or contains inline asm.
5. as33/pp33/ext33 syntax (`^H/^M/^L`, `@rh/@rm/@rl`, `x`-prefixed mnemonics) is not accepted; output is standard LLVM assembly. Direct PC-relative delayed calls such as `call.d label` or `call.d 4` are valid. `tools/asm33conv/` converts as33 sources.

## ext immediate signedness

ext keeps the signedness of the target instruction's immediate. Getting it wrong corrupts data silently. Full rules: DESIGN_SPEC §4.2.

- Signed, so ext+op sign-extends to 19/32 bits: `ld.w %rd, sign6`, `and/or/xor/not/cmp %rd, sign6`, and `jr*`/`call`/`jp` `sign8` (including `.d`).
- Unsigned, so ext+op zero-extends: everything else — `add/sub %rd, imm6`, `ld.* [%sp+imm6]` in both directions, and `add/sub %sp, imm10`.
- `ext imm13` + register-indirect `ld.*/st [%rb]` adds an unsigned displacement in [0, 8191]. Never fold a negative offset; use a separate `sub`. Patterns use `immZExt13` for this reason.
- `ext imm13` + `op %rd, %rs` becomes a 3-operand `%rd = %rs op zext(imm)`. This is selected as the `*_rri` pseudos, which ExpandExtPseudos expands to `*_rr_ext`. Out-of-range `add x, -C` is routed to `SUB_rri` via `negImmZExt26Over63`. `emitExtForImm()` takes `SignedImm6`.
- Shifts and rotates take no ext. Their imm4 encodes 0–8 (`1xxx` = 8). Split larger amounts in `ISelDAGToDAG::Select()` with MachineNodes, not in `PerformDAGCombine`: the generic combiner re-merges the shifts and the compiler hangs.

## Codegen rules

The history behind each rule is in `docs/errata.md`, and most rules have a regression test in `llvm/llvm/test/CodeGen/S1C33/`.

- **Flags:** ALU ops (add/sub/logic/shift/rotate) need `Defs = [PSR]`. Loads, including the immediate `ld.w %rd, sign6`, do not touch flags, so `MOV_ri6/19/32` and `LDW_SYM_EXT*` have no PSR def. Adding one breaks rematerialization.
- **`jp.d %rb` is never emitted** (hardware bug with DMA). Use `jp %rb`. `call.d %rb` and `ret.d` are fine.
- **Delay slots:**
  - Default fill: only the manual §2.5.12 whitelist. `-munsafe-delay-slots` extends it to what piece-emu accepts.
  - Never anything that reads SP in a `call.d`/`ret.d` slot, and never `popn` in a `ret.d` slot.
  - Never memory access, ext, a branch, or a multi-cycle op.
  - Widen the candidates only with evidence: manual evidence extends the whitelist, piece-emu evidence extends the unsafe list. Working on hardware is not enough. Details: `docs/delay-slot-filler.md`.
- **PC-relative fixups:**
  - Conditional branch target = the branch's own address + 2×sign8, so `fixup_s1c33_pc_rel_8` uses `Value`.
  - `fixup_s1c33_pc_rel_21` uses `Value - 2`, because it sits on the ext.
  - REL_H/M/L and REL21 are relative to the branch/call instruction, not the ext.
- **SP-relative encoding is scaled:** `ld.w [%sp+imm6]` is in words, `ld.h` in halfwords, `ld.b` in bytes, and `add/sub %sp, imm10` in words. SP offsets are never negative (asserted).
- **Frame indices:**
  - `eliminateFrameIndex` remaps byte/halfword `*_ri` ops to their `*_sp` forms.
  - When `Select(ISD::FrameIndex)` materializes an `ADJFI`, it rewrites already-selected `*_sp` users to `*_ri` (`spToRiOpcode`). Otherwise the register lands in the immediate slot.
  - `ISD::FrameIndex` must become `TargetFrameIndex` before pattern matching.
- **Stack alignment:** the stack is only 4-byte aligned and never realigned. The frame is non-realignable, `S1C33ClampAllocaAlign` clamps static allocas to 4, and clang's `allowsLargerPreferedTypeAlignment()` is false. An `align 8` frame object turns `FI+4` into `FI|4`, which is wrong.
- **Variadic calls:** named args before the last one follow the normal CC. The last named arg and all varargs go on the stack, contiguously, as SDK `stdarg.h` requires. This is done in C++ in `LowerCall`/`LowerFormalArguments`. There is no callee-side register spill.
- **double args** are never split between a register and the stack (CCCustom).
- **Struct-by-value** args go entirely on the stack and consume no registers, on both the caller and callee sides (DESIGN_SPEC §3.5; `byval-struct.ll`).
- **Alignment traps:** unaligned word/halfword access traps. memcpy/memset lowering and packed structs use byte access when alignment is unknown. `MinGlobalAlign=32` (`-a:0:32`) matches gcc33.
- **Objects:** use SHT_RELA (`HasRelAddend=true`). Split ABS_H/M/L relocations against mergeable sections need full addends.
- **Runtime calls:** division is a libcall (`__divsi3` etc.); inline step division is ~35 instructions. compiler-rt provides float, division, and 64-bit helpers, including those EPSON never shipped (`__fixsfdi`, `__cmpdi2`, ...).
- **Addresses:** the address space is 28-bit, and the upper 4 pointer bits are ignored by hardware.
- **Atomicity:** an `ext`+op pair is trap-masked, but the gap after a multi-instruction sequence is interruptible. This is safe on P/ECE because interrupts save all GPRs.
- **TableGen:** use TableGen for anything it can express. Never set `isMoveReg` on `MOV_rr`; `copyPhysReg` handles copies, and constants go through the `MOV_ri32` pseudo plus `expandPostRAPseudo`.

## Build and test

From the repo root, after any backend change:

```sh
make        # ninja clang llc lld ... in build/, then regenerate the tools/crt sysroot
make tests  # S1C33 lit tests (CodeGen, MC, clang Driver/CodeGen, lld)
```

- Never rebuild only `llc`. clang links the codegen library separately, so it would keep the old backend.
- Regenerate the sysroot whenever the calling convention, frame layout, or codegen changes.
- If you invoke ninja directly, use `-j4`.
- The CMake configuration is in `docs/setup.md`.
- `tools/crt` builds crt0 with `-O1` on purpose: at `-O0` the BSS-clear loop counter lives on the stack and gets cleared. Do not override it.
- Write lit tests alongside every encoding, calling-convention, or relaxation change.

## Runtime and link

- Pipeline: `.c` → clang → ELF `.o` → `ld.lld` (default script `$SYSROOT/lib/piece.ld`) → `.elf` → `ppack` → `.pex`.
- Entry points are the kernel callbacks `pceAppInit` / `pceAppProc` / `pceAppExit`. Kernel APIs live at fixed ROM addresses and are reached through the `libpceapi` stubs (`gen_pceapi.py`).
- libc is **picolibc** (default). `make -C tools/crt NEWLIB=1` builds newlib, kept only for rollback, and it also requires reverting the driver's link group.
- P/ECE SDK headers are under `tools/crt/include/` and the library directories (`tools/simple`, `tools/sprite`). `sdk/include/` is reference only.
- Default link (`clang/lib/Driver/ToolChains/PIECE.cpp`):
  ```
  crt0.o crti.o [objs] -lclang_rt.builtins-s1c33
  --start-group -lcxxrt -lpceapi -lpicortt -lpceshim -lc -lm --end-group
  ```
  `-mprintf=`/`-mscanf=` select picolibc variants via `--defsym`. Apps link `-lsimple`, `-lsprite`, `-lmuslib`, and `-ldefinst` explicitly.
- Linker symbols: `docs/piece-symbols.md`.

## Reference documents

`docs/s1c33000_quick_reference.md` is the first stop for ISA, encoding, registers, memory map, and traps. Use the PDFs (all under `docs/`) only for what it lacks:

| Document | Contents |
|---|---|
| `S1C33000 コアCPUマニュアル 2001-03.pdf` | ISA, encoding, pipeline, traps (STD core) |
| `S1C33 Family C33 PE コアマニュアル.pdf` | C33 PE core differences (`-mcpu=c33pe`) |
| `S1C33 Family Cコンパイラパッケージ.pdf` | S5U1C33000C ABI §6.5, as33/ext33, SRF format |
| `S1C33 Family C-C++コンパイラパッケージ S5U1C33001C マニュアル Ver.4.0.0.pdf` | gnu33 ABI §6.4 (`-mabi=gnu33`) |
| `S1C33209,201,222テクニカルマニュアル PRODUCT・FUNCTION.pdf` | memory map, peripherals, multiplier |
| `S1C33 family スタンダードコア用アプリケーションノート.pdf` | interrupt patterns, boot |
| `docs/errata.md` | CPU / compiler / library errata |
| `docs/emulator-agent-guide.md` | running codegen output on piece-emu: bare-metal test suite, `--trace`, LLDB over GDB RSP (paths relative to `piece-emu/`) |

Code conventions:
- Target name `S1C33`; files under `llvm/llvm/lib/Target/S1C33/`.
- Comment non-obvious encoding choices with a manual § reference.
- When unsure how to implement something, look at the RISC-V, AVR, MIPS, and Lanai backends (DESIGN_SPEC §10).
