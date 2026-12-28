"""聞き分けの採点。発言ごとに、いちばん長く重なった話者の番号を答えとし、番号と人の対応は最も合うように決める。
使い方: python3 score.py <作業フォルダ> <diar の出力>
"""
import itertools, json, sys
from pathlib import Path
rows = [json.loads(l) for l in open(sys.argv[2]) if l.startswith("{")]
print("録音\t人数\t見つけた人数\t発言\t正しい人\t違う人\t拾えない\t秒\t処理の秒"); total = {}
for x in rows:
    t = json.loads((Path(sys.argv[1]) / x["file"].replace(".wav", ".json")).read_text()); guess = []
    for a, b, who in t["truth"]:
        o = {}
        for s, e, g in x["segments"]: o[g] = o.get(g, 0) + max(0, min(b, e) - max(a, s))
        g = max(o, key=o.get) if o else None; guess.append((who, g if g is not None and o[g] > .1 else None))
    found = sorted({s[2] for s in x["segments"]}); n = t["speakers"]; pool = found + [None] * max(0, n - len(found))
    right = max(sum(g is not None and g == m[w] for w, g in guess) for m in itertools.permutations(pool, n)); none = sum(g is None for _, g in guess)
    print(x["file"][:-4], n, len(found), len(guess), right, len(guess) - right - none, none, round(x["seconds"]), round(x["took"], 2), sep="\t")
    k = total.setdefault(x["file"].split("-")[0], [0, 0, 0]); k[0] += len(guess); k[1] += right; k[2] += none
for k, (n, a, m) in total.items(): print(f"{k}: {a}/{n} = {100 * a / n:.0f}%（拾えない {m}）")
