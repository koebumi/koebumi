#!/bin/bash
# 空のプロファイルの Chrome を裏で立ち上げ、会議の画面を調べる版の隠しコマンドを順に試し、閉じる
S=$(cd "$(dirname "$0")" && pwd)
K=~/.t3/worktrees/koebumi/t3-c276cd8c-6b5aa0beea2acc50/.build/debug/Koebumi
[ -n "$(pgrep -x 'Google Chrome')" ] && { echo "Chrome がもう動いている。やめる"; exit 1; }
rm -rf "$S/out"; mkdir -p "$S/out"
P=$(mktemp -d "$S/profile.XXXX")
python3 -I "$S/server.py" "$S" & SERVER=$!
chrome() { open -gn -a "Google Chrome" --args --user-data-dir="$P" --no-first-run --no-default-browser-check --use-mock-keychain --disable-sync --disable-component-update --disable-background-networking --test-type --ignore-certificate-errors --host-resolver-rules="MAP * 127.0.0.1:8443" --window-size=1000,700 "$@"; }
chrome https://meet.google.com/abc-defg-hij https://bank1.example.com/
PID=""
for i in $(seq 1 50); do PID=$(ps -axo pid=,command= | grep -F -- "--user-data-dir=$P" | grep '/MacOS/Google Chrome ' | awk '{print $1}' | head -1); [ -n "$PID" ] && break; sleep 0.2; done
echo "Chrome pid=$PID"; sleep 3
probe() { # 名前 秒
  "$K" --meeting-window-tree "$PID" "$2" > "$S/out/$1.txt" 2>&1 & local k=$!
  # 消される前の記録（中身は偽ページの文だけ）を写す
  while kill -0 $k 2>/dev/null; do for d in "${TMPDIR%/}"/koebumi-window-tree-*; do [ -d "$d" ] && rsync -a "$d/" "$S/out/$1/" 2>/dev/null; done; sleep 0.3; done
  echo "== $1 終了 $("$S/press/press" "$PID" flag)"
}
echo "前: $("$S/press/press" "$PID" flag)"
( sleep 10; "$S/press/press" "$PID" tab 架空銀行; sleep 7; "$S/press/press" "$PID" tab Meet ) &
probe tabs 24
chrome --new-window https://bank2.example.com/; sleep 2; "$S/press/press" "$PID" windows
probe twowindows 8
chrome --new-window https://meet.google.com/lea-vees-now; chrome --new-window https://teams.microsoft.com/v2/; sleep 1
probe leaveteams 24
"$S/press/press" "$PID" windows
kill "$PID"; kill "$SERVER"; sleep 1.5
ps -p "$PID" >/dev/null && echo "まだ動いている" || echo "閉じた"
