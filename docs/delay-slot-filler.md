# ディレイスロット充填パスの候補命令規定

`S1C33DelaySlotFiller.cpp`（`llvm/llvm/lib/Target/S1C33/`）が、ディレイド分岐の
直後1命令（ディレイスロット）に既存命令を移動して充填するパス。本書はその
**候補命令の選定規定**と、**マニュアル規定・エミュレータ・実機との関係**をまとめる。

関連: DESIGN_SPEC.md §4.3、`docs/errata.md`、CPUマニュアル pp.30 §2.5.12。

## 方針（2026-12 改定）

| モード | 許可する命令 |
|---|---|
| 既定 | **マニュアル §2.5.12 のホワイトリストのみ** |
| `-munsafe-delay-slots`（`-mattr=+unsafe-delay-slots`） | ホワイトリスト ＋ piece-emu が受け入れる 1 サイクル・メモリ非アクセス命令の一部 |

`-mno-unsafe-delay-slots` で既定に戻せる。clang では関数属性
`"target-features"` に載るので、LTO でもコンパイル時の指定がそのまま効く。

### 以前の方針からの変更点

旧実装は「1サイクル・メモリ不可・ext不可・分岐不可」を満たせばよい**ブラックリスト方式**
で、ホワイトリスト外の `ld.b/ub/h/uh %rd, %rs` や `ld.w %rd, %ss` もスロットに入れていた。
これにより `call.d %rb` のスロットに `ld.w %r12, %sp` が入るバグがあった（下記）。
BBK 9288 移植プロジェクト（HelloClyde/BBK9288-gam4980 の `toolchain/9288-gnu33-abi.patch`）
が独自に見つけて修正していたものを、本ツールチェインでも再現・修正した。

改定時に実アプリ（pmdplay / fpkplay / BlackWings / odemaru / jien / dhrystone）を
既定と `-munsafe-delay-slots` でビルド比較したところ、逆アセンブル結果は完全に一致した。
ホワイトリスト化によるコード品質への影響は、実用上ほぼない。

## マニュアル規定・エミュレータ・実機の 3 層

1. **マニュアル（最も厳格）**: §2.5.12 がディレイド命令をホワイトリストで列挙し、
   それ以外は「動作が不定となるため禁止」。列挙されているのは
   `ld.w %rd,%rs` / `ld.w %rd,sign6` / `add` / `sub`（`%sp,imm10` 含む）/ `adc` / `sbc` /
   `mlt.h` / `mltu.h` / `cmp` / `and` / `or` / `xor` / `not` /
   `srl` / `sll` / `sra` / `sla` / `rr` / `rl`（`%rs` と `imm4`）/
   `scan0` / `scan1` / `swap` / `mirror`。
2. **piece-emu（中間）**: `src/core/cpu_core.cpp` の `delay_slot_class()` が
   - DC_OK: マニュアル列挙 ＋ `nop` ＋ `ld.w %rd,%ss` / `ld.w %sd,%rs`（EPSON idiv.lib が使用）
   - DC_SOFT（既定は警告、strict で fault）: `ld.b/ub/h/uh %rd,%rs`、div ステップ、`slp`/`halt`
   - DC_HARD（fault）: メモリアクセス・多サイクル・分岐・ext

   に分類する。
3. **実機（最も寛容）**: 過去の検証で `mlt.w`・メモリアクセス・`ext` もスロットで動作した。
   本バックエンドはこれらを使わない。

`-munsafe-delay-slots` で追加される命令は piece-emu の DC_OK / DC_SOFT の範囲に限る。
`ld.b/ub/h/uh %rd,%rs` は DC_SOFT なので、このフラグで作ったバイナリは
piece-emu の strict モードでは `delay_slot_soft` で停止する。

## 候補命令の判定

### 1. 命令単体 — `isDelaySlotCandidate()`

- 既定: `isManualDelaySlotInstr()`（マニュアル列挙をオペコードで照合）に一致するもののみ。
- unsafe: さらに `isUnsafeDelaySlotInstr()` の命令を許可する。

  | 命令 | piece-emu 分類 |
  |---|---|
  | `ld.b/ub/h/uh %rd, %rs` | DC_SOFT |
  | `ld.w %rd, %sp/%psr/%alr/%ahr` | DC_OK |
  | `ld.w %alr/%ahr, %rs` | DC_OK |

- どちらのモードでも SP を定義する命令（`add/sub %sp`）は拒否。
- `ld.w %psr, %rs` / `ld.w %sp, %rs`、div ステップ、`slp` / `halt` はどちらのモードでも使わない。

ホワイトリスト方式なので、新しい命令を TableGen に追加してもスロットに入ることはない。
入れたい場合は、マニュアル列挙に該当するか確認してから `isManualDelaySlotInstr()` に加える。

### 2. 分岐との競合 — `hasBranchHazard()`

- `call.d %rb`: 候補が分岐先レジスタを定義しないこと。
- **`call.d` / `ret.d`: 候補が SP を読まないこと（フラグに関係なく常に）。**
  `call.d` は戻り番地を積んで SP を 4 減らしてからスロットを実行し、`ret.d` は
  SP を 4 増やしてからスロットを実行する。スロットで SP を読むと ±4 ずれた値になる。
  `fp(&local)` で `ld.w %r12, %sp` がスロットに入ると、callee には戻り番地の
  格納位置が渡ってしまう。`jp.d` は SP を動かさないので、unsafe 時は許可する。

### 3. 介在命令との依存 — `hasRegisterHazard()`

候補とそれ以降の介在命令との def-use / def-def ハザードを調べる（暗黙オペランド含む）。
`PUSHN` / `POPN` のレンジ作用は `definesRegisterSemantically()` /
`readsRegisterSemantically()` で展開する。`ld.w %alr/%ahr, %rs` は `hasSideEffects`
付きなので、副作用命令やインラインアセンブリを越えては移動しない。
介在命令に条件分岐がある候補や、直前が `EXT` の候補は使わない。

## 対象とする分岐

| 変換元 | 変換先 |
|---|---|
| `JP_i`   | `JP_D_i`   |
| `RET`    | `RET_D`    |
| `CALL_r` | `CALL_r_D` |

直接呼び出し `call sym` は対象外。`jp.d %rb` はハードウェアバグのため生成禁止
（DESIGN_SPEC.md §4.3、errata §1）。候補がなければ非ディレイド形のまま残す。

## テスト

- `llvm/test/CodeGen/S1C33/delay-slot.ll` — 基本動作
- `llvm/test/CodeGen/S1C33/delay-slot-allowlist.ll` — 既定と unsafe の差、`call.d` の SP 読み出し禁止
- `llvm/test/CodeGen/S1C33/multiply.ll` — `ld.w %r10, %alr/%ahr` は unsafe 時のみ `ret.d` のスロットへ
- `clang/test/Driver/s1c33-unsafe-delay-slots.c` — ドライバフラグ

## 参照ファイル

- 実装: `llvm/llvm/lib/Target/S1C33/S1C33DelaySlotFiller.cpp`、機能定義 `S1C33.td`（`FeatureUnsafeDelaySlots`）
- 仕様: `DESIGN_SPEC.md` §4.3
- マニュアル: コアCPUマニュアル pp.30 §2.5.12
- エミュレータ: `piece-emu/src/core/cpu_core.cpp`（`delay_slot_class()`）
- ハードウェアバグ: `docs/errata.md`（`jp.d %rb`）
