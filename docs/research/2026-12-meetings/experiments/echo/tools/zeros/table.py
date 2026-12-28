"""zeros の出力をまとめる。使い方: table.py <出力>...   環境変数 BY: 分ける条件（例 zero,text）"""
import os, sys
from collections import defaultdict
by = [b for b in os.environ.get("BY", "").split(",") if b]
for path in sys.argv[1:]:
    kept, leak = defaultdict(list), defaultdict(list)
    for line in open(path):
        w = line.split(); tags = dict(x.split("=") for x in w[1:-1] if "=" in x); key = " ".join(f"{b}={tags.get(b, '-')}" for b in by)
        (kept if w[0] == "kept" else leak)[key].append(float(w[-1]))
    for k in sorted(set(kept) | set(leak)):
        x, y = sorted(kept.get(k, [])), leak.get(k, [])
        s = f"発言 {len(x)}: 最小 {x[0]:.0f}% 5%点 {x[len(x) // 20]:.0f}% 平均 {sum(x) / len(x):.1f}% 半分未満 {sum(v < 50 for v in x)}件 " if x else ""
        print(f"{os.path.basename(path):28} {k:20} {s}漏れ 平均 {sum(y) / len(y):.2f} 最大 {max(y):.1f} 秒" if y else f"{path} {k} {s}")
