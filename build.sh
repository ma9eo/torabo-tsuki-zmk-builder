#!/usr/bin/env bash

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FW_DIR="$HERE/firmware"
WS_DIR="$HERE/.workspaces"
DEFAULT_IMAGE="zmkfirmware/zmk-build-arm:3.5-branch"   # 自動判定できない時のフォールバック

docker info >/dev/null 2>&1 || {
  echo "ERROR: can't talk to the Docker daemon (running? in the 'docker' group?)"; exit 1; }

usage() { echo "usage: $0 <repo-path> [filter|--list]   (repo-path = a cloned keyboard repo, e.g. keyboards/<name>)"; exit 1; }

[ $# -ge 1 ] || usage
SPEC="$1"; FILTER="${2:-}"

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
[ -f "$REPO/build.yaml" ] || { echo "ERROR: $REPO/build.yaml not found"; exit 1; }

# --- ツールチェーンイメージを自動判定 ----------------------------------------
# config/west.yml が pin した zmk の remote/revision を awk で取り出し、その zmk タグの
# .devcontainer/Dockerfile の FROM を curl で引く。IMAGE= 指定時はそちらを優先。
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

echo "repo:    $REPO"
echo "image:   $IMAGE_R"
if [ -n "$FILTER" ] && [ "$FILTER" != "--list" ]; then
  echo "targets: ${#TARGETS[@]}  (build filter: $FILTER)"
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

if [ "$FILTER" = "--list" ]; then exit 0; fi

# --- 1ターゲットをビルド -----------------------------------------------------
build_one() {
  local name="$1" board="$2" shield="$3" snippet="$4" cmake="$5"
  mkdir -p "$FW_DIR" "$WS/.home" "$WS/config"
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
  cp "$out" "$FW_DIR/$name.uf2"
  echo ">> firmware/$name.uf2"
}

built=0
for line in "${TARGETS[@]}"; do
  IFS=$'\t' read -r name board shield snippet cmake <<<"$line"
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && continue           # filter 指定時は名前で絞り込み
  echo "----------------------------------------------------------------"
  build_one "$name" "$board" "$shield" "$snippet" "$cmake"
  built=$((built+1))
done
echo "================================================================"
[ "$built" -gt 0 ] && echo "built $built target(s) -> firmware/" || echo "no targets matched filter '$FILTER'"
