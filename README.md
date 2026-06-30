# torabo-tsuki ZMK Builder

[torabo_tsuki_lp](https://github.com/sekigon-gonnoc/zmk-keyboard-torabo-tsuki-lp) の firmware を
ZMK 公式の Docker イメージ上でビルドする。`build.yaml` を解析して全ターゲットをビルドする、
GitHub Actions の `build-user-config` ワークフローのローカル再現版。

## シンプルな使い方

対象のキーボードリポジトリを clone して、その clone 先を `build.sh` に渡すだけ。

```bash
git clone https://github.com/sekigon-gonnoc/zmk-keyboard-torabo-tsuki-lp.git \
  keyboards/zmk-keyboard-torabo-tsuki-lp
./build.sh keyboards/zmk-keyboard-torabo-tsuki-lp   # 全ターゲットをビルド
```

- 出力は `firmware/<basename>/<artifact-name>.uf2`（`artifact-name` は `build.yaml`、無ければ `<board>-<shield>`）
- 初回は zmk + モジュールの取得が走って重い（2 回目以降は速い）
- `keyboards/` 配下は単なる推奨置き場。`<path>/config` さえあれば置き場所は任意（相対/絶対どちらも可）

## 便利な使い方

filter（ターゲット名への部分一致）やオプションで対象を絞れる。

```bash
./build.sh <path> --list                # ターゲット一覧を表示（-l）
./build.sh <path> <filter>...           # filter に一致するものだけビルド（複数指定で OR 一致）
./build.sh <path> <filter>... --flash   # ビルドして続けて書き込む（-f）
```

例:
```bash
./build.sh keyboards/zmk-keyboard-torabo-tsuki-lp --list
./build.sh keyboards/zmk-keyboard-torabo-tsuki-lp lp_right_c              # 右手だけビルド
./build.sh keyboards/zmk-keyboard-torabo-tsuki-lp lp_left_p lp_right_c    # 左右だけビルド（OR 一致）
./build.sh keyboards/zmk-keyboard-torabo-tsuki-lp lp_right_c --flash      # 右手をビルドして書き込み
```

### 書き込み（--flash）
`--flash`（`-f`）は **ビルドして、続けてそのまま `firmware/<basename>/<artifact-name>.uf2` を UF2 ブートローダへコピー**する。

- 複数一致した場合は**一致した順に「ビルド→書き込み」を 1 つずつ**繰り返す（split の左右をまとめて焼ける）
- ⚠️ **複数を順に焼くときは、1 つ書き込み終わるごとにその端末のケーブルを抜くこと。** 挿したままだと次の書き込みで同じドライブに取り違えて**先に焼いた方が上書き**される
- 焼き先は `INFO_UF2.TXT` を持つドライブを**自動検出**する（Linux/macOS はマウント済みドライブへ `cp`、WSL2 は Windows 側のドライブを PowerShell でコピー）。見つからない間はブートローダ待ちでポーリングし、複数あればどれに焼くか確認する

## 構成 / 仕組み

```
builder/
├── build.sh        # ビルド本体
├── keyboards/      # キーボードリポジトリの clone 先
├── .workspaces/    # 機種ごとの west workspace
└── firmware/       # 出力 .uf2
```

`keyboards/`・`.workspaces/`・`firmware/` は `<basename>/` ごとに作られる生成物で git 管理外。

- ツールチェーンイメージは `config/west.yml` が pin した zmk に合わせて自動判定する（仕組みは `build.sh` のコメント参照、`IMAGE=...` で上書き可）
- `zmk/zephyr/modules` は機種ごとに `.workspaces/<basename>/` に展開（各 ~4GB）。不要になったら
  `rm -rf .workspaces/<basename>` で削除可（次回ビルドで再取得）
- リポジトリ（extra module + config 供給元）と west workspace は**別ディレクトリに分離**している。
  リポジトリ root を west topdir にすると Kconfig が `Kconfig.zephyr` を再帰 source してエラーになるため。
  リポジトリ root に `zephyr/module.yml` があれば自動で `-DZMK_EXTRA_MODULES` を付与する
- コンテナは `--user $(id -u):$(id -g)` で実行し、生成物は全部ホストユーザー所有

## 動作環境
**Linux / WSL2 を想定**

- Linux: ◯
- WSL2: ◯（Windows ではこの中で実行する）
- macOS: ◯（既定の bash 3.2 でも動く）
- Windows ネイティブ shell（PowerShell / cmd）: ✗（bash スクリプト）
- Git Bash / MSYS2: ✗ 想定外（bind mount のパス変換や `--user` で要修正）

## 必要なもの
- docker
- git
