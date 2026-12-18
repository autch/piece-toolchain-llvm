# Docker イメージで P/ECE アプリを開発する

LLVM のビルド（[`setup.md`](setup.md)）を自分で行わずに、ビルド済みのツールチェインを
Docker イメージとして使う方法。

- イメージ: `ghcr.io/autch/piece-toolchain-llvm`
- 対応プラットフォーム: `linux/amd64`、`linux/arm64`（1 つのタグで両方を提供。
  Apple Silicon の Mac でも Docker Desktop / OrbStack 等でネイティブに動く）

---

## 1. イメージの中身

すべて `/opt/llvm-c33`（環境変数 `C33HOME`）以下にあり、`bin/` は `PATH` に入っている。

| 種類 | 内容 |
|---|---|
| コンパイラ・リンカ | `clang` / `clang++` / `ld.lld`（既定ターゲット `s1c33-none-piece`） |
| binutils 相当 | `llvm-ar` `llvm-ranlib` `llvm-nm` `llvm-objdump` `llvm-objcopy` `llvm-strip` `llvm-readelf` `llvm-size` `llvm-symbolizer` `llvm-addr2line` `llvm-cxxfilt` |
| エディタ支援 | `clangd`、`clang-format` |
| デバッガ | `lldb`（piece-emu へ GDB RSP で接続する用途） |
| P/ECE ツール | `ppack`（ELF → `.pex`）、`asm33conv`（as33 構文の変換） |
| sysroot | `sysroot/s1c33-none-piece/`：crt0、libpceapi、picolibc、compiler-rt、muslib、simple、definst、sprite と各ヘッダ |
| Makefile 断片 | `llvm-c33.makefile`（リポジトリのものと同じ変数を、イメージ内のパスで定義） |
| エミュレータ | `piece-emu`（ベアメタル ELF 実行）、`piece-emu-headless-system`（PFI からカーネルを起動するスクリプト駆動版）、`mkpfi`、`pfar`。SDL の GUI 版は含まない |

sysroot は clang に組み込みの既定値（`bin/` からの相対パス）なので、`--sysroot` を
指定する必要はない。

---

## 2. 取得

```sh
docker pull ghcr.io/autch/piece-toolchain-llvm:latest
```

タグの種類：

| タグ | 意味 |
|---|---|
| `latest` | 最新のリリース（`v*` タグ） |
| `v…` | 各リリース（リポジトリの Git タグ名と同じ） |
| `sha-xxxxxxx` | ビルド元コミット |
| `main` 等 | ブランチから手動でビルドしたもの（開発版） |

イメージが本リポジトリの GitHub Actions でビルドされたものかは、GitHub CLI で検証できる：

```sh
gh attestation verify oci://ghcr.io/autch/piece-toolchain-llvm:latest \
  -R autch/piece-toolchain-llvm
```

---

## 3. アプリをビルドする

プロジェクトのディレクトリをコンテナの `/work` にマウントして使う。
`--user` を付けないと、生成物が root 所有になる。

```sh
# 対話シェル
docker run --rm -it --user "$(id -u):$(id -g)" \
  -v "$PWD":/work ghcr.io/autch/piece-toolchain-llvm

# make を 1 回だけ実行
docker run --rm --user "$(id -u):$(id -g)" \
  -v "$PWD":/work ghcr.io/autch/piece-toolchain-llvm make
```

### Makefile

`llvm-c33.makefile` を取り込めば、`$(CC)` `$(LD)` `$(AR)` `$(PPACK)` がイメージ内の
ツールを指す。

```make
include $(C33HOME)/llvm-c33.makefile

CFLAGS := -O2 -Wall $(CFLAGS)

all: hello.pex

hello.pex: hello.elf
	$(PPACK) -e -n"hello" $< -o$@
hello.elf: hello.o
	$(LD) $(LDFLAGS) -o $@ $^
hello.o: hello.c
	$(CC) $(CFLAGS) -c $< -o $@
```

リポジトリの `app/*/Makefile` は `include ../../llvm-c33.makefile` とリポジトリ内の
相対パスで取り込んでいるので、イメージで使うときはこの 1 行を
`include $(C33HOME)/llvm-c33.makefile` に置き換える。
SIMPLE / スプライト / 音楽ライブラリを使う場合は、`LDFLAGS` 等に
`-lsimple` `-lsprite` `-lmuslib` `-ldefinst` を加える（[`build-howto.md`](build-howto.md) 参照）。

### コマンドを直接使う

```sh
clang -O2 -c hello.c -o hello.o
clang -o hello.elf hello.o          # ld.lld と既定のリンカスクリプトが使われる
ppack -e -n"hello" hello.elf -ohello.pex
```

---

## 4. エディタ（VS Code Dev Containers）

イメージには `clangd` が入っているので、VS Code の Dev Containers 拡張を使うと
補完・定義ジャンプ・診断が P/ECE のヘッダに対して効く。プロジェクトに
`.devcontainer/devcontainer.json` を置く：

```json
{
  "name": "P/ECE",
  "image": "ghcr.io/autch/piece-toolchain-llvm:latest",
  "workspaceFolder": "/work",
  "workspaceMount": "source=${localWorkspaceFolder},target=/work,type=bind",
  "containerEnv": { "HOME": "/tmp" },
  "customizations": {
    "vscode": {
      "extensions": ["llvm-vs-code-extensions.vscode-clangd"],
      "settings": { "clangd.path": "/opt/llvm-c33/bin/clangd" }
    }
  }
}
```

clangd も既定ターゲットと sysroot を組み込みで持っているので、Makefile だけの
プロジェクトでも P/ECE のヘッダを解決する。マクロ定義や `-I` を追加している場合は、
プロジェクト直下に `compile_flags.txt`（1 行に 1 フラグ）を置いて clangd に伝える。

---

## 5. エミュレータとデバッガ

### ベアメタル ELF

`piece-emu` はカーネルなしで ELF を直接実行する（バックエンドの検証や、ハードウェアに
依存しないコードのテスト向け）。詳細は [`emulator-agent-guide.md`](emulator-agent-guide.md)。

```sh
piece-emu test.elf                        # 実行（終了コード 0 = PASS）
piece-emu --trace test.elf 2>trace.log    # 全命令の逆アセンブルを記録

# LLDB でデバッグ（同じコンテナ内で）
piece-emu --gdb --gdb-port 1234 test.elf &
lldb test.elf -o "gdb-remote 1234"
```

### P/ECE アプリ（.pex）

`.pex` を動かすにはカーネルを含むフラッシュイメージ（PFI）が必要で、これは
イメージに含まれていない。公式のアップデートパッケージの `all.bin` から `mkpfi` で
作る（手順は piece-emu の README「PFI イメージを用意する」）。

```sh
mkpfi -512kb all.bin piece.pfi       # PFI を作る（2MB 改造機は -2mb）
pfar piece.pfi -a hello.pex          # アプリを PFI の PFFS に追加
```

画面を見ながら動かすには、ホストで piece-emu の GUI 版（SDL3）か libretro コアを使う。
イメージ内の `piece-emu-headless-system` はスクリプトでボタン入力を与え、フレームごとの
VRAM ハッシュや PNG を出力するもの（使い方は piece-emu の
`docs/headless-system-script.md`）。

---

## 6. イメージを自分でビルドする

リポジトリ直下の `Dockerfile` からビルドできる。`llvm` と `picolibc` のサブモジュールが
必要（piece-emu は Dockerfile がコミットを固定して取得する）。

```sh
git submodule update --init --depth 1 llvm picolibc
docker build -t llvm-c33 .
.github/scripts/docker-smoke-test.sh llvm-c33   # 全ツールの起動と app/hello のビルドを確認
```

- LLVM（clang・lld・lldb・clangd）を Release でビルドするため時間がかかる。
  実測（2026-12-18、Xeon E-2324G 4C4T、キャッシュなし）：LLVM の段階が約 71 分、
  sysroot・piece-emu を含む残りは数分。できるイメージは約 530MB。
- piece-emu の版は `--build-arg PIECE_EMU_REV=<commit>` で変えられる。
- `.dockerignore` は必要なものだけを送る許可リスト方式。手元でビルドした `.o` / `.a` が
  イメージに混入しないよう、ビルド生成物を明示的に除外している。

---

## 7. 公開（メンテナ向け）

`.github/workflows/docker.yml` が GHCR へ公開する。

- 起動条件は `v*` タグの push と手動実行（`workflow_dispatch`）。ビルドが長いため、
  通常の push では動かない。
- amd64 / arm64 をそれぞれのネイティブランナー（`ubuntu-24.04` / `ubuntu-24.04-arm`）で
  並行ビルドし、1 つのマルチアーキテクチャイメージにまとめ、ビルドの provenance
  attestation を付ける。最後に公開したイメージを両アーキテクチャで pull して
  `.github/scripts/docker-smoke-test.sh` を実行する。
- GHCR のパッケージは初回の公開時に private で作られる。一度だけ、パッケージの設定で
  public に変更する。
