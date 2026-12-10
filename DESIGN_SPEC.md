# S1C33000 LLVM Backend — 設計仕様書

## 1. プロジェクト概要

### 1.1 目的

アクアプラス P/ECE（S1C33209搭載）の開発環境を、LLVM/Clangベースで再構築する。P/ECE SDKの既存ライブラリおよびカーネルAPIとABI互換でリンク可能なバイナリを生成することが最終目標。

### 1.2 スコープ

| 項目 | 対応状況 |
|---|---|
| gcc33（S5U1C33000C）向けCソースのコンパイル | **対応**（ABI準拠、構造体/double引数渡し検証済み） |
| P/ECE SDK ライブラリ機能の提供 | **対応**（ソースビルド / 自動生成 / LLVM 再実装、SRF→ELF 変換は通常ビルドでは不使用） |
| P/ECE カーネルAPIの呼び出し | **対応**（ABI互換 + ヘッダ提供） |
| Clang → リンク → .pex のワンコマンドビルド | **対応**（sysroot + ToolChain + ppack） |
| 既存の純正アセンブリソース(.s)の互換性 | **asm33conv経由で対応**（§10.6準拠、一部カテゴリ未実装） |
| インラインasmの基本命令 | **対応**（LLVMのMCレイヤーでパース） |
| インラインasmの拡張命令（x付きニーモニック） | **対象外**（基本命令に書き下す必要あり） |
| 出力形式 | **ELF**（エプソン純正SRFではない） |
| .pex 生成 | **対応**（ppack ELF対応版） |
| デバッガ連携 | **DWARF**（db33の.def形式ではない） |
| ROMイメージ生成 | `llvm-objcopy -O binary` で対応 |

### 1.3 互換ABI

既定は S5U1C33000C（gcc33）のABIに準拠する。S5U1C33001C（xgcc）のABIとは**異なる**ため混同しないこと。P/ECE SDKの既存バイナリ（.lib）はすべてS5U1C33000C ABIでコンパイルされているため、これとの互換は必須要件。

S5U1C33001C ABI は `-mabi=gnu33` で選択できる（最小構成、§3.6）。P/ECE 向けの既定は変わらない。

| | S5U1C33000C（既定、`-mabi=gcc33`） | S5U1C33001C（`-mabi=gnu33`） |
|---|---|---|
| Callee-saved | R0〜R3 | R0〜R3 |
| Scratch | R4〜R7, R9 | R10〜R14（R4〜R9 も戻り値/引数設定前は scratch） |
| GP | R8(カーネルテーブルベース=0x0) | — |
| 戻り値 | R10, R11 | R4, R5 |
| 引数 | R12〜R15 | R6〜R9 |
| データエリアポインタ | なし | R15（`-medda32` 指定時は未使用） |

S5U1C33001C 列は S5U1C33001C マニュアル Ver.4.0.0 §6.4.3〜6.4.4 による。以前この表ではデータエリアポインタを R12〜R15 としていたが、Ver.4.0.0 の記述は R15 のみである（旧記述の出典は未確認）。

### 1.4 P/ECE SDK構成とLLVM側の対応

P/ECE SDKは以下の構成要素からなる。LLVMツールチェインで開発する際、それぞれどう扱うか。

**カーネル（BIOS）— ROM常駐:**

カーネルはP/ECE本体のROMに書き込まれており、固定アドレスでAPI関数を提供する。アプリケーションは `pceAppInit()` / `pceAppProc()` / `pceAppExit()` を実装し、カーネルからコールバックされる。`pceLCDTrans()`、`pcePadGet()` 等のシステムAPIもカーネルが提供する。

→ カーネル側の関数アドレスは `pcekn.sym` から得られる。LLVMツールチェインでは、これらのシンボルをリンカスクリプトまたはヘッダで宣言して利用する。コードの生成・リンクではなくABI互換のみが要件。

**SDKライブラリ（SRF形式バイナリ、ソース非提供）:**

スタートアップオブジェクト:

| オブジェクト | 内容 | LLVM側の対応 |
|---|---|---|
| `cstart.o` | スタートアップコード（pceAPPHEAD + pceAppInit00） | **`tools/crt/crt0.c` からビルド** → `crt0.o` |
| `defnotify.o` | pceAppNotify デフォルト実装 | **`tools/crt/defnotify.c` からビルド** → `crti.o` |

標準リンクライブラリ（リンク順序）:

| 順序 | ライブラリ | 内容 | LLVM 側の対応 |
|---|---|---|---|
| 1 | `pceapi.lib` | P/ECE カーネル API スタブ（pceLCDTrans 等） | **`tools/crt/gen_pceapi.py` がカーネル ROM シンボル表 `vector.h` から自動生成**（`libpceapi.a`） |
| 2 | （新規） | picolibc のリターゲット層（stdout を捨てる console、`sbrk`） | **`libpicortt.a`**（tools/picortt/ ソースビルド） |
| 3 | （新規） | libc の `rand`/`srand`/`__assert_func` を小型版に差し替えるシム | **`libpceshim.a`**（tools/pceshim/ ソースビルド） |
| 4 | （picolibc） | C 標準ライブラリ（`printf` / `malloc` / `strtod` / `setjmp` / `memset` / `isalpha` / 等） | **picolibc `libc.a`** |
| 5 | （picolibc） | 数学関数（`sin` / `cos` / `pow` / `sqrt` 等） | **picolibc `libm.a`** |
| 6 | `fp.lib` | 浮動小数点演算（`__addsf3`, `__divsf3` 等） | **compiler-rt で置き換え**（`libclang_rt.builtins-s1c33.a`） |
| 7 | `idiv.lib` | 整数除算（`__divsi3`, `__modsi3` 等） | **compiler-rt で置き換え**（同上） |
| — | `io.lib` / `lib.lib` / `math.lib` / `string.lib` / `ctype.lib` | gcc33 era の SDK C ライブラリ | **削除（newlib Phase 2 Stage B、2026-05-15）** — 全シンボルを libc で代替 |

**C ライブラリの経緯**: newlib Phase 2 で SDK の C ライブラリを newlib に置き換え（Stage A 2026-04-28 で newlib 優先の並列リンク、Stage B 2026-05-15 で SDK ライブラリを完全削除）、lib.lib のバグ（sin / pow / strtod / strtok / ispunct）は解消した。その後 2026-06-17 に既定の libc を picolibc に切り替えた（§5.8.3）。newlib は `make -C tools/crt NEWLIB=1` で組めるロールバック用に残してある。

上記以外のライブラリ（`libmuslib.a` / `libsimple.a` / `libsprite.a` / `libdefinst.a`）はアプリケーション側で必要に応じて明示的にリンクする。これらはすべて `tools/{muslib,simple,sprite}/` のソースから LLVM でビルドされる。

srf2elf は .o（SRF オブジェクト）と .lib（lib33 アーカイブ）の両方に対応済みだが、通常ビルドフローでは使われない（開発時専用ターゲット `make regen-builtins-asm` で fp.lib / idiv.lib のアセンブリ回収に用いるのみ）。lib33 アーカイブのフォーマットは `docs/lib33_format.md` を参照。

リンクコマンド例（clang ドライバが自動で組むリンク順。`clang/lib/Driver/ToolChains/PIECE.cpp` の `PIECEToolChain`（BareMetal の派生）を参照）:
```
ld.lld -T <sysroot>/lib/piece.ld crt0.o crti.o hello.o \
  -lclang_rt.builtins-s1c33 \
  --start-group \
    -lcxxrt -lpceapi -lpicortt -lpceshim \
    -lc -lm \
  --end-group \
  -o hello.elf
```

`-lpicortt` は picolibc の弱い `stdin`/`stdout`/`stderr` と `sbrk` を上書きするため、`-lpceshim` は picolibc の `__assert_func`（stdio を引き込む）を隠すため、どちらも `-lc` より前に置く。`-mprintf=` / `-mscanf=` を指定すると、ドライバがライブラリの前に `--defsym=vfprintf=__<variant>_vfprintf` などを出して picolibc の printf/scanf の版を選ぶ（§5.8.3）。

fp.lib と idiv.lib は compiler-rt で置き換え済み。lib.lib のエラッタ（§6 参照）は libc の置き換えで解消済み。詳細は `docs/build-howto.md` および §5.8 を参照。

**SRF→ELF変換ツール（srf2elf）:**

srf2elfはSRFオブジェクトファイル(.o)のELF変換に対応済み。SRFフォーマットの仕様はCコンパイラマニュアルの Appendix「srf33ファイルの構造」に記載（ただしe_scnndxのサイズに誤記あり、errata.md参照）。

変換で対処すべき主な要素:
- セクション情報（コード/データ/BSS）のELFセクションへの写像
- シンボルテーブルの変換
- リロケーション情報の変換（SRF固有のリロケーション型→ELF定義のリロケーション型）

**ビルドフロー比較:**

```
[純正SDK]
  pcc33 hello.c
    → gcc33 → ext33 → as33 → lk33(+boot.o +pceapi.lib +lib.lib +fp.lib +idiv.lib ...)
    → hello.srf → ppack → hello.pex

[LLVM ツールチェイン]
  clang hello.c
    → LLVM backend → ELF .o
    (--target=s1c33-none-piece は LLVM_DEFAULT_TARGET_TRIPLE で既定済み、明示不要)
  picolibc (meson build, tools/crt/Makefile)
    → libc.a / libm.a (S1C33 ABI 準拠)
  gen_pceapi.py vector.h
    → libpceapi.a にソースから生成
    (fp.lib/idiv.lib は compiler-rt、io/lib/math/string/ctype は picolibc、
     simple/sprite/muslib は tools/{simple,sprite,muslib}/ のソース、
     pceapi も vector.h からの生成に移行したため SDK .lib の SRF→ELF
     変換は通常ビルドで一切不要)
  ld.lld -T piece.ld crt0.o crti.o hello.o \
      -lclang_rt.builtins-s1c33 \
      --start-group \
        -lcxxrt -lpceapi -lpicortt -lpceshim \
        -lc -lm \
      --end-group
    → hello.elf → ppack → hello.pex
```

**P/ECE メモリマップ:**

```
0x000000  内蔵RAM 8KB（システム使用）割込みベクタ、APIテーブル
0x001000  |ユーザ使用可
0x002000  |スタックの底、内蔵RAM末尾
0x100000  外付けSRAM 256KB — アプリヘッダ
0x100020  |アプリコード開始
0x1xxxxx  |BSS末尾
0x1yyyyy  |（アプリヘッダで指定すれば）スタックの底
0x1zzzzz  |ヒープ開始
0x13D000  |システムワーク
0x140000  |(SRAM末尾)
0xC00000  外付けフラッシュ（512KB〜2MB）リセットベクタ＋緊急カーネル
0xC02000  |通常カーネル開始
0xC0C000  |フォント
0xC28000〜 |ファイルシステム
```

**アプリケーション実行モデル:**

P/ECEのアプリファイル `.pex` はフラッシュ上のファイルシステムに圧縮格納されている。アプリ起動時にカーネルがSRAMの 0x100000 に展開し、エントリポイントを呼び出す。

このため:
- ユーザアプリのエントリポイントは **0x100000**
- .text, .rodata, .data, .bss すべてがSRAM上に配置される
- ROM→RAMコピー（LMA/VMA分離）は不要
- リンカスクリプトは全セクションを 0x100000 から素直に配置するだけでよい
- アプリが使えるSRAM領域は 0x100000〜0x13D000（244KB）

**アプリケーションヘッダ (pceAPPHEAD):**

0x100000 の先頭にはアプリケーションヘッダ構造体が配置されなければならない。カーネルはこの構造体を読んでアプリの各コールバック関数を呼び出す。

```c
typedef struct _pceAPPHEAD {
    unsigned long signature;                     // +0  シグネチャ 'pCeA' (0x41654370 LE)
    unsigned short sysver;                       // +4  システムバージョン
    unsigned short resv1;                        // +6  予約(=0)
    void (*initialize)( void );                  // +8  初期化関数 → pceAppInit
    void (*periodic_proc)( int cnt );            // +12 処理関数 → pceAppProc
    void (*pre_terminate)( void );               // +16 終了前関数 → pceAppExit
    int (*notify_proc)( int type, int param );   // +20 通知関数
    unsigned long stack_size;                    // +24 スタックサイズ
    unsigned char *bss_end;                      // +28 BSSの終了アドレス
} pceAPPHEAD;
```

リンカスクリプトへの要件:
- pceAPPHEAD（cstart.o の pceAppHead セクション）が必ず 0x100000 の先頭に配置されること
- bss_end フィールドはリンク時に .bss セクションの末尾アドレスで解決される
- pceAPPHEAD の直後に実際のコード（pceAppInit00 等のSDKラッパー）が続く

**lk33 互換ブロックシンボル:**

lk33 は各ブロック（セクション）に対して `__START_<name>`, `__END_<name>`, `__SIZEOF_<name>` の3シンボルを自動生成する（§12.6.5）。lld にはこの自動生成機能がないため、piece.ld で明示的に定義する。

デフォルトで定義するシンボル（cstart.c 等が参照）:
```
__START_DEFAULT_CODE / __END_DEFAULT_CODE / __SIZEOF_DEFAULT_CODE
__START_DEFAULT_DATA / __END_DEFAULT_DATA / __SIZEOF_DEFAULT_DATA
__START_DEFAULT_BSS  / __END_DEFAULT_BSS  / __SIZEOF_DEFAULT_BSS
```

**内蔵RAMへの配置:**

S1C33209 の内蔵RAMのユーザ領域（0x001000〜0x002000、4KB）は SRAM より高速にアクセスできる。lk33 では仮想ブロック（`@` 付き）として都度配置していたが、本ツールチェインでは `piece.ld` と `crt0.o` が標準で対応している:

| セクション | 内容 | 配置 |
|---|---|---|
| `.fastrun` | 高速に実行したいコード | VMA=IRAM、LMA=SRAM、crt0 がコピー |
| `.fastdata` | 初期値付きデータ | VMA=IRAM、LMA=SRAM、crt0 がコピー |
| `.fastbss` | 初期値なしデータ | IRAM、NOLOAD、crt0 がゼロクリア |

関数や変数は `__attribute__((section(".fastrun")))` などで配置する。`__firam_end` は配置物の直後の空き IRAM アドレス。`_stacklen`（`pceAppHead.stack_size`）が 0 のときはスタックが 0x2000 から IRAM を下へ伸びるため、`__firam_end` との衝突を避けるのはアプリの責任になる。`_stacklen > 0` ならスタックは SRAM 側に移る。使い方と制約の詳細は `docs/iram-placement.md`。

---

## 2. ターゲットアーキテクチャ仕様

### 2.1 基本特性

- **アーキテクチャ**: S1C33000 — 32ビットRISC、ロード・ストア型
- **命令長**: 16ビット固定（ext命令による即値拡張あり）
- **エンディアン**: リトルエンディアン
- **アドレス空間**: 28ビット（256MB）、上位4ビットは無視される
- **パイプライン**: 3段（Fetch → Decode → Execute）
- **ディレイドブランチ**: あり（分岐命令の直後1命令がディレイスロット）

### 2.2 レジスタセット

**汎用レジスタ（32ビット × 16本）:**

| レジスタ | ABI上の用途 | LLVM分類 |
|---|---|---|
| R0〜R3 | Callee-saved | CalleeSavedRegs |
| R4〜R7 | Scratch（caller-saved） | 一時レジスタ |
| R8 | カーネルテーブルベースポインタ（常に 0x0） | Reserved |
| R9 | Scratch（caller-saved、R4〜R7と同格） | 一時レジスタ |
| R10 | 戻り値（32bit以下 / doubleの下位ワード） | RetValReg |
| R11 | 戻り値（doubleの上位ワード） | RetValRegHi |
| R12〜R15 | 引数渡し（最大4ワード） | ArgRegs |

**特殊レジスタ:**

| レジスタ | 用途 |
|---|---|
| PC | プログラムカウンタ（28ビット有効） |
| SP | スタックポインタ |
| PSR | プロセッサステータスレジスタ（N, Z, V, C フラグ） |
| ALR | 算術演算ローレジスタ（乗除算・MAC結果の下位32ビット） |
| AHR | 算術演算ハイレジスタ（乗除算・MAC結果の上位32ビット / 除算の余り） |

### 2.3 データ型

| C型 | サイズ | アライメント |
|---|---|---|
| char | 1バイト | 1バイト |
| short | 2バイト | 2バイト |
| int / long | 4バイト | 4バイト |
| pointer | 4バイト | 4バイト |
| float | 4バイト（IEEE754） | 4バイト |
| double | 8バイト（IEEE754） | 4バイト |
| long long | 8バイト | 4バイト |

DataLayout文字列: `e-m:e-p:32:32-i1:8-i8:8-i16:16-i32:32-i64:32-f32:32-f64:32-a:0:32-n32-S32`

> `a:0:32` は gcc33 互換のグローバル変数最低アライメント（4バイト）。SDK描画関数がビットマップデータにワード/ハーフワードアクセスするため必須。

### 2.4 C33 PE コア（`-mcpu=c33pe`）

P/ECE の S1C33209 は C33 STD コアだが、後継の C33 PE コアも `-mcpu=c33pe`（llc / llvm-mc でも `-mcpu=c33pe`）で対象にできる。出典は「S1C33 Family C33 PE コアマニュアル」（docs/）。**実機もエミュレータもない**（piece-emu は STD のみで、PE 対応の予定はない）ため、検証はマニュアル記述と lit テストに留まる。扱いは S5U1C33001C ABI（§3.6）と同じく「マニュアルどおりに作ってあるが未検証」。

- **CPU 名:** コア名で指定する。`c33std`（C33 STD コア、既定）と `c33pe`（C33 PE コア）。S1C33209 は STD コアに周辺回路を集積した SoC の型番なので CPU 名には使わない（以前の `s1c33209` / `generic` は廃止）。サブターゲット機能は `+c33pe`（`FeatureC33PE`）。clang は `-mcpu=c33pe` で `__s1c33_pe__` を定義する。ABI は CPU と独立で、`-mabi=gnu33` と組み合わせることもできる。
- **乗算器:** STD コアではオプションの周辺回路なので CPU 名から切り離し、独立した機能 `hwmul` にしている。既定で有効（`c33std` の既定機能に含む。P/ECE の S1C33209 は搭載）で、clang `-mno-hwmul`（llc / llvm-mc では `-mattr=-hwmul`）で無効にでき、乗算は `__mulsi3` 呼び出しになる。`__mulsi3` は乗算器なしでビルドして sysroot の builtins に入れてあるが、builtins のほかの関数や libc などは乗算器ありでビルドしているので、乗算器のない STD システムでは別途ランタイムが要る。PE コアは乗算器を必ず持つので、`hwmul` の有無にかかわらず乗算命令を使う（`c33pe` が `hwmul` を含意する形にすると、`-hwmul` で `c33pe` まで外れてしまうため、述語側で「`hwmul` または `c33pe`」としている）。
- **PE で削除された命令**（`div0s`/`div0u`/`div1`/`div2s`/`div3s`、`mac`、`scan0`/`scan1`、`mirror`）は述語 `IsC33STD` 付きで、PE ではアセンブラが `instruction requires: C33 STD core` で拒否する。コード生成でこれらを使うのは `bitreverse`（`mirror`+`swap`）だけで、PE では `BITREVERSE` を Expand にしている。
- **PE で追加された命令**（`push`/`pop`、`pushs`/`pops`、`jpr`/`jpr.d`、`swaph`、`psrset`/`psrclr`、`ld.c`/`do.c`/`ld.cf`、特殊レジスタ `%ttbr`/`%idir`/`%dbbr`/`%pc`）は述語 `IsC33PE` 付きで、アセンブラと逆アセンブラが扱う。符号位置は STD の命令と重ならない。コード生成で使うのは 16〜31 ビットのシフトと `swaph`（`rotr(bswap x, 16)` 等）だけ。`push`/`pop` はプロローグで使えるが、callee-saved が R0〜R3 と連続しているので `pushn`/`popn` で足りる。`psrset`/`psrclr` はコンパイラが生成する場面がない。
- **シフト・ローテート:** PE は 0〜31 ビット。クラス 4 の 4 ビットフィールドは PE では 0〜15 のそのままの値（STD の「1xxx は 8」ではない）、16〜31 はクラス 1 の op2=11 に置かれた別エンコーディング（フィールドは値−16）。レジスタ指定のシフト量は `rs[4:0]`。PE のコード生成では、定数のシフト・ローテートは 1〜31 のどれでも 1 命令（`S1C33DAGToDAGISel::selectPEShiftImm`）、可変量の i32 シフト・ローテートもレジスタ指定の 1 命令にする（STD の `VSRL` 等のループ展開は使わない。32 以上の量は IR 上 poison なので `rs[4:0]` での切り捨ては問題にならない）。
- **遅延スロット:** PE の一覧（PE マニュアル §5.14.2）に切り替える。STD との差は `mlt.h`/`mltu.h` が外れ（PE では 5 サイクル）、`ld.b/ub/h/uh %rd,%rs`、`swaph`、`ld.c`、16〜31 ビットのシフトが加わる点。`jp.d %rb` は PE でも使わない（DMA エラッタが PE にあるかはマニュアルから判断できないため）。
- **ext:** 3 個以上の連続は PE では未定義命令例外になるが、アセンブラは STD でも 3 個以上を拒否している。2 個の ext による PC 相対分岐の変位の組み立て（`{imm13[12:3], imm13', sign8, 0}`）は STD と同じ。
- **フラグ:** PE の論理演算は V をクリアする（STD は変更しない）。コード生成は条件分岐の直前に必ず `cmp` を置き、論理演算のフラグを流用しないので影響はない。
- **ランタイム:** sysroot の `lib/libclang_rt.builtins-s1c33.a` は fp.lib / idiv.lib 由来の手書きアセンブリを含み、STD 専用（ステップ除算・`scan1` を使い、レジスタ指定シフトの量が 8 で頭打ちになる STD の挙動に依存する箇所もある）。PE 用には、それらをすべて compiler-rt の C 実装に置き換えた `lib/c33pe/libclang_rt.builtins-s1c33.a` を別にビルドする。**サポート方針:** gnu33 ABI（§3.6）と C33 ADV/PE への対応は、このアーキテクチャ向けにほかにオープンソースでモダンな C/C++ コンパイラがないための便宜として提供する。ターゲット環境への適合性とそのためのランタイムの準備はエンドユーザーの責任で、互換性を確保するのは `s1c33-none-piece`（P/ECE のハードウェア・ソフトウェア）だけ。PE 向けに用意するのは、ターゲットのハードウェアや OS/FW に依存しない compiler-rt builtins までで、**freestanding 環境しか用意しない**。crt0 / crti（ターゲットのハードウェアと OS/FW に依存する）や libc・libm などの C ランタイム、P/ECE 用ライブラリ（libsimple / libsprite / libmuslib）は PE 向けには提供しない（STD ビルドのものは STD 専用命令や PE で許されない遅延スロットの命令を含みうるので、PE のコードにリンクしてはいけない）。ドライバ（`BareMetal` のコンストラクタ）は `-mcpu=c33pe` のとき `<sysroot>/lib/c33pe` を `<sysroot>/lib` より前の検索パスに入れるので、`-nostartfiles -nodefaultlibs -lclang_rt.builtins-s1c33` のように builtins だけを明示的にリンクすれば PE 用が選ばれる。ユーザーの `-L` はさらに前に来る。FP builtins は手書き asm でなく C 実装なので、STD 用より大きい。

---

## 3. 呼び出し規約

### 3.1 引数渡し

- 引数はR12→R13→R14→R15の順に格納（最大4ワード）
- 4ワードを超える引数はスタック渡し
- double型は2レジスタを消費し、空きが2つなければスタックに回す
- 構造体の値渡しは原則スタック経由。ただし1要素・32ビット以内の構造体はレジスタ渡し（§3.5）。可変引数関数呼び出しは別規約（§3.4）
- 構造体を返す関数は、結果格納先のポインタがR12に暗黙の第1引数（sret）

### 3.2 戻り値

- 32ビット以下: R10
- 64ビット（double等）: R10（下位）+ R11（上位）
- 構造体: R12に渡されたポインタ経由で書き込み（sret）

### 3.3 スタックフレームレイアウト

高アドレスから低アドレス方向に:
```
+------------------------+ ← 呼び出し元のSP
| リターンアドレス       |    (call命令がスタックにプッシュ)
+------------------------+
| レジスタ退避領域       |    (R3, R2, R1, R0 — 使用分のみ、pushn/popnで操作)
+------------------------+
| ローカル変数領域       |
+------------------------+
| 引数領域（callee用）   |    (4ワード超の引数)
+------------------------+ ← 現在のSP
```

- フレームポインタは使用しない（SPベースのアドレッシング）
- call命令がリターンアドレスをスタックにプッシュし、ret命令でポップして復帰
- SP相対の即値はスケール済み（`ld.w [%sp+imm6]` はワード単位、`ld.h` はハーフワード単位、`ld.b` はバイト単位、`add/sub %sp, imm10` はワード単位）。`eliminateFrameIndex` が出すオフセットは常に非負

**スタックのアライメントは 4 バイトで、揃え直さない。** `call` が 4 バイト積むため、呼び出しの深さによって SP % 8 は 0 と 4 を行き来し、プロローグでも揃え直さない。これに合わせて:

- `S1C33FrameLowering` はスタックを揃え直し不可と申告し、フレームオブジェクトのアライメントを 4 に抑える
- `S1C33ClampAllocaAlign` パスが、ISel の前に 4 を超えるアライメントの静的 alloca を 4 に下げる（そのままだと SelectionDAG が動的確保にしてしまい、選択できない）
- clang の `allowsLargerPreferedTypeAlignment()` は false で、`long long` / `double` のローカル変数も `align 4`

`align 8` のフレームオブジェクトが残ると、DAG が `FI + 4` を `FI | 4` に畳み、SP % 8 == 4 のときに別のワードを読み書きする（2026-12 まで `__moddi3` や -O0 の i64 コードの多くがこれで壊れていた。`docs/errata.md`）。

### 3.4 可変引数関数（Variadic Functions）

**EPSONマニュアルに未記載のABI仕様。gcc33の実バイナリ出力から解析。**

可変引数関数（`printf`、`scanf`等）では、通常の関数と**異なる引数渡し規約**が適用される:

**呼び出し側（caller）:**
- **最後の名前付き引数と可変引数のみ**をスタックに積む。それより前の名前付き引数は通常の CC どおり R12〜R15（あふれた分はスタック）で渡す
- スタックに積まれた引数は `[%sp+0]`、`[%sp+4]`...と連続配置（最後の名前付き引数が先頭）
- 引数領域のサイズ分だけ事前に `sub %sp, N` でスタックを確保し、呼び出し後に `add %sp, N` で復帰
- `printf`（名前付き引数が `fmt` の1個だけ）では「最後の名前付き引数」＝唯一の名前付き引数なので、結果的に全引数がスタックに乗る。`sprintf(buf, fmt, ...)` では `buf` は R12、`fmt` 以降がスタック

**callee側:**
- 最後の名前付き引数＋可変引数がスタック上に連続配置されているため、可変引数領域のためのレジスタスピル処理は不要
- `va_start`は最後の固定引数のスタックアドレスから `_SIZEOF(lastparm)` 分進めたポインタを返す

**根拠①（gcc33 -O0 出力、名前付き引数が1個＝退化ケース）:**

`pceFontPrintf(const char *fmt, ...)` は名前付き引数が `fmt` の1個だけ。「最後の名前付き引数」＝唯一の名前付き引数なので、結果的に全引数がスタックに乗る:

```
; pceFontPrintf("Hello, %s! %d", "Alice", 5) の呼び出し
sub   %sp, 0x3        ; 3ワード = 12バイト確保
xld.w %r10, __LC0
xld.w [%sp+0], %r10   ; fmt（最後の名前付き引数）→ スタック
xld.w %r10, __LC1
xld.w [%sp+4], %r10   ; 可変引数 "Alice" → スタック
xld.w %r10, 0x5
xld.w [%sp+8], %r10   ; 可変引数 5 → スタック
xcall pceFontPrintf
add   %sp, 0x3        ; スタック復帰
```

**根拠②（本バックエンド出力、名前付き引数が2個＝本来の分割）:**

`sprintf(char *buf, const char *fmt, ...)` では `buf` は「最後の名前付き引数」ではないので **R12 に残り**、`fmt`（最後の名前付き引数）と可変引数だけがスタックに乗る。以下は `sprintf(buf, fmt, x)` を呼ぶ関数 `demo(int x, char *buf)` の出力（入口で x=R12, buf=R13）:

```
demo:
    sub   %sp, 2          ; 2ワード = 8バイト確保（fmt + 可変引数 x）
    ld.w  [%sp+1], %r12   ; 可変引数 x（R12 にあった）→ [%sp+1]
    ext   .L.str@h
    ext   .L.str@m
    ld.w  %r4, .L.str@l
    ld.w  %r12, %r13      ; buf（最初の名前付き引数）→ R12 に残す
    ld.w  [%sp+0], %r4    ; fmt（最後の名前付き引数）→ [%sp+0]
    call  sprintf
    add   %sp, 2
    ret
```

（`ld.w [%sp+N]` の N はワード単位なので `[%sp+1]` はバイトオフセット4。`fmt` と `x` がスタック上で連続する。）

旧実装の「全引数スタック渡し」は `printf` のような退化ケースでだけ偶然正しく、`sprintf` では `buf` までスタックに積んでしまい、gcc33 ビルドの SDK/カーネルの `sprintf`（`buf` を R12 から読む）と食い違って文字列が壊れていた。

**`stdarg.h` の実装（SDK実物より）:**

```c
typedef char *va_list;
#define _BOUNDARY   4
#define _SIZEOF(type) (((sizeof(type) + _BOUNDARY - 1) / _BOUNDARY) * _BOUNDARY)
#define va_start(tdArgP, lastparm) \
    (void)(tdArgP = (va_list)&(lastparm) + _SIZEOF(lastparm))
#define va_arg(tdArgP, type) \
    *((type *)((tdArgP = tdArgP + _SIZEOF(type)) - \
      ((sizeof(type) + _BOUNDARY - 1) / _BOUNDARY) * _BOUNDARY))
#define va_end(tdArgP) (void)0
```

`va_start`が `&(lastparm)` を取るため、**最後の名前付き引数**がスタック上に存在し、その直後に可変引数が連続している必要がある。それより前の名前付き引数はレジスタにあってもよい（`va_arg` で参照されないため）。`printf` だけを見ると「全引数スタック渡し」に見えるが、それは `printf` の名前付き引数が1個（＝最後の名前付き引数）だからにすぎない。

**LLVM実装への影響:**

TableGen の CC は「最後の名前付き引数」という概念を表現できないため、`CC_S1C33_VarArg` という専用 def は持たず、`S1C33ISelLowering.cpp` の C++ で処理する:

1. **`LowerCall`（呼び出し側）:** calleeがvariadicの場合、引数列を「最後の名前付き引数」で分割し、それより前は `CC_S1C33`（R12〜R15、あふれはスタック）、最後の名前付き引数＋可変引数は `CCAssignToStack` で処理する
2. **`LowerFormalArguments`（callee側）:** isVarArgの場合も同じ分割を行う。callee の `Ins` は名前付き引数のみを含むので、最後の1個をスタックに置く。ARM/MIPSのような「プロローグでレジスタ引数をスタックにスピルしてVarArgsSaveAreaを作る」パターンは**不要**
3. **`LowerVASTART`:** `VarArgsFrameIndex`を、最後の名前付き引数の直後（可変引数領域の先頭）を指すフレームインデックスとして計算
4. **`LowerVACOPY`:** 単純なポインタコピー（`va_list`は`char*`）

### 3.5 構造体引数の未記載規約（piece-lab-2019調査）

EPSONマニュアル（6.5.4節）では「構造体引数はすべてスタック渡し」と記載されているが、gcc33の実際の動作では**32ビット以内で1要素のみの構造体はレジスタ渡し**される:

```c
struct _foo { int a; };          // → R12にレジスタ渡し（マニュアルと異なる）
struct _foo { int a; int b; };   // → スタック渡し（マニュアルどおり）
struct _foo { long long a; };    // → スタック渡し（マニュアルどおり）
```

さらに、8ビット/16ビット構造体がレジスタ渡しされる場合、値はレジスタの**上位ビット側に詰めて格納**される（リトルエンディアンでは通常不要な配置で、MIPSビッグエンディアンのコード起源と推測される）。

**LLVM実装:** gcc33 の規約どおり実装済み。

- **複数要素・union・32ビット超の構造体:** 全スタック渡し。`LowerCall` で byval 引数を CC 分析から除外しスタック上の outgoing arg 領域へ直接ストア、`LowerFormalArguments` でも同様に byval 引数を CC から除外し incoming スタック領域への FrameIndex ポインタを渡す（caller/callee 対称）。
- **1要素・32ビット以内の構造体:** clang の `S1C33ABIInfo`（`clang/lib/CodeGen/Targets/S1C33.cpp`）が `isSingleElementStruct` で検出し、要素幅の整数（i8/i16/i32）へ coerce、`inreg` 属性を付与してレジスタ渡しにする。`inreg` は通常の i8/i16 引数（必ず sext/zext を伴う）と coerce 済み構造体を区別するシグナルで、バックエンドはこれを見て 8/16ビット形を上位ビットへシフト詰めする（caller 側 `sll`、callee 側 `srl`）。32ビット形はシフト不要でそのまま R12。
- gcc33 の `draw.o` 逆アセおよび `byval-struct.ll` / `single-element-struct.c` の lit テストで検証。

### 3.6 S5U1C33001C ABI（`-mabi=gnu33`）

S5U1C33001C（xgcc / gnu33）の呼び出し規約を選択するオプション。出典は S5U1C33001C マニュアル Ver.4.0.0 §6.4.3〜6.4.5。純正 xgcc 出力との突き合わせは行っていない（実機・xgcc 出力とも手元にない）ため、検証はマニュアル記述と lit テスト、piece-emu 上の自己整合テストに留まる。

**指定方法:** clang `-mabi=gnu33`（`-mabi=gcc33` が既定）。ドライバは cc1 に `-target-abi gnu33` を渡し、clang の `S1C33TargetInfo` がこれを subtarget feature `+gnu33-abi` に変換する。feature は各関数の `"target-features"` 属性に記録されるので LTO でも保持される。`llc` では `-mattr=+gnu33-abi`。gnu33 時は `__s1c33_abi_gnu33__` が定義される。P/ECE のカーネル・SDK は gcc33 ABI で R8 = 0 を前提とするため、`s1c33-*-piece` トリプルと `-mabi=gnu33` の組み合わせはドライバがエラーにする（C 入力・アセンブラ入力とも）。

**実装した差分:**

| 項目 | 実装箇所 |
|---|---|
| 引数 R6〜R9、64ビット値の分割禁止（R6〜R9 内で連続 2 本、足りなければ全体をスタック） | `CC_S1C33_GNU33`、`CC_S1C33_AssignDoubleHalf` |
| 戻り値 R4（64ビットは R4/R5） | `RetCC_S1C33_GNU33` |
| R15 を予約、R8 を割り当て可能に | `getReservedRegs`（gcc33 では R8 を予約） |
| r8-abs 無効（R8 が 0 に保たれないため。piece トリプルの既定 on も打ち消す） | `S1C33Subtarget::initializeSubtargetDependencies` |
| レジスタ割り当て順（scratch R10〜R14 → callee-saved → 戻り値 → 引数） | `GR32` の `AltOrders` |
| 8 バイト以下の構造体戻り値を R4/R5 で返す（i32/i64 に coerce、sret なし） | clang `S1C33ABIInfo::classifyReturnType` |

両 ABI 共通のまま使っているもの: callee-saved R0〜R3、構造体引数の全スタック渡し、sret ポインタを第 1 引数に置く規則、割り込みハンドラの `pushn %r15`。

GR32 は R8 を含む 16 本になったが、どちらの ABI でも 1 本（R8 か R15）が予約されるため、`getRegPressureSetLimit` で GR32 の上限を 1 減らしている。MachineLICM などは予約分を差し引かない上限を直接読むので、これがないと gcc33 の生成コードまで変わる（実際に dhrystone・BlackWings で差分が出た）。この補正込みで、既定 ABI でのサンプルアプリのバイナリは変更前と一致することを確認した。

**未対応（今回のスコープ外）:**

- **可変長引数:** gcc33 の規則（最後の名前付き引数以降をスタック）をそのまま適用している。xgcc の `stdarg.h` / va_list 規約は 001C マニュアルに記載がなく未確認。
- **1 要素構造体のレジスタ渡し（§3.5）:** gcc33 の挙動をそのまま適用している。xgcc で同じかは未確認。
- **ランタイム:** sysroot の `libclang_rt.builtins-s1c33.a`（fp.lib 由来の手書きアセンブリ）や picolibc は gcc33 ABI でビルドされており、gnu33 のコードからは正しく呼べない。gnu33 で使う場合は自前のランタイムを用意するか、`-nostdlib` で使う。piece-emu の bare_metal テストを gnu33 でビルドすると、`__addsf3` を呼ぶ `test_softfloat_add` 以外はすべて PASS する。
- **デフォルトデータエリア:** `%r15` 基準のアクセス（`doff_hi`/`doff_lo`）は生成しない。常に `-medda32` 相当の絶対アドレスでアクセスする。R15 は `-medda32` 相当でも予約したままにしている（§6.4.3 が `-medda32` 時の R15 の扱いを明記していないため、安全側）。
- **xgcc オブジェクトとのリンク:** xgcc の ELF は `R_C33_*` のリロケーション番号を使い、こちらの `R_S1C33_*` とは異なるため、そのままでは lld でリンクできない。

---

## 4. 命令エンコーディング

### 4.1 命令クラス

全命令は16ビット固定長。上位3ビット（bit[15:13]）がクラスを示す。

| クラス | bit[15:13] | 主な命令 |
|---|---|---|
| Class 0 | 000 | nop, slp, halt, pushn, popn, brk, retd, int, reti, ret, call/jp（`%rb` と sign8）, jr*（条件分岐 sign8） |
| Class 1 | 001 | ld.b/ub/h/uh/w のレジスタ間接ロード・ストア（`[%rb]`、`[%rb]+`）、レジスタ間 add/sub/cmp/ld.w/and/or/xor/not |
| Class 2 | 010 | ld.b/ub/h/uh/w の SP 相対ロード・ストア（`[%sp+imm6]`） |
| Class 3 | 011 | 即値 add/sub（imm6）、cmp/ld.w/and/or/xor/not（sign6） |
| Class 4 | 100 | add/sub %sp（imm10）、srl/sll/sra/sla/rr/rl、scan0/scan1、swap、mirror、div0s/div0u/div1/div2s/div3s |
| Class 5 | 101 | レジスタ間 ld.b/ub/h/uh、特殊レジスタ転送、adc/sbc、mlt.h/mltu.h/mlt.w/mltu.w、btst/bclr/bset/bnot、mac |
| Class 6 | 110 | ext（即値拡張命令） |
| Class 7 | 111 | STD コアでは未使用 |

（コアCPUマニュアル第4章の符号表と `docs/s1c33000_quick_reference.md` による。C33 PE の追加命令の符号位置は §2.4。）

### 4.2 ext命令（即値拡張）— 最重要機構

16ビット命令の即値フィールドは通常6〜13ビットしかないが、ext命令を前置することで拡張する。

- ext 1個: 即値を13ビット拡張
- ext 2個: さらに13ビット拡張（合計最大32ビットの即値が表現可能）

**ハードウェア保証**: ext命令と拡張対象命令の間は、リセットとアドレス不整例外を除くすべてのトラップがハードウェアによりマスクされる。割り込みは発生しない。

**ext非対応命令**: シフト・ローテート命令（srl, sll, sra, sla, rr, rl）は ext による即値拡張ができない。即値フィールドは imm4 だが、シフト量のマッピングが特殊で最大8ビットまで（0000=0, 0001=1, ... 0111=7, 1xxx=8）。9ビット以上のシフトは複数命令に分割する必要がある（§10.6.4 参照）。LLVMバックエンドの ISelLowering でシフト量 > 8 のカスタム lowering が必要。

#### ext即値の符号規則（極めて重要）

**extは拡張対象命令の即値のsignednessを変更しない。** signed即値を受け取る命令に対して使えば符号拡張、unsigned即値を受け取る命令に対して使えばゼロ拡張となる。

**signed即値の命令（sign6 / sign8）:**
- `ld.w %rd, sign6`（レジスタへの即値ロード）
- `and %rd, sign6` / `or %rd, sign6` / `xor %rd, sign6` / `not %rd, sign6`
- `cmp %rd, sign6`
- `jr** sign8`（全条件分岐、`.d`含む） / `call sign8`（`.d`含む） / `jp sign8`（`.d`含む）

**上記以外のすべての即値はunsigned（imm6 / imm10）:**
- `add %rd, imm6` / `sub %rd, imm6`
- `ld.* %rd, [%sp+imm6]` / `ld.* [%sp+imm6], %rs`（SP相対、スケール済み）
- `add %sp, imm10` / `sub %sp, imm10`

**レジスタ間接メモリ `ld.* [%rb]` にextを付けた場合:**
- ディスプレースメントは**unsigned**（ゼロ拡張）
- `ext imm13 / ld.w %rd, [%rb]` → EA = rb + zero_ext(imm13)、範囲は [0, 8191] バイト
- **負のオフセットは不可能。** ext 8190 は -2 ではなく +8190 として解釈される
- gcc33は実際にメモリアクセスに対して負のextオフセットを一切生成しない

**レジスタ間ALU `op %rd, %rs` にextを付けた場合:**
- 3オペランド命令に変化: `%rd = %rs <op> zero_ext(imm13)` （即値はunsigned）
- 2オペランド即値形式 `op %rd, sign6/imm6`（`%rd = %rd <op> imm`）とは異なる

### 4.3 ディレイドブランチ

分岐命令（jp, jr, call, ret, reti, retd）の直後1命令がディレイスロット。

**ディレイスロットに置ける命令の制約:**
- 1サイクル命令であること
- メモリアクセス命令は不可
- ext拡張付き命令は不可
- 分岐命令は不可
- 本バックエンドは既定でマニュアル §2.5.12 のホワイトリスト命令のみを使う。`-munsafe-delay-slots` で piece-emu が受け入れる一部の命令（`ld.b/ub/h/uh %rd,%rs`、特殊レジスタ転送）まで広げる
- `call.d` / `ret.d` は遅延スロットの命令を実行する前に SP を ±4 するため、スロットで SP を読む命令は常に不可

**ハードウェアバグ: `jp.d %rb` は使用禁止。** レジスタ間接のディレイド分岐 `jp.d %rb` には2件のハードウェアバグがある。(A) 直前にメモリアクセス命令があるとディレイスロットの命令が実行されない。(B) DMA転送と重なった場合にも同じ誤動作が発生し、プログラムで回避不可能（サウンド再生中等のDMA常時動作時に顕在化）。`call.d %rb` と `ret.d` には同問題なし。バックエンドは `jp.d %rb` を**絶対に生成してはならない**。代わりに `jp %rb`（非ディレイド）を使用すること。

実装ではMIPSバックエンドのDelaySlotFillerパスを参考にする。候補がなければnopを挿入。

ディレイスロットに充填する候補命令の選定規定（マニュアル pp.30 §2.5.12 のホワイトリスト、piece-emu の分類、実機の実態との関係）は `docs/delay-slot-filler.md` に詳述。

---

## 5. 設計上の重要決定

### 5.1 ext命令の生成方針

**純正ツールチェインとの違い:**

```
[純正] gcc33 → .ps(拡張命令) → ext33(展開+最適化) → as33 → .o → lk33
[LLVM] Clang → SelectionDAG → MachineInstr → MCInst(+relaxation) → ELF
```

純正ツールチェインではテキストベースで各段階がソースを書き換えるが、LLVMでは内部表現を一貫保持する。ext33/pp33/as33の機能はMCレイヤーに統合される。

**コード生成段階（SelectionDAG → MachineInstr）:**
- 最大サイズ（悲観的）で命令を出力する
- グローバル変数アクセス → ext+ext+ld.w の擬似命令
- 関数呼び出し → ext+ext+call / ext+ext+call.d の擬似命令
- R8 ベース絶対アドレッシング有効時 (`FeatureR8AbsGlobal`、デフォルト on) → `ext sym@ah / ext sym@al / ld.* [%r8]` の擬似命令 (`*_ABS`)。MIPS スタイルの可変 GP ではなく、`R8 == 0` の事実を利用した絶対アドレッシング (§5.3 参照)

**MCリラクゼーション（S1C33AsmBackend）:**
- `relaxInstruction()`: ext+ext+op → ext+op → op への縮小判定
- `fixupNeedsRelaxation()`: 距離/値でext不要か判定
- 反復収束アルゴリズム（ext33の2パス最適化に相当）

### 5.2 R9のスクラッチレジスタ化

純正ext33はR9をアドレス計算用スクラッチとして暗黙に使用する（割り込み安全性の問題があるとされていた）。

**初期設計**: R9をReservedとし、レジスタアロケータに割り付けさせない方針だった。ext33のように暗黙のスクラッチとして使わず、通常のレジスタアロケータが管理するレジスタでアドレスをマテリアライズする。

**現在の実装**: R9をR4〜R7と同格のスクラッチ（caller-saved）として扱い、通常のレジスタ割り付け対象に含めている。これが安全な理由:

1. **P/ECEカーネルの割り込みハンドラ**はINT_BEGIN/INT_ENDマクロで `pushn %r15` / `popn %r15` を実行し、R0〜R15すべてを保存・復元する。R9もこの中に含まれるため、割り込みでR9が破壊されることはない。
2. **pceapiスタブ**はR9をcaller-savedスクラッチとして使用している（ext33 ABI慣習）。R9をcaller-savedとして扱うことで、SDK関数呼び出しの前後で矛盾が発生しない。
3. **レジスタ圧の緩和**: R9がReservedだと16本中5本が使用不可（R8, R9, SP, R10-R11も制約あり）となり、複雑な関数でスピルが多発する。R9を開放することでレジスタ圧を大幅に改善できる。

```asm
; 純正ext33（R9を暗黙使用 — 割り込みハンドラが全GPR保存なら安全）
ext symbol@h
ext symbol@m
ld.w %r9, symbol@l
ld.w %r1, [%r9]

; LLVM（レジスタアロケータがR9を含む任意のscratchを選択）
ext symbol@h
ext symbol@m
ld.w %r4, symbol@l   ; R4でもR9でも、アロケータが最適なレジスタを選ぶ
ld.w %r1, [%r4]
```

**注意**: P/ECEカーネル以外の環境（割り込みハンドラがR0〜R15全体を保存しない環境）では、R9をReservedに戻す必要がある。

### 5.3 R8 の役割（カーネルテーブルベースポインタ）

**P/ECE カーネルの呼び出し規約**: P/ECE カーネルはアプリケーションコールバック（pceAppInit等）を呼び出す前に R8 = 0x0 をセットする。pceapi スタブはこの慣習を利用して:

```asm
ext  N          ; N = バイトオフセット（例: pceLCDTrans = 0x68）
ld.w %r9, [%r8] ; %r9 = [0x0 + N] = カーネルジャンプテーブル[N]
jp   %r9        ; カーネル関数へジャンプ
```

アドレス 0x0 からのワードアレイがカーネルのジャンプテーブル（関数ポインタの配列）として機能する。

**ユーザアプリでの扱い**: R8 を Reserved として登録し、レジスタアロケータが決して割り付けないようにする。ユーザコンパイルコードは R8 を変更してはならない。

**`R8 == 0` を最適化材料として利用** (commit `08608bab3ac0`, 2026-04-24): R8 が常に 0 という事実をコンパイラが認識し、グローバル変数への load/store を以下の 6 バイト形式に畳み込む:

```asm
ext  sym@ah     ; bits[25:13]
ext  sym@al     ; bits[12:0]
ld.* %rd, [%r8] ; EA = 0 + sym = sym (絶対アドレス)
```

26-bit 絶対アドレスを ext 2 個に分割するため、P/ECE のメモリマップ (user code 0x00100000+, kernel ROM 0x00080000, MMIO 0x00040000, external RAM ≤ 0x03FFFFFF) を覆える。アドレスが範囲超過する場合はリンク時に AsmBackend がエラー報告。実装は `*_ABS` 擬似命令 + `S_ABS_AH/AL` MC specifier (`sym@ah`/`sym@al`) + `R_S1C33_REL_AH/AL` relocation (番号は gcc33 SRF と共通) + `FeatureR8AbsGlobal` SubtargetFeature (デフォルト on、`-mattr=-r8-abs` で旧来の materialize-then-indirect 形式にフォールバック)。menu2 のサンプルアプリで `.pex` 3396 → 3366 バイト (-30、gcc33 比 +9.4% → +8.5%)。

**MIPS スタイルの GP 最適化との違い**: ユーザアプリ向けに R8 をユーザの `.sdata` セクション先頭に向ける「可変 GP 最適化」は**実装しない**。R8 は常にカーネルが設定する 0x0 のまま固定で、`R8 == 0` の事実を利用した絶対アドレッシングのみを行う。

**将来のカーネルコンパイル対応**: カーネル自体を Clang でコンパイルする場合、カーネルのブートコード（リセットハンドラ）がアセンブリで `ld.w %r8, 0` を明示的に実行する必要がある。R8 は Reserved なので通常の C コードには影響しない。

### 5.4 割り込みハンドラ

`__attribute__((interrupt_handler))`を実装:
- プロローグで`pushn %r15`（全レジスタ退避）を生成
- エピローグで`popn %r15` + `reti`を生成
- 本体が ALR/AHR を変えうる場合（乗算を含む、何かを呼ぶ、インライン asm を含む）は ALR/AHR も退避・復元する。割り込まれたコードが `mlt.w` と `ld.w %rd, %alr` の間にいる可能性があるため。順序はカーネルの `INT_BEGIN2` / `INT_END2` と同じ:
  ```
  pushn %r15
  ld.w  %r0, %alr
  ld.w  %r1, %ahr
  pushn %r1
  ...
  popn  %r1
  ld.w  %ahr, %r1
  ld.w  %alr, %r0
  popn  %r15
  reti
  ```
- 通常関数のprologue/epilogueとは別パスで処理（`S1C33FrameLowering`）

純正ツールのP/ECEコードでは `INT_BEGIN` / `INT_END` マクロ（`pushn %r15` / `popn %r15; reti`）と、ALR/AHR も保存する `INT_BEGIN2` / `INT_END2` が使われていた。

### 5.5 ステップ除算

S1C33000にはハードウェア除算命令がない。div0s/div1/div2s/div3sの命令列で実現する。

- 符号なし32ビット除算: `div0u` + `div1`×32 + `div2s` + `div3s`
- 符号付き32ビット除算: `div0s` + `div1`×32 + `div2s` + `div3s`

この命令列は35命令に及ぶため、各所でインライン展開するとコードサイズが爆発する。P/ECE SDKではidiv.lib（`__divsi3`, `__modsi3`, `__udivsi3`, `__umodsi3`）としてライブラリ化されていた。

本バックエンドの実装:
- **除算は常にライブラリコール**。`SDIV`/`UDIV`/`SREM`/`UREM`（i32）は Expand で、`__divsi3` / `__udivsi3` / `__modsi3` / `__umodsi3` の呼び出しになる。インライン展開は実装していない。ライブラリは compiler-rt が提供する（STD 用は idiv.lib 由来のステップ除算アセンブリ、PE 用は C 実装。§2.4）。
- **乗算器**: S1C33209 はオプションの乗算器を内蔵する。サブターゲット機能 `hwmul`（`c33std` の既定に含む、`-mno-hwmul` で無効）が有効なら `MUL` / `MULHS` / `MULHU` を `mlt.w` / `mltu.w` + `ld.w %rd, %alr` / `%ahr` に、16 ビット同士の積を `mlt.h` / `mltu.h` に展開する（`S1C33InstrInfo::expandPostRAPseudo`）。無効なら `__mulsi3` を呼ぶ。結果の読み出しはパイプラインがインターロックするので、間に `nop` は挟まない（挟むと割り込みで ALR/AHR が壊れる窓が広がる）。
- `mac` と `div0s` などのステップ除算命令はアセンブラ・逆アセンブラが扱うが、コード生成では使わない。

### 5.6 memcpy/memsetのlowering

gcc33はmemcpy()をポインタ型に基づいてワード単位のロード/ストアにインライン展開するが、実引数が非アラインドの場合にアドレス不整例外が発生するバグがあった。

LLVMバックエンドでは:
- memcpy/memsetのインライン展開時、アライメント情報を正しく伝搬すること
- アライメントが保証されない場合はバイト単位のロード/ストアを生成すること
- S1C33000はワード/ハーフワードアクセスにアライメントが必要（不整アクセスは例外）

### 5.7 `__attribute__((packed))` の正しいサポート

gcc33とas33の間でpackedの解釈が整合しておらず、P/ECE開発では事実上使用不可だった。LLVMバックエンドではpacked構造体のフィールドアクセスに対し、アライメントが満たされない場合にバイト単位のロード/ストアを正しく生成すること。

### 5.8 Cライブラリに関する注記

#### 5.8.1 SDK lib.libの既知バグ

エプソン純正Cライブラリ（lib.lib）にはsin()、strtok()、strtod()、pow()、ispunct()等に既知のバグがある（特にsin()はPSRのVフラグ残留で結果が反転するバグ）。ただしP/ECE SDKの他のコンポーネントがlib.libの関数に依存している可能性があるため、完全な除去は慎重に行う必要がある。

**対応済み**: newlib Phase 2（Stage A: 2026-04-28、Stage B: 2026-05-15）で、まず newlib の `libc.a` / `libm.a` を EPSON SDK ライブラリの**前**にリンクしてバグのある関数を newlib 版に置き換え、続いて gcc33 era の `libio.a / liblib.a / libmath.a / libstring.a / libctype.a` 自体をリンク行とビルドフローから削除した（BlackWings / odemaru / fpkplay / pmdplay 等の実機検証で SDK ライブラリへの参照が 0 件であることを確認後に実施）。2026-06 からの既定 libc は picolibc（§5.8.3）。

#### 5.8.2 Cランタイムの互換性方針

P/ECEにおけるカーネル↔アプリケーション境界は、pcekn.symで定義された固定アドレスの関数ポインタテーブルのみである。カーネルがアプリにmallocされたメモリを渡したり、その逆を要求するAPIは存在しない。したがってCランタイムの内部状態（ヒープ管理、stdioバッファ、errno等）はカーネルとアプリで独立しており、**アプリ側のCランタイムを差し替えてもカーネルとのABI互換性は崩れない**。

ただし以下の2方向の互換性を維持する必要がある:

**（a）Clangビルドのアプリ → gcc33ビルドのカーネル（現在の状況）**
- 呼び出し規約（S5U1C33000C ABI）が一致していれば問題なし。現バックエンドで保証済み。
- アプリの C ランタイムはカーネルから独立しているため、newlib、続いて picolibc に切り替えてもカーネル ABI に影響なし（実証済み）。

**（b）gcc33ビルドのアプリ（既存.pex） → Clangビルドのカーネル（将来）**
- 既存の.pexバイナリが変更なしで動作することが必須。
- カーネル側のCランタイムを変更すると、カーネル内部で使用しているlibc関数の動作が変わり、間接的にアプリの動作に影響する可能性がある。
- **カーネルをClangでビルドする場合はCランタイムをSDKのlib.libのまま維持すべき**。srf2elf + sysrootの仕組みにより、コンパイラだけをClangに差し替えてSDKのCランタイムをそのままリンクすることが可能。

#### 5.8.3 C ライブラリ（picolibc / newlib）の位置づけ

**既定は picolibc（2026-06-17 に newlib から切り替え、実機検証済み）。** 切り替えの狙いはヒープを任意にすること。picolibc の tinystdio は `printf` / `sprintf` / 浮動小数点の書式化が malloc に依存しないため、`malloc` を明示的に呼ばないアプリには `sbrk` もリンクされない（`--gc-sections` で除去）。

**ビルド**: `tools/crt/Makefile` が picolibc サブモジュール（1.8.11 ベース）を meson + ninja でビルドし、`build/crt/picolibc-stage` に置いてから sysroot に入れる。クロス設定 `tools/crt/cross-s1c33-none-piece.txt` も Makefile が生成する。主な meson オプション:

- `-Dformat-default=double`: P/ECE では整数だけの `sprintf` は `piece.h` がカーネルの `pcesprintf` に置き換える（`NOPCESPRINTF` を定義しない限り）。libc の `sprintf` に来るのは浮動小数点を書式化したいアプリだけなので、既定は double にしている
- `-Dio-float-exact=false`: Ryu による厳密な往復変換を外す。`%f` を使う `sprintf` が約 38% 小さくなる
- `-Dio-long-long=true`、`-Dsingle-thread=true`、`-Dthread-local-storage=false`、`-Dnewlib-global-errno=true`

**S1C33 向けに追加したもの**:

- picolibc 側: `libc/machine/s1c33/{setjmp.S, longjmp.S, meson.build}`（newlib から流用、`_JBLEN=6`）と、`libc/include/machine/{setjmp.h, ieeefp.h}` の `__s1c33__` ブロック。picolibc は machine ディレクトリが必須で、汎用のフォールバックがない
- `tools/picortt/`（`libpicortt.a`）: `console.c`（`stdout` / `stderr` は出力を捨て、`stdin` は常に EOF）と `picesbrk.c`（`sbrk`）。picolibc 付属の `picosbrk` は `__heap_start` / `__heap_end` を要求するので使わない
- clang ドライバ: `-mprintf=` / `-mscanf=`（`double` / `float` / `long-long` / `integer` / `minimal`）。picolibc.specs 相当を自前で実装しており、リンカに `--defsym=vfprintf=__<v>_vfprintf`（scanf も同様）を渡す。`-DPICOLIBC_*_PRINTF_SCANF` マクロだけでは版は切り替わらない。LTO 時は `--defsym` が効かず、ライブラリの既定（double）になる

ヒープ配置（`docs/piece-symbols.md` 参照）:
- `_pceheapstart` = `__END_DEFAULT_BSS`（kernel pceHeap zone の基点 = `pceAppHead.bss_end`）
- `_pceheapsize` = 8 KB（kernel pceHeap 用に確保する規約上のサイズ、`--defsym` で調整可）
- `sbrk`（`tools/picortt/picesbrk.c`）は `_pceheapstart + _pceheapsize` から上へ伸びる。上限チェックはしない。`incr` はそのまま加算し、境界の調整はしない（newlib 版の `_sbrk` は自分で 4 バイト境界に揃えていた）。picolibc では揃えるのは malloc 側で、`__malloc_sbrk_aligned` が最初の `sbrk` の結果を `MALLOC_CHUNK_ALIGN`（S1C33 では `_Alignof(max_align_t)` = 4）に揃え、足りない分を追加の `sbrk` で確保する。以後の要求サイズは常にその倍数なので、`_pceheapsize` を 4 の倍数以外にしても malloc が返すポインタは 4 バイト境界になる
- `_def_vbuff` は SYSERRVBUFF（0x13c000）と alias、BSS 実体を持たない（11 KB BSS 節約 / アプリ）

**newlib（ロールバック用）**: `make -C tools/crt NEWLIB=1` で newlib の `libc.a` / `libm.a` とヘッダを sysroot に入れ直せる。`$(SYSROOT)/lib/.libc-mode` マーカーで現在の libc を記録し、切り替えたときだけ作り直す。ただしドライバは `-lpicortt` を無条件に付けるので、newlib に戻すには `PIECE.cpp` のリンク群も戻して clang を再ビルドする必要がある。newlib ポートの中身:

- `libc/include/machine/{ieeefp,setjmp}.h` — リトルエンディアン定義、`_JBLEN=6`, `_JBTYPE=int`
- `libc/machine/s1c33/{setjmp.S, longjmp.S, Makefile.inc}` — S5U1C33000C ABI 準拠（R0-R3 + SP + return-PC を保存）
- `libc/sys/s1c33/{syscalls.c, sbrk.c, _exit.c, write.c, Makefile.inc}` — POSIX syscall スタブ群
- `configure.host`、`libc/acinclude.m4`、`config.sub` に `s1c33` を追加し、autoreconf 2.69 + automake 1.15.1 で `configure` / `Makefile.in` を再生成

標準 C ヘッダは sysroot の `include/` に libc から入れる。P/ECE 固有ヘッダは `tools/crt/include/` と `tools/{simple,sprite}/` のソースツリー側が正で、`sdk/include/` は参照資料。

**カーネルのビルドにアプリ用の libc（picolibc / newlib）を使ってはならない**。gcc33 ビルドの既存 .pex との後方互換性を破壊する恐れがあるため（§5.8.2 (b)）。

### 5.9 PSRフラグの生存区間管理

S1C33000のほぼ全てのALU命令（add, sub, cmp, and, or, xor, not, srl, sll, sra, rr, rl）がPSRフラグ（N, Z, V, C）を暗黙に更新する。

**即値ロード `ld.w %rd, sign6`（ext 付きを含む）はフラグを変えない。** コアCPUマニュアル第4章の同命令のページでフラグ欄はすべて「–」で、EPSON の fpp.lib も `cmp` と `jrge` の間に `ld.w %r10, 1` を置いてこれに依存している。以前は「ld即値もフラグを更新する」として `MOV_ri6/19/32`・`LDW_SYM_EXT*` に `Defs = [PSR]` を付けていたが、根拠のない記述だったため外した（2026-12）。付いていると汎用の再実体化判定（物理レジスタ定義を持つ命令は不可）に弾かれ、`isReMaterializable` が実質無効になっていた。

これは gcc33 バグ#2/#3（0比較cmp欠落）の根本原因でもある。gcc33はフラグ生存区間の追跡が不十分で、0比較のcmpを「不要」と誤判断して削除した。

LLVMバックエンドでは:
- TableGenの命令記述で、フラグを更新する全命令に `Defs = [PSR]` を付与
- フラグを消費する命令（条件分岐jr系）には `Uses = [PSR]` を付与
- LLVMの暗黙レジスタモデルにより、命令スケジューラがフラグの定義-使用チェーンを正しく追跡する

### 5.10 64ビット整数ランタイム

S1C33000は32ビットアーキテクチャのため、64ビット整数演算（long long）はライブラリ関数で実現する。

gcc33互換の引数規約: 64ビット値はレジスタペアで渡す。通常ABI（R12〜R15引数）に従い:
- 第1引数(64bit) = R12(下位) + R13(上位)
- 第2引数(64bit) = R14(下位) + R15(上位)

必要なランタイム関数: `__adddi3`, `__subdi3`, `__muldi3`, `__divdi3`, `__moddi3`, `__udivdi3`, `__umoddi3`, `__cmpdi2`, `__ucmpdi2`, `__fixsfdi`, `__fixdfdi`, `__fixunssfdi`, `__fixunsdfdi`, `__floatdisf`, `__floatdidf`, `__floatundisf`, `__floatundidf`, `__ashldi3`, `__lshrdi3`, `__ashrdi3`

**[完了 — compiler-rt Phase 1 + newlib Phase 2 backend 修正]** これらはすべて `libclang_rt.builtins-s1c33.a` が提供する。
エプソン純正では `__fixsfdi`, `__fixunssfdi`, `__floatdisf`（float⇔64bit変換）と `__cmpdi2` が
未実装だったが、compiler-rt の GENERIC_SOURCES（汎用C実装）により提供される。
Clang ドライバが `-lclang_rt.builtins-s1c33` を自動挿入するためユーザーの明示的指定は不要。

S1C33 backend 側では `S1C33ISelLowering` でこれらの RTLIB エントリすべてを `setLibcallImpl()` で登録する必要がある（S1C33 は LLVM 標準の `RuntimeLibcallsImpl` ターゲットテーブルに含まれていないため）。i64 シフト系（`__ashldi3` / `__lshrdi3` / `__ashrdi3`）は compiler-rt Phase 1 (2026-04 前期)、float↔i64 系（`__fixsfdi` 等 8 個）は newlib Phase 2 Stage A (2026-04-28) の過程で追加された。詳細は `S1C33ISelLowering.cpp` の `setLibcallImpl` 連続呼び出しを参照。

### 5.11 ループ内の即値の巻き上げ（`S1C33HoistImmInLoop`）

ext が要る大きな即値を使う ALU 演算は `*_rri` 擬似命令（§4.2）として選択され、即値が命令に融合しているため MachineLICM はループの外に出せない。RA 前の `S1C33HoistImmInLoop` パスは、ループ内で同じ即値が 2 回以上現れる `ADD/SUB/AND/OR/XOR_rri` を見つけ、その定数をプリヘッダで 1 回だけ（`MOV_ri6/19/32` のうち収まる最小のもので）実体化し、ループ内をレジスタ間の 2 オペランド形に書き換える。`MOV_ri6/19` は再実体化可能なので、レジスタ圧が高ければ RA が使用箇所で作り直せる。

巻き上げた定数はループ全体で生存するため、インタプリタのディスパッチループのような基本ブロックの多いループではかえって遅く大きくなることがある。`-mllvm -s1c33-hoist-imm-in-loop=N` で基本ブロック数が `N` を超えるループを対象外にでき、`0` で無効になる（既定は無制限）。LTO では `-Wl,-mllvm,...` で渡す。利用者向けの説明は `docs/build-howto.md`。

---

## 6. エラッタ・既知のハードウェア制約

純正ツールチェイン（gcc33/as33/ext33/pp33）および S1C33209 CPU で確認されている既知の問題のうち、LLVMバックエンド実装に影響するものを記載する。詳細は `docs/errata.md` を参照。

### 6.1 LLVMバックエンドで対処が必要なもの

| エラッタ/制約 | 影響 | 対処 |
|---|---|---|
| `jp.d %rb` ハードウェアバグ | DMA動作中にディレイスロットが実行されない | `jp.d %rb` を生成禁止。`jp %rb` を使用。§4.3に詳述 |
| 非アラインドアクセス例外 | memcpyインライン展開でワードアクセスが不正 | アライメント不明時はバイト単位アクセスを生成 |
| packed構造体 | gcc33/as33間の解釈不整合 | LLVMの標準的なpacked lowering（バイトアクセス）で正しく動作 |
| PSRフラグ暗黙更新 | ほぼ全ALU命令がフラグ更新 | フラグを更新する命令に `Defs=[PSR]` を付与（ロード・即値ロードには付けない）。§5.9に詳述 |
| 即値範囲チェック | as33は範囲外でも無警告 | MC層で命令ごとの正確な即値範囲を検証、範囲外は自動ext化 |
| 64bit整数ランタイム不完全 | エプソン純正で一部未実装 | compiler-rtで完全実装が必要。§5.10に詳述 |
| 除算ランタイム | 35命令のインライン展開はサイズ爆発 | デフォルトはライブラリコール。§5.5に詳述 |

### 6.2 gcc33固有（LLVMでは発生しない）

以下はgcc33の最適化バグであり、LLVMの最適化パスには存在しない問題。参考情報として記録する。

- **0比較の条件式ネスト**: gcc33の-O1/-O2でcmp命令が欠落する。abs()のインライン展開でも同根のバグが発生。
- **forループのポインタ最適化**: 符号付き→符号なし比較変換の誤り。
- **switch/caseの巨大ジャンプテーブル**: gcc33は常にテーブル展開を選択。LLVMは独自のヒューリスティクスで判断。

### 6.3 純正ツール固有（LLVMでは無関係）

- as33の即値範囲チェック不備（負の即値で不正コード生成）
- ext33の `.ascii` 末尾バックスラッシュ問題
- pp33の負数マクロ展開問題
- **srf33フォーマットのマニュアル記載ミス**: エクスターン情報の`e_scnndx`が4Byteと記載されているが実際は2Byte。srf2elf実装時に要注意（errata.md参照）

---

## 7. ELFリロケーション型

純正as33のシンボルマスクに対応するリロケーション型を定義する（`llvm/include/llvm/BinaryFormat/ELFRelocs/S1C33.def`）。ELF は SHT_RELA（`HasRelAddend=true`）で、加数は `r_addend` に置く。分割したリロケーションがマージ可能セクション（`.rodata.str1.1` など）を指すとき、SHT_REL ではそれぞれが加数の一部しか持てず、マージ後の参照先を誤るため。srf2elf が作るライブラリも SHT_RELA。

| 番号 | 型 | 用途 |
|---|---|---|
| 0 | `R_S1C33_NONE` | — |
| 1 | `R_S1C33_REL8` | 分岐・call の sign8（PC 相対） |
| 2 | `R_S1C33_32` | 32 ビット絶対データ |
| 3〜5 | `R_S1C33_ABS_H/M/L` | §7.1 |
| 6 | `R_S1C33_REL21` | ext + 分岐・call（PC 相対 21 ビット） |
| 7〜9 | `R_S1C33_REL_H/M/L` | §7.2 |
| 10〜11 | `R_S1C33_REL_AH/AL` | §7.3 |

### 7.1 絶対アドレス分割

| as33記法 | リロケーション型 | ビットフィールド |
|---|---|---|
| `@h` | `R_S1C33_ABS_H` | bits 31:19 |
| `@m` | `R_S1C33_ABS_M` | bits 18:6 |
| `@l` | `R_S1C33_ABS_L` | bits 5:0 |

### 7.2 相対アドレス分割（分岐用）

| as33記法 | リロケーション型 | ビットフィールド |
|---|---|---|
| `@rh` | `R_S1C33_REL_H` | bits 31:22 → 1 個目の ext の imm13[12:3]（imm13[2:0] は CPU が無視） |
| `@rm` | `R_S1C33_REL_M` | bits 21:9 |
| `@rl` | `R_S1C33_REL_L` | bits 8:1 |

REL_H の置き場所は imm13[12:3]。以前はアセンブラの fixup、lld の relocate と暗黙の加数、逆アセンブラがそろって imm13[9:0] に置いていたため、変位が ±4MB 以上の ext 2 個付き call・分岐を誤って符号化していた（±4MB 以内では両者が一致するので顕在化しなかった）。2026-12 に修正し、gcc33 の lk33 の出力と一致することを確認した。

**PC基準**: ext+ext+call/call.d/jp/jp.d のペアでは、3つのリロケーション（REL_H, REL_M, REL_L）は全て分岐命令自身（ext ではなく call/jp）のアドレスを PC 基準とする。各リロケーションが自分自身のアドレスを基準にするのではない。これを間違えるとビットフィールド間のキャリー伝播で分岐先がずれる。

R_S1C33_REL21（ext+call/call.d/jp/jp.d の21ビット版）も同じ基準。fixup では、`fixup_s1c33_pc_rel_8`（条件分岐など、命令自身の上にある）は `Value` をそのまま、`fixup_s1c33_pc_rel_21`（2 バイト手前の ext の上にある）は `Value - 2` を使う。条件分岐の飛び先は「命令自身のアドレス + 2 × sign8」で、次の命令が基準ではない。

### 7.3 R8 基準の絶対アドレス分割

| 記法 | リロケーション型 | ビットフィールド |
|---|---|---|
| `sym@ah` | `R_S1C33_REL_AH` | bits 25:13 → 1 個目の ext |
| `sym@al` | `R_S1C33_REL_AL` | bits 12:0 → 2 個目の ext |

`ext sym@ah / ext sym@al / ld.* [%r8]` の形で、R8 == 0 を基準にした 26 ビット絶対アドレスを作る（§5.3）。型の番号は gcc33 の SRF と共通にしてある。名前に REL とあるが、中身は PC 相対ではなく絶対アドレス。as33 の GP 相対（`@ah` / `@al`）に当たるが、GP は動かさず 0 に固定している。

---

## 8. 実装フェーズ計画

### Phase 1: 基盤（TableGen + 基本命令生成） — **完了**

- `S1C33.td` — ターゲット定義
- `S1C33RegisterInfo.td` — レジスタ定義（R0〜R15, SP, PSR, ALR, AHR）
- `S1C33InstrInfo.td` — 命令定義（Class 0〜7のエンコーディング）
- `S1C33InstrFormats.td` — 命令フォーマットクラス
- `S1C33Subtarget.td` — サブターゲット特性（乗算器有無等）
- `S1C33TargetMachine.cpp` — ターゲットマシン登録
- `S1C33AsmPrinter.cpp` — アセンブリ出力

### Phase 2: 呼び出し規約 + フレーム生成 — **完了**

- `S1C33CallingConv.td` — 呼び出し規約定義（double スプリット禁止含む）
- `S1C33FrameLowering.cpp` — スタックフレーム生成
- `S1C33ISelLowering.cpp` — SelectionDAGのlowering（byval/sret対応済み）
- `S1C33RegisterInfo.cpp` — レジスタ情報（eliminateFrameIndex でバイト/ハーフワードSP相対対応済み）

### Phase 3: MCレイヤー（アセンブラ + リラクゼーション） — **完了**

- `S1C33AsmBackend.cpp` — リラクゼーション実装（FK_Data_4 addend修正済み）
- `S1C33MCCodeEmitter.cpp` — 命令エンコーディング
- `S1C33ELFObjectWriter.cpp` — ELFリロケーション処理（PC基準修正済み）
- `S1C33FixupKinds.h` — カスタムフィクスアップ型定義
- `S1C33MCTargetDesc.cpp` — MCターゲット記述

### Phase 4: 最適化 + ディレイスロット — **完了**

- `S1C33DelaySlotFiller.cpp` — ディレイスロット充填パス（jp.d/ret.d/call.d のバンドル化対応）
- `S1C33AsmPrinter.cpp` — バンドル内サブ命令（ディレイスロット）の正しいエミット対応
  - `MIBundleBuilder` が付与する `InsideBundle` フラグにより `emitFunctionBody()` がスキップしていたバグを修正
  - MIPS と同様の `do { emit(*I) } while (++I != E && I->isInsideBundle())` パターンに変更
- 割り込みハンドラ属性の実装
- 乗算器（mlt.w/mltu.w/mlt.h/mltu.h）のコード生成（SubtargetFeature。除算はライブラリコールのまま、§5.5）
- シフト量>8の複数命令分割（ISelDAGToDAG）
- AND/OR/XOR/SUB の大即値対応（`_ri32` 疑似命令 + `expandPostRAPseudo` 展開）
- ext+ALU 3-operand形式（`ext imm / op %rd, %rs` → `rd = rs <op> imm`）のISel+展開（`*_rri` 疑似命令 + `ExpandExtPseudos`）
- デクリメントイディオム（`add %r, -1` → `sub %r, 1`）パターン追加
- 分岐最適化（`analyzeBranch` / `insertBranch` / `removeBranch` / `reverseBranchCondition` 実装）
- MIPS スタイルの可変 GP 最適化は実装しない (R8 = カーネルテーブルベース 0x0 として Reserved)。ただし `R8 == 0` の事実を利用した絶対アドレッシング (`ext sym@ah / ext sym@al / ld.* [%r8]`) は実装済み (`FeatureR8AbsGlobal`、commit `08608bab3ac0`、§5.3 参照)

### Phase 5: SRF→ELF変換 + ランタイム + リンカスクリプト — **完了**

- `srf2elf` — SRFオブジェクト(.o)とlib33アーカイブ(.lib)の両方に対応
- lld に S1C33 リロケーションサポート追加（REL_H/M/L PC基準修正済み）
- piece.ld — lk33互換ブロックシンボル定義（DEFAULT_CODE/DATA/BSS）
- cstart.c からソースビルドの crt0.o（pceAPPHEAD addend修正済み）
- sysroot 構築（ヘッダ + 変換済みライブラリ + リンカスクリプト）
- Clang ToolChain（BareMetal ベース、デフォルトリンク順序設定済み。2026-06-10 に P/ECE 用を `PIECEToolChain`（`PIECE.cpp`）として分離）

### Phase 6: P/ECE SDK統合テスト — **完了**

- hello.c のコンパイル→リンク→pex生成: **完了**（エミュレータでアプリ認識確認）
- fpkplay.c のコンパイル: **完了**（LowerCall / 間接呼び出し修正後）
- decode.c のコンパイル: **完了**（SP相対ld.b/シフト分割修正後）
- mus.c のコンパイル: **完了**（間接呼び出し修正後）
- ppack ELF対応版: **完了**
- 正確性検証（PSR/即値/pushn/構造体/double）: **全5項目完了**
- mini_nocrt（Cランタイムなし最小構成）エミュレータ動作確認: **完了**（2026-03）
  - ST+SL長押しでメニューへの戻り確認（カーネルへの制御移行正常）
  - AsmPrinter バンドルエミットバグ修正後の最新バイナリで確認済み
- 実機での動作確認: **完了**（2026-03）
  - mini_nocrt/mini1.pex・mini2.pex: vbuff塗りつぶし・ST+SLメニュー遷移すべて正常
  - minimal/mini_l.pex: sysroot crt0.o + libpceapi.a リンクで正常動作
  - hello/hello_l.pex: EPSON SDK CRT 関数（printf等）・システムメニュー呼び出し・メニュー復帰すべて正常
  - print/print.pex: pceFontPutStr 複数回呼び出し・pcesprintf 文字列フォーマット正常動作を確認
  - jien/jien.pex: ビットマップ表示（pceLCDSetObject + pceLCDDrawObject）、byval 構造体値渡し、SDK 描画ライブラリ統合を確認（2026-03）
  - fpkplay/fpkplay.pex: FPK音楽再生（LZSS展開 + muslib波形合成 + 8kHz/16kHz対応）を確認（2026-03）
  - pmdplay/pmdplay.pex: PMD音楽再生（複数楽曲切替 + muslib波形合成）を確認（2026-03）
- crt0.o + libpceapi.a による hello/ 動作確認: **完了**（2026-03）

### Post-Phase-6: compiler-rt + newlib Phase 1 — **完了**（2026-04）

- **fp.lib / idiv.lib → compiler-rt 置き換え**: `libclang_rt.builtins-s1c33.a` に移行。
  浮動小数点演算・整数除算・64bit整数ランタイムをすべて compiler-rt が提供。
  `compiler-rt/lib/builtins/s1c33/` に S1C33 ABI 準拠アセンブリ実装を追加。
- **64bit ランタイム完全提供**: `__fixsfdi`, `__fixunssfdi`, `__floatdisf`, `__cmpdi2` 等
  エプソン純正未実装だった関数を compiler-rt GENERIC_SOURCES が提供。
- **newlib ヘッダ移行**: 標準C ヘッダを newlib サブモジュール（`autch/newlib-s1c33`）から生成。
  S1C33 機械設定（`_JBLEN=6`, `__IEEE_LITTLE_ENDIAN`, `WIntType=UnsignedInt`）を追加。
  `sysroot` ブートストラップが完全自己完結（`make -C tools/crt` 1コマンドで構築可能）。
- **Clang DriverToolChain 更新**: `-lclang_rt.builtins-s1c33` を自動挿入、`-lfp -lidiv` を除去。
- **cpptest / C++ サポート確認**: `-flto=full` 使用時の `abort()`/`_exit()` LTO 問題を修正
  （`halt.c` をネイティブ ELF でビルド）。`operator new/delete` マングル名を SizeType=UnsignedLong に対応。
- **実機動作確認**: jien.pex / pcecircle.pex / fpkplay.pex すべて正常動作確認（2026-04）。

### Post-Phase-6: newlib Phase 2 Stage A — **完了**（2026-04-28）

- **newlib `libc.a` / `libm.a` のフルビルド + sysroot インストール**: `tools/crt/Makefile` で
  `newlib/newlib/configure` → `make all-target-newlib` → `cp libc.a libm.a $(SYSROOT)/lib/` を自動化。
- **newlib 側 S1C33 ポート完成**: `libc/machine/s1c33/{setjmp.S, longjmp.S}`、
  `libc/sys/s1c33/{syscalls.c, sbrk.c, _exit.c, write.c}`、`configure.host` / `acinclude.m4` 編集、
  `config.sub` への s1c33 CPU 認識追加。`autoreconf -i` (autoconf 2.69 / automake 1.15.1) で
  `configure` / `Makefile.in` 再生成。
- **BareMetal.cpp リンク順更新**: `-lc -lm` を `-lio -llib -lmath -lstring -lctype` の前に挿入し、
  newlib 優先 + EPSON SDK fallback の Stage A 構成に（Stage B で SDK 側を撤去）。
- **S1C33 backend の libcall 拡充**: 64-bit FP↔I64 変換 8 個（`__fixsfdi`, `__fixdfdi`,
  `__floatdisf`, `__floatdidf` 等）を `setLibcallImpl()` で追加。
- **frame lowering alignment fix**: `MFI.getStackSize()` を `alignTo(4)` で round up し、
  nano-vfprintf_float のような大きなフレームで発火していた alignment assert を解消。
- **ヒープ設計確定**: `_pceheapstart` / `_pceheapsize` (kernel pceHeap zone) + newlib sbrk above
  (上限チェックなし、kernel work area との衝突は trust モデル) + `_def_vbuff` を SYSERRVBUFF に
  alias して 11 KB BSS / アプリの節約。詳細は `docs/piece-symbols.md`。
- **`_sbrk` 4-byte alignment 保証**: S1C33 は unaligned word/halfword access が trap するため、
  malloc が返すポインタが必ず 4-aligned になるよう sbrk 側で `incr` を round up + 初期 `brk` も
  align-up。
- **iconv パイプライン整備**: clang は `-fexec-charset=` を実装上無視するため、`tools/crt/`
  内で UTF-8 ソース → SJIS 実行バイトの自動変換が必要なファイルは Makefile に
  `iconv -f UTF-8 -t CP932` ルールを挟むパターンを採用。
- **実機動作確認**: pmdplay（システムメニュー含む）正常動作確認（2026-04-28）。

### Post-Phase-6: newlib Phase 2 Stage B — **完了**（2026-05-15）

Stage A で全アプリの実機検証完了後に実施:
- BlackWings / odemaru / fpkplay / pmdplay 等の map ファイルで gcc33 era SDK ライブラリ
  (`libio.a / liblib.a / libmath.a / libstring.a / libctype.a`) への参照が 0 件であることを確認
- `BareMetal.cpp` から `-lio -llib -lmath -lstring -lctype` を削除
- `tools/crt/Makefile` の SDK ライブラリ srf2elf 変換ルール 5 本を撤去 (`SDK_LIBS` 変数も削除)
- `ctype_table.o`（newlib の `_ctype_[]` をシムするブリッジ）も newlib `libc.a` が `_ctype_` を持つため不要となり退役
- `tools/measure-lto.sh` の `LIBS=` も同様に整理
- EPSON SDK ライブラリ依存の完全解消 — `make` / `make sysroot` は `sdk/lib/` を一切読まない

### Post-Phase-6: from-source ports — **完了**（2026-05-15）

newlib Phase 2 Stage B と同時期に、シンプル / スプライト 2 ライブラリの **C/asm ソースからのネイティブビルド** を整備:
- **`tools/asm33conv/asm33conv.py` 拡張**: as33 の x プレフィクス拡張ニーモニック群（xld / xadd / xsub / xand / xoor / xcmp / xjp / xjr* / xcall / xsll / xsra / xsrl）を LLVM 標準アセンブリに展開。`[label]` 絶対アドレス参照は `ext sym@ah; ext sym@al; ld.X [%r8]` (R8=0 経由) に変換。`%sp` 関連は byte→word スケーリング（`xsub %sp,%sp,4` → `sub %sp,1` 等）。`.code/.half/.word/.lcomm/.comm` ディレクティブも LLVM 形式に翻訳。88 件のユニットテストでカバー。
- **`tools/simple/` / `tools/sprite/`**: 各々の Makefile が `asm33conv.py` → `clang -x assembler` パイプラインで `.s` をアセンブル、C ソースは通常の clang コンパイル。`libsimple.a` / `libdefinst.a` / `libsprite.a` を sysroot にインストール。
- **`tools/crt/include/` への P/ECE ヘッダ集約**: `PIECE_Bmp.h` / `PIECE_Std.h` / `draw.h` / `piece.h` / `smcvals.h` / `s1c33cpu.h` を `sdk/include/` から `tools/crt/include/` にコピー（SJIS/CRLF 保持）。`pclsprite.h` は `tools/sprite/` を canonical 元に、`simple.h` / `thread.h` は `tools/simple/` を canonical 元に。`sdk/include/` は reference material 化。
- **`tools/crt/include/s1c33cpu.h` 書き換え**: EPSON 原本の as33 専用ニーモニック (`xand`/`xoor`) を含むインライン asm マクロを、LLVM 標準命令 + 明示 `ext` に書き換え（`ENABLE` / `DISABLE` / `SET_IL0..SET_IL7` / `INT_BEGIN` 等）。
- **`tools/sprite/pclspbgcheck.c` の asm 切り出し**: gcc の literal-newline マルチライン `asm()` 文字列は clang が受理しないため、`bg_check` 関数本体を `pclspbgcheck_asm.s` に切り出し、`.c` 側は宣言のみ残置。

### Post-Phase-6: 既定トリプルと libc の切り替え — **完了**（2026-06〜07）

- **既定トリプルを `s1c33-none-piece` に統一**（2026-06-10）: P/ECE 用のドライバを `PIECEToolChain` として BareMetal から分離。`s1c33-none-elf` は P/ECE ランタイムなしのベアメタル用（r8-abs 既定 off）
- **既定 libc を picolibc に切り替え**（2026-06-17、実機検証済み）: §5.8.3。newlib は `NEWLIB=1` のロールバック用
- **i128 と幅広の libcall に対応**（2026-07-03）
- **Windows / MSVC でのビルドに対応**（2026-07-18）: sysroot の Makefile 群。手順は `docs/building-for-windows.md`

### Post-Phase-6: 監査とコア・ABI の追加 — **完了**（2026-12）

コード生成・MC・lld の監査と、STD 以外のコア・ABI への対応:

- **REL_H の配置を修正**: imm13[12:3]（§7.2）
- **遅延スロットをマニュアルのホワイトリスト方式に**: 既定はマニュアル §2.5.12 の一覧のみ、`-munsafe-delay-slots` で piece-emu の受け入れ範囲まで広げる。`call.d` / `ret.d` のスロットで SP を読む命令は常に禁止（§4.3、`docs/delay-slot-filler.md`）
- **即値ロードは PSR を定義しない**: `MOV_ri6/19/32`・`LDW_SYM_EXT*` から `Defs = [PSR]` を外し、再実体化を有効に（§5.9）
- **スタックを 4 バイト境界扱いに**: 揃え直し不可、`S1C33ClampAllocaAlign`（§3.3）
- **割り込みハンドラで ALR/AHR を退避**（§5.4）
- **swap / mirror の意味の修正、8 を超えるローテートの修正、i8 の bitreverse を mirror + ld.ub に**
- **`-s1c33-hoist-imm-in-loop=N`**（§5.11）
- **`-mabi=gnu33`**（S5U1C33001C 呼び出し規約、§3.6）
- **C33 PE コア**（`-mcpu=c33pe`、§2.4）: CPU 名を `c33std` / `c33pe` に整理（`s1c33209` / `generic` は廃止）、乗算器を独立した機能 `hwmul`（`-mno-hwmul`）に。PE 用の compiler-rt builtins（`lib/c33pe`）と、乗算器なしでビルドした `__mulsi3` を STD 用 builtins に追加

---

## 9. LLVMソースツリー上の配置

`llvm/llvm/lib/Target/S1C33/`（llvm サブモジュール内）:

```
S1C33.td / S1C33.h               ターゲット定義、CPU（c33std / c33pe）とサブターゲット機能
S1C33RegisterInfo.td / .h / .cpp レジスタ、予約レジスタ（R8 / gnu33 では R15）、eliminateFrameIndex
S1C33InstrFormats.td             命令フォーマット
S1C33InstrInfo.td / .h / .cpp    命令定義、擬似命令の展開（expandPostRAPseudo）、分岐解析
S1C33CallingConv.td              呼び出し規約（gcc33 / gnu33）
S1C33Schedule.td                 スケジューリングモデル
S1C33Subtarget.h / .cpp
S1C33TargetMachine.h / .cpp      パス構成
S1C33TargetTransformInfo.h / .cpp
S1C33ISelLowering.h / .cpp       DAG lowering（可変引数、byval、sret、libcall 登録）
S1C33ISelDAGToDAG.cpp            命令選択（シフト分割、FrameIndex、PE のシフト）
S1C33FrameLowering.h / .cpp      プロローグ・エピローグ、割り込みハンドラ
S1C33MachineFunctionInfo.h
S1C33ClampAllocaAlign.cpp        静的 alloca のアライメントを 4 に抑える IR パス（§3.3）
S1C33HoistImmInLoop.cpp          ループ内の即値の巻き上げ（§5.11）
S1C33ExpandExtPseudos.cpp        *_rri などを ext + 実命令に展開（RA 後）
S1C33DelaySlotFiller.cpp         遅延スロット充填（§4.3）
S1C33AsmPrinter.cpp
AsmParser/S1C33AsmParser.cpp
Disassembler/S1C33Disassembler.cpp
MCTargetDesc/                    AsmBackend（リラクゼーション）、MCCodeEmitter、ELFObjectWriter、
                                 FixupKinds、InstPrinter、MCAsmInfo、MCExpr（@h/@m/@l/@ah/@al 等）
TargetInfo/S1C33TargetInfo.h / .cpp
```

関連する他の場所: clang のターゲット（`clang/lib/Basic/Targets/S1C33.*`、`clang/lib/CodeGen/Targets/S1C33.cpp`）、ドライバ（`clang/lib/Driver/ToolChains/PIECE.*` と `BareMetal.cpp`）、lld（`lld/ELF/Arch/S1C33.cpp`）、compiler-rt（`compiler-rt/lib/builtins/s1c33/`）。

---

## 10. 参考にすべき既存バックエンド

| 参考対象 | 参考理由 |
|---|---|
| **RISC-V** | MCリラクゼーション、ELFリロケーション分割の実装 |
| **AVR** | 16ビット命令のエンコーディング、小規模レジスタセット |
| **MIPS** | ディレイドブランチ処理、GPレジスタの扱い |
| **Lanai** | 小規模で読みやすいバックエンド構成の参考 |
| **ARM (Thumb)** | 16ビット/32ビット混在命令の処理（構造的に参考） |

---

## 11. 一次資料一覧

以下のファイルは `docs/` にある。ISA・符号・レジスタ・メモリマップ・トラップは、まず `s1c33000_quick_reference.md` を見る:

| ファイル名 | 内容 | 主な参照セクション |
|---|---|---|
| `s1c33000_quick_reference.md` | 命令セット・符号・レジスタ・メモリマップ・トラップ表の要約 | CPU / ISA の質問の最初の参照先 |
| `S1C33000 コアCPUマニュアル 2001-03.pdf` | CPU仕様、命令セット、エンコーディング（STD コア） | 第3章(レジスタ), 第4章(命令コード), 第5章(命令リファレンス), 第7章(割り込み), §2.5.12(遅延スロット) |
| `S1C33 Family C33 PE コアマニュアル.pdf` | C33 PE コアの仕様と STD との差分 | §1.2, §5（差分）、§5.14.2（遅延スロット）。§2.4 |
| `S1C33 Family Cコンパイラパッケージ.pdf` | S5U1C33000C（gcc33）の ABI、ext33/pp33/as33仕様、SRF形式 | 6.5節(呼び出し規約), 第10章(ext33), 第8章(as33), 第9章(pp33), Appendix(srf33) |
| `S1C33 Family C-C++コンパイラパッケージ S5U1C33001C マニュアル Ver.4.0.0.pdf` | S5U1C33001C（xgcc / gnu33）の ABI | §6.4.3〜6.4.5（呼び出し規約）。§1.3、§3.6 |
| `S1C33209,201,222テクニカルマニュアル PRODUCT・FUNCTION.pdf` | S1C33209メモリマップ、周辺回路 | メモリマップ（リンカスクリプト用）、乗算器仕様 |
| `S1C33 family スタンダードコア用アプリケーションノート.pdf` | 割り込みハンドラ、ブート処理 | 割り込み処理パターン、INT_BEGIN/INT_ENDマクロ |
| `errata.md` | CPU・コンパイラ・ライブラリのエラッタ集 | §6のエラッタ情報の詳細版。piece-lab記事群からの調査結果と、本バックエンドで直したバグの記録 |
| `lib33_format.md` | lib33アーカイブ(.lib)のバイナリフォーマット | srf2elfの.lib対応時。マニュアルA-2とは異なる実フォーマット |
| `delay-slot-filler.md` | 遅延スロット充填の候補選定 | §4.3 |
| `piece-symbols.md` | piece.ld が定義するリンカシンボル、ヒープ配置 | §5.8.3 |
| `iram-placement.md` | 内蔵RAMへの配置（`.fastrun` 等） | §1.4 |

---

## 12. 用語対応表

LLVM実装時に混同しやすい用語の対応:

| エプソン純正用語 | LLVM対応概念 |
|---|---|
| 拡張命令（xcall, xld.w等） | 擬似命令（MachineInstrレベル） |
| ext33の命令展開 | MCリラクゼーション |
| ext33の2パスシンボル最適化 | MCAssembler反復収束 |
| as33のシンボルマスク（@h/@m/@l） | ELFリロケーション型 |
| pp33のビットフィールド演算子（^H/^M/^L） | 不要（コンパイラが直接生成） |
| lk33のセクション配置 | lldリンカスクリプト |
| SRF形式 | ELF形式（llvm-objcopyでバイナリ化） |
| .def形式（デバッグ情報） | DWARF |
| GP（グローバルポインタ） | R8 Reserved（カーネル規約 R8=0x0 を尊重）。固定値 `R8 == 0` を絶対アドレッシングの最適化基準に利用（§5.3）。MIPS スタイルの可変 GP は未実装 |
