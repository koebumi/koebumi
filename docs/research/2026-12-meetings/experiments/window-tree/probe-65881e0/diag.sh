#!/bin/bash
# diag.sh <真にする時刻> <秒>: 立ち上げ直後からの変わり方を見る
S=$(cd "$(dirname "$0")" && pwd)
[ -n "$(pgrep -x 'Google Chrome')" ] && { echo "Chrome がもう動いている。やめる"; exit 1; }
P=$(mktemp -d "$S/profile.XXXX")
python3 -I "$S/server.py" "$S" & SERVER=$!
open -gn -a "Google Chrome" --args --user-data-dir="$P" --no-first-run --no-default-browser-check --use-mock-keychain --disable-sync --disable-component-update --disable-background-networking --test-type --ignore-certificate-errors --host-resolver-rules="MAP * 127.0.0.1:8443" --window-size=1000,700 https://meet.google.com/abc-defg-hij https://bank1.example.com/
for i in $(seq 1 50); do PID=$(ps -axo pid=,command= | grep -F -- "--user-data-dir=$P" | grep '/MacOS/Google Chrome ' | awk '{print $1}' | head -1); [ -n "$PID" ] && break; sleep 0.1; done
"$S/watch/watch" "$PID" "$2" "$1"
kill "$PID"; kill "$SERVER" 2>/dev/null; sleep 1.2; ps -p "$PID" >/dev/null && echo "まだ動いている" || echo 閉じた
