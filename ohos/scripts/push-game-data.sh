#!/usr/bin/env bash
# Push MHRise game data (exefs/romfs/aoc) into the OHOS app sandbox via hdc -b.
# Usage: bash ohos/scripts/push-game-data.sh [exefs|romfs|aoc|all]
# Data source: build/mhrise-game/data ; dest: <app filesDir>/mhrise
set +e
WS=/mnt/d/Users/liqih/Documents/deepseek-harness/default-workspace
HDC="$WS/tools/hdc-oh/hdc.exe"
T="${T:-192.168.2.247:45957}"
PKG=com.mhrise.relink.ohos
BASE=/data/storage/el2/base/haps/entry/files/mhrise
WINBASE='D:\Users\liqih\Documents\deepseek-harness\default-workspace'
SRC="$WS/build/mhrise-game/data"
LOG="$WS/build/push-game-data.log"
WHAT="${1:-all}"

mkdir -p "$(dirname "$LOG")"; : > "$LOG"
"$HDC" tconn "$T" >/dev/null 2>&1

winpath() {
  local p="$1"
  printf '%s\\%s' "$WINBASE" "$(printf '%s' "${p#"$WS/"}" | sed 's|/|\\|g')"
}

push_tree() {
  local sub="$1" n=0 fail=0
  while IFS= read -r -d '' f; do
    local rel="${f#"$SRC/"}" win
    win=$(winpath "$f")
    "$HDC" -t "$T" file send -b "$PKG" "$win" "$BASE/$rel" </dev/null >/dev/null 2>>"$LOG"
    if [ $? -eq 0 ]; then n=$((n+1)); else fail=$((fail+1)); echo "FAIL $rel" >> "$LOG"; fi
    if [ $(((n+fail) % 20)) -eq 0 ]; then echo "  $sub: $n ok / $fail fail" | tee -a "$LOG"; fi
  done < <(find "$SRC/$sub" -type f -print0)
  echo "$sub DONE: $n ok / $fail fail" | tee -a "$LOG"
}

case "$WHAT" in
  exefs) push_tree exefs ;;
  romfs) push_tree romfs ;;
  aoc)   push_tree aoc ;;
  all)   push_tree exefs; push_tree romfs; push_tree aoc ;;
  *) echo "usage: $0 [exefs|romfs|aoc|all]"; exit 1 ;;
esac
echo "LOG: $LOG"
