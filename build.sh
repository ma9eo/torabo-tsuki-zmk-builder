#!/usr/bin/env bash

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FW_DIR="$HERE/firmware"
WS_DIR="$HERE/.workspaces"
DEFAULT_IMAGE="zmkfirmware/zmk-build-arm:3.5-branch"   # 自動判定できない時のフォールバック
IS_WSL=0; grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null && IS_WSL=1

docker info >/dev/null 2>&1 || {
  echo "ERROR: can't talk to the Docker daemon (running? in the 'docker' group?)"; exit 1; }

usage() {
  echo "usage: $0 <repo-path> [filter...] [--list|--flash]"
  echo "  <repo-path>   clone 済みキーボードリポジトリへのパス（例: keyboards/<name>）"
  echo "  filter        ターゲット名への部分一致（複数指定で OR。ビルド/フラッシュ対象を絞る）"
  echo "  --list, -l    ターゲット一覧を表示するだけ"
  echo "  --flash, -f   ビルドして続けて書き込む（一致した順に1つずつ）"
  exit 1
}

[ $# -ge 1 ] || usage
SPEC="$1"; shift
MODE="build"; FILTERS=()
for a in "$@"; do
  case "$a" in
    --list|-l)         MODE="list" ;;
    --flash|-f)        MODE="flash" ;;
    -*)      echo "unknown option: $a"; usage ;;
    *)       FILTERS+=("$a") ;;
  esac
done

# --- <repo> をローカルパス(REPO)に解決 ---------------------------------------
resolve_repo() {
  local spec="$1"
  if [ -d "$spec/config" ]; then REPO="$(cd "$spec" && pwd)"; return; fi
  echo "ERROR: '$spec' is not a keyboard repo (no '$spec/config'). Pass a path to a cloned repo (anywhere on disk)."
  exit 1
}
resolve_repo "$SPEC"
NAME="$(basename "$REPO")"
WS="$WS_DIR/$NAME"
OUT="$FW_DIR/$NAME"        # 出力 .uf2 はリポジトリごとに firmware/<name>/ へ
[ -f "$REPO/build.yaml" ] || { echo "ERROR: $REPO/build.yaml not found"; exit 1; }

# --- ツールチェーンイメージを自動判定 ----------------------------------------
# config/west.yml が pin した zmk の remote/revision を awk で取り出し、その zmk タグの
# .devcontainer/Dockerfile の FROM を curl で引く。こうするとリポジトリが pin した zmk
# （＝ Zephyr バージョン）と常にイメージが一致する（例: zmk v0.3 → zmkfirmware/zmk-dev-arm:3.5）。
# 判定できない時は DEFAULT_IMAGE にフォールバック。IMAGE= 指定時はそちらを優先。
detect_image() {
  if [ -n "${IMAGE:-}" ]; then echo "$IMAGE"; return; fi
  local info base name rev raw img
  info="$(awk '
    function strip(s){ sub(/^[ \t]*/,"",s); sub(/[ \t]*$/,"",s); gsub(/^["\047]+|["\047]+$/,"",s); return s }
    /^[ \t]*#/ { next }
    /^  remotes:/  { sec="r"; next }
    /^  projects:/ { sec="p"; next }
    /^  [A-Za-z]/  { sec="o" }
    /^    -[ \t]/ {
      if (sec=="r" && rn!="") rb[rn]=ru
      if (sec=="p" && pn!="") { prem[pn]=pr; prev[pn]=pv; pimp[pn]=pi }
      rn=ru=""; pn=pr=pv=pi=""
    }
    {
      k=$0; sub(/^[ \t]*-?[ \t]*/,"",k)
      if      (k ~ /^name:/)     { v=strip(substr(k,6));  if(sec=="r")rn=v; else if(sec=="p")pn=v }
      else if (k ~ /^url-base:/) ru=strip(substr(k,10))
      else if (k ~ /^remote:/)   pr=strip(substr(k,8))
      else if (k ~ /^revision:/) pv=strip(substr(k,10))
      else if (k ~ /^import:/)   pi=strip(substr(k,8))
    }
    END {
      if (sec=="r" && rn!="") rb[rn]=ru
      if (sec=="p" && pn!="") { prem[pn]=pr; prev[pn]=pv; pimp[pn]=pi }
      zk=""
      for (n in pimp) if (n=="zmk" || pimp[n]=="app/west.yml") zk=n
      if (zk!="") print rb[prem[zk]], zk, prev[zk]
    }
  ' "$REPO/config/west.yml")" || true
  read -r base name rev <<<"$info"
  if [ -n "${base:-}" ] && [ -n "${rev:-}" ]; then
    raw="${base/github.com/raw.githubusercontent.com}/$name/$rev/.devcontainer/Dockerfile"
    img="$(curl -fsSL "$raw" 2>/dev/null | grep -m1 -E '^FROM' | awk '{print $2}' | sed 's#^docker.io/##')"
  fi
  echo "${img:-$DEFAULT_IMAGE}"
}
IMAGE_R="$(detect_image)"

# --- build.yaml を TSV ターゲットに解析: name<TAB>board<TAB>shield<TAB>snippet<TAB>cmake ---
# よくあるブロック形式の `include:` リストに対応（flow 形式や top-level の
# board×shield マトリクスは非対応）。artifact-name → 出力名（無ければ <board>-<shield>）。
parse_targets() {
  awk '
    function strip(s){ sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s); gsub(/^["\047]+|["\047]+$/,"",s); return s }
    function emit(){
      if(!have) return
      name=art
      if(name==""){ name=board; if(shield!=""){ sh=shield; gsub(/ /,"+",sh); name=board"-"sh } }
      gsub(/\//,"_",name); gsub(/ /,"+",name)
      print name"\t"board"\t"shield"\t"snippet"\t"cmake
      have=0; board=""; shield=""; snippet=""; art=""; cmake=""
    }
    /^[ \t]*#/ { next }
    /^include:/ { sec=1; next }
    /^[A-Za-z]/ { sec=0 }
    sec && /^[ \t]*-[ \t]/ { emit(); have=1 }
    sec {
      k=$0; sub(/^[ \t]*-?[ \t]*/,"",k)
      if      (k ~ /^board:/)         board=strip(substr(k,7))
      else if (k ~ /^shield:/)        shield=strip(substr(k,8))
      else if (k ~ /^snippet:/)       snippet=strip(substr(k,9))
      else if (k ~ /^artifact-name:/) art=strip(substr(k,15))
      else if (k ~ /^cmake-args:/)    cmake=strip(substr(k,12))
    }
    END{ emit() }
  ' "$REPO/build.yaml"
}
TARGETS=()
while IFS= read -r line; do TARGETS+=("$line"); done < <(parse_targets)
[ "${#TARGETS[@]}" -gt 0 ] || { echo "ERROR: no targets parsed from build.yaml"; exit 1; }

# flash は一覧不要なので list/build のときだけカタログ表示
if [ "$MODE" != "flash" ]; then
  echo "repo:    $REPO"
  echo "image:   $IMAGE_R"
  if [ "${#FILTERS[@]}" -gt 0 ]; then
    echo "targets: ${#TARGETS[@]}  (filter: ${FILTERS[*]})"
  else
    echo "targets: ${#TARGETS[@]}"
  fi
  echo
  i=0
  for line in "${TARGETS[@]}"; do
    IFS=$'\t' read -r name board shield snippet cmake <<<"$line"
    i=$((i + 1))
    printf '  %2d. %s\n' "$i" "$name"
    printf '        board=%-11s shield=%s\n' "$board" "${shield:--}"
    [ -n "$snippet" ] && printf '        snippet=%s\n' "$snippet"
    [ -n "$cmake" ]   && printf '        cmake=%s\n'   "$cmake"
  done
fi

[ "$MODE" = "list" ] && exit 0

# --- 1ターゲットをビルド -----------------------------------------------------
build_one() {
  local name="$1" board="$2" shield="$3" snippet="$4" cmake="$5"
  mkdir -p "$OUT" "$WS/.home" "$WS/config"
  cp -R "$REPO/config/." "$WS/config/"          # keymap/.conf を workspace に反映

  local tty=(); [ -t 0 ] && tty=(-it)
  run() {
    docker run --rm "${tty[@]}" --user "$(id -u):$(id -g)" -e HOME=/ws/.home \
      -v "$WS":/ws -v "$REPO":/repo -w /ws "$IMAGE_R" "$@"
  }

  # 初回のみ: config/west.yml が pin した zmk + 全モジュールを取得
  if [ ! -d "$WS/.west" ] || [ ! -d "$WS/zmk" ]; then
    echo ">> init workspace for $NAME (one-time, slow)..."
    run bash -c 'west init -l config && west update && west zephyr-export'
  fi

  local snips=(); local s; for s in $snippet; do snips+=(-S "$s"); done   # snippet → 個別の -S
  local extra=(); [ -e "$REPO/zephyr/module.yml" ] && extra=(-DZMK_EXTRA_MODULES=/repo)  # repo を module 追加
  local cmargs=(); local a; for a in $cmake; do cmargs+=("$a"); done      # build.yaml の cmake-args

  echo ">> building $name"
  run west build -p -s zmk/app -b "$board" -d "build/$name" "${snips[@]}" -- \
    -DSHIELD="$shield" -DZMK_CONFIG=/ws/config "${extra[@]}" "${cmargs[@]}"

  local out="$WS/build/$name/zephyr/zmk.uf2"
  [ -f "$out" ] || { echo "ERROR: no zmk.uf2 at $out"; return 1; }
  cp "$out" "$OUT/$name.uf2"
  echo ">> firmware/$NAME/$name.uf2"
}

# --- 出来た .uf2 を UF2 ブートローダへ書き込む -------------------------------
# WSL2 は USB ドライブを /mnt に自動マウントしないので、Windows 側でドライブを探して
# PowerShell でコピー。Linux/macOS は INFO_UF2.TXT を持つマウント済みドライブへ cp。
do_flash() {
  local uf2="$1"
  [ -f "$uf2" ] || { echo "ERROR: $uf2 が見つかりません"; exit 1; }
  if [ "$IS_WSL" = 1 ]; then flash_wsl "$uf2"; else flash_unix "$uf2"; fi
}

# 候補番号を選ばせて REPLY_SEL に入れる（1件なら即決定）
_choose() {  # $1=ラベル, 残り=候補
  local label="$1"; shift
  if [ "$#" -eq 1 ]; then REPLY_SEL="$1"; return; fi
  echo "複数の UF2 ドライブが見つかりました:" >&2
  local i=1 c; for c in "$@"; do echo "  $i) $c" >&2; i=$((i + 1)); done
  [ -t 0 ] || { echo "ERROR: 非対話環境で複数検出。1つだけにしてください" >&2; exit 1; }
  local sel
  while :; do
    printf "%s [1-%d]: " "$label" "$#" >&2
    read -r sel || exit 1
    if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "$#" ]; then break; fi
    echo "  無効な入力です" >&2
  done
  eval "REPLY_SEL=\${$sel}"   # shift 済みなので候補は $1.. に並ぶ
}

flash_unix() {  # Linux / macOS
  local uf2="$1" drives=() d tries=0
  while :; do
    drives=()
    for d in /run/media/*/* /media/*/* /media/* /Volumes/*; do
      if [ -d "$d" ] && [ -f "$d/INFO_UF2.TXT" ]; then drives+=("$d"); fi
    done
    [ "${#drives[@]}" -gt 0 ] && break
    [ "$tries" -eq 0 ] && echo ">> UF2 ドライブ待ち。キーボードをブートローダモードに... (Ctrl-C で中止)"
    tries=$((tries + 1)); [ "$tries" -ge 180 ] && { echo "ERROR: タイムアウト"; exit 1; }
    sleep 1
  done
  _choose "どれにコピーしますか？" "${drives[@]}"
  echo ">> flashing $(basename "$uf2") -> $REPLY_SEL"
  cp "$uf2" "$REPLY_SEL/" && sync
  echo ">> done（デバイスが自動でリブートします）"
}

flash_wsl() {  # WSL2: Windows のドライブを探して PowerShell でコピー
  local uf2="$1" letters=() L tries=0
  while :; do
    letters=()
    while IFS= read -r L; do [ -n "$L" ] && letters+=("$L"); done < <(_wsl_uf2_letters)
    [ "${#letters[@]}" -gt 0 ] && break
    [ "$tries" -eq 0 ] && echo ">> UF2 ドライブ待ち。キーボードをブートローダモードに... (Ctrl-C で中止)"
    tries=$((tries + 1)); [ "$tries" -ge 180 ] && { echo "ERROR: タイムアウト"; exit 1; }
    sleep 1
  done
  local labels=(); for L in "${letters[@]}"; do labels+=("$L:"); done
  _choose "どれにコピーしますか？" "${labels[@]}"
  L="${REPLY_SEL%:}"
  local src; src="$(wslpath -w "$uf2")"
  echo ">> flashing $(basename "$uf2") -> ${L}:"
  powershell.exe -NoProfile -Command "Copy-Item -LiteralPath '$src' -Destination '${L}:\\'" >/dev/null 2>&1 || true
  echo ">> done"
}

# INFO_UF2.TXT を持つ Windows ドライブ文字を列挙（1行1文字）
_wsl_uf2_letters() {
  powershell.exe -NoProfile -Command '
    Get-Volume | Where-Object DriveLetter |
      Where-Object { Test-Path (($_.DriveLetter) + ":\INFO_UF2.TXT") } |
      ForEach-Object { $_.DriveLetter }
  ' 2>/dev/null | tr -d ' \r'
}

# filter で対象ターゲットを抽出（複数 filter は OR 一致。順序は build.yaml のまま）
MATCHES=()
for line in "${TARGETS[@]}"; do
  IFS=$'\t' read -r name board shield snippet cmake <<<"$line"
  if [ "${#FILTERS[@]}" -eq 0 ]; then
    MATCHES+=("$line")
  else
    for f in "${FILTERS[@]}"; do
      [[ "$name" == *"$f"* ]] && { MATCHES+=("$line"); break; }
    done
  fi
done
[ "${#MATCHES[@]}" -gt 0 ] || { echo "no targets matched filter: ${FILTERS[*]}"; exit 1; }

# flash モード: 一致した順にビルド → そのまま書き込む
if [ "$MODE" = "flash" ]; then
  for line in "${MATCHES[@]}"; do
    IFS=$'\t' read -r name board shield snippet cmake <<<"$line"
    echo "----------------------------------------------------------------"
    build_one "$name" "$board" "$shield" "$snippet" "$cmake"
    echo ">> flash $name"
    do_flash "$OUT/$name.uf2"
  done
  exit 0
fi

# build モード: 一致したターゲットをビルド
built=0
for line in "${MATCHES[@]}"; do
  IFS=$'\t' read -r name board shield snippet cmake <<<"$line"
  echo "----------------------------------------------------------------"
  build_one "$name" "$board" "$shield" "$snippet" "$cmake"
  built=$((built + 1))
done
echo "================================================================"
echo "built $built target(s) -> firmware/$NAME/"
