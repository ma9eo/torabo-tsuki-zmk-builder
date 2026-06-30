# torabo-tsuki ZMK Builder

[torabo_tsuki_lp](https://github.com/sekigon-gonnoc/zmk-keyboard-torabo-tsuki-lp)（zmk v0.3 /
Zephyr 3.5、独自 board `bmp_boost`＋外部モジュール、トラックボール付き split）の firmware を ZMK 公式の Docker イメージ上でビルドする

```bash
git clone https://github.com/sekigon-gonnoc/zmk-keyboard-torabo-tsuki-lp.git \
  keyboards/zmk-keyboard-torabo-tsuki-lp
./build.sh keyboards/zmk-keyboard-torabo-tsuki-lp          # 全ターゲットをビルド
```

`build.yaml` を解析して全ターゲットをビルドする。GitHub Actions の `build-user-config`
ワークフローをローカルのコンテナで再現したもの。

## 使い方

まず対象リポジトリを手動で clone（`keyboards/` 配下は単なる推奨置き場）:

```bash
git clone https://github.com/sekigon-gonnoc/zmk-keyboard-torabo-tsuki-lp.git \
  keyboards/zmk-keyboard-torabo-tsuki-lp
```

あとは `build.sh` でビルド。`<path>` は clone 済みリポジトリへの**ローカルパス**:

- `<path>/config` があれば対象のリポジトリと判定するだけなので、**置き場所は任意**（相対/絶対、このディレクトリの外でも可）。
- west workspace も出力も **パスの basename 基準** で `.workspaces/<basename>/`・
  `firmware/<basename>/` にリポジトリごとに分けて作られる。**同じ basename の別 repo は
  これらを共有**してしまうので、分けたい場合は clone 先ディレクトリ名を変える。

```bash
./build.sh <path>                    # build.yaml の全ターゲットをビルド
./build.sh <path> <filter>...        # 名前に <filter> を含むターゲットだけビルド（複数指定で OR 一致）
./build.sh <path> --list             # ターゲット一覧と使用イメージを表示（ビルドしない）
./build.sh <path> <filter>... --flash   # ビルドして続けて UF2 ドライブへ書き込む
```

例:
`keyboards/tt` に clone 済みの場合
```bash
./build.sh keyboards/tt --list        # まず一覧を確認
./build.sh keyboards/tt               # 全部ビルド（初回は zmk + モジュール取得。重い）
./build.sh keyboards/tt right         # 右手側だけビルド
./build.sh keyboards/tt settings_reset
./build.sh keyboards/tt left right    # 左右だけビルド（複数 filter は OR 一致）
./build.sh keyboards/tt right --flash # 右手をビルドしてそのまま書き込み
./build.sh keyboards/tt left right --flash  # 左右を順にビルドして1つずつ書き込み
```

- `filter` は**複数指定でき**、いずれかに部分一致したターゲットが対象になる（OR 一致）。
- オプションは短縮形も使える: `--list`=`-l` / `--flash`=`-f`。
- 出力は `firmware/<basename>/<artifact-name>.uf2`（`artifact-name` は `build.yaml`、無ければ `<board>-<shield>`）。
- ツールチェーンイメージは自動判定（下記）。`IMAGE=...` で上書き可。

### 書き込み（--flash）
`--flash` は **ビルドして、続けてそのまま `firmware/<name>.uf2` を UF2 ブートローダへコピー**する（UF2 ボード向け）。

- 複数一致した場合は**一致した順に「ビルド→書き込み」を1つずつ**繰り返す（split の左右をまとめて焼ける）。1つに絞りたければ `filter` を具体的にする。
- 焼き先は `INFO_UF2.TXT` を持つドライブを**自動検出**:
  - **Linux / macOS**: マウント済みドライブを走査（`/run/media`・`/media`・`/Volumes`）して `cp`。
  - **WSL2**: **Windows 側でドライブ文字を検出し PowerShell でコピー**する
- 見つからない間は**ブートローダ待ち**でポーリング
- **複数挿さっている場合はどれにコピーするか確認**する
- split は左右それぞれをブートローダモードにして1つずつ実行する

## ツールチェーンイメージ

`config/west.yml` が pin する zmk の revision を読み、その zmk タグの
`.devcontainer/Dockerfile` の `FROM` を引いて使う。これで **リポジトリが pin した zmk
（＝ Zephyr バージョン）と常に一致**する（例: zmk `v0.3` → `zmkfirmware/zmk-dev-arm:3.5`）。

- 判定できない時は `zmkfirmware/zmk-build-arm:3.5-branch` にフォールバック。
- 明示指定して上書きも可: `IMAGE=zmkfirmware/zmk-build-arm:4.1-branch ./build.sh keyboards/<name>`

## 構成 / 仕組み

```
builder/
├── build.sh        # ビルド本体（build.yaml 解析 → イメージ判定 → コンテナで west build）
├── keyboards/      # キーボードリポジトリの clone 先（<name>/ ごと、git 管理外）
├── .workspaces/    # 機種ごとの west workspace（<name>/ ごと、zmk/zephyr/modules 展開先、git 管理外）
└── firmware/       # 出力 .uf2（<name>/ ごと、git 管理外）
```

- `zmk/zephyr/modules` は機種ごとに `.workspaces/<name>/` に展開（各 ~4GB）。不要になったら
  `rm -rf .workspaces/<name>` で削除可（次回ビルドで再取得）。
- リポジトリ（extra module + config 供給元）と west workspace は**別ディレクトリに分離**している。
  リポジトリ root を west topdir にすると Kconfig が `Kconfig.zephyr` を再帰 source してエラーになるため。
  リポジトリ root に `zephyr/module.yml` があれば自動で `-DZMK_EXTRA_MODULES` を付与する。
- コンテナは `--user $(id -u):$(id -g)` で実行し、生成物は全部ホストユーザー所有。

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
