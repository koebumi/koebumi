#!/bin/bash
# 最後の測定。条件ごとに、音声を作る → 除く → 書き起こす → 音声を消す。書き起こしは 1 つずつ動かす。
# 使い方: run_test.sh <音声のフォルダ> <作業用のフォルダ> <結果のフォルダ> [条件...]
# 環境変数: KOEBUMI, READING, QWEN3_CACHE_DIR（evaluate.py と同じ）、REDUCE（reduce/main.swift を EchoReducer.swift と一緒にビルドしたもの）、
#           VQE と VQE_MODEL（LocalVQE を動かす道具とモデル。なければ飛ばす）
set -e
D="$1"; T="$2"; R="$3"; shift 3; H=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$T" "$R"
for c in ${@:-$(python3 -c "import sys; sys.path.insert(0,'$H'); import simulate; print(*simulate.CONDITIONS)")}; do
  [ -f "$R/$c.done" ] && continue
  rm -rf "$T/sim" "$T/ours" "$T/vqe"; mkdir -p "$T/sim" "$T/ours" "$T/vqe"
  python3 "$H/simulate.py" "$D" "$T/sim" test $c
  S="$T/sim/test-$c"
  "$REDUCE" "$T/ours" "$S"
  [ -n "$VQE" ] && nice "$VQE" "$T/vqe" "$VQE_MODEL" "$S" 2>> "$R/vqe-time.txt"
  one() { python3 "$H/evaluate.py" "$T/sim" "$1" "$R/$c.$2.json" --split test --model "${3:-haas-ja-v1.5}" | sed "s/^/$2 /"; }
  one clean clean; one mic mic; one system system; one "$T/ours" ours
  [ -n "$VQE" ] && one "$T/vqe" vqe
  one clean clean-kanaria kanaria-v1.0; one mic mic-kanaria kanaria-v1.0; one "$T/ours" ours-kanaria kanaria-v1.0
  cp "$S/events.json" "$R/$c.events.json"; touch "$R/$c.done"
  rm -rf "$T/sim" "$T/ours" "$T/vqe"
done
