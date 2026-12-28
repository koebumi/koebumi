#!/bin/bash
# 使い方: run.sh <銀行のタブの数>。空のプロファイルの Chrome を裏で立ち上げ、木を読み、閉じる
S=$(cd "$(dirname "$0")" && pwd)
P=$(mktemp -d "$S/profile.XXXX")
python3 -I "$S/server.py" "$S" & SERVER=$!
urls="https://meet.google.com/abc-defg-hij"
for i in $(seq 1 "$1"); do urls="$urls https://bank$i.example.com/"; done
before=$(pgrep -x "Google Chrome" | tr '\n' ' ')
[ -n "$before" ] && { echo "Chrome がもう動いている。やめる"; kill $SERVER; exit 1; }
open -gn -a "Google Chrome" --args --user-data-dir="$P" --no-first-run --no-default-browser-check --use-mock-keychain --disable-sync \
  --disable-component-update --disable-background-networking --test-type --ignore-certificate-errors --host-resolver-rules="MAP * 127.0.0.1:8443" \
  --window-size=1000,700 $urls
PID=""
for i in $(seq 1 50); do
  PID=$(ps -axo pid=,command= | grep -F -- "--user-data-dir=$P" | grep '/MacOS/Google Chrome ' | awk '{print $1}' | head -1)
  [ -n "$PID" ] && break; sleep 0.2
done
echo "Chrome pid=$PID"
sleep 3
"$S/tree/tree" "$PID"
kill "$PID"; kill "$SERVER"
sleep 1; ps -p "$PID" >/dev/null && echo "まだ動いている" || echo "閉じた"
