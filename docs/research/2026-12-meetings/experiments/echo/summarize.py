"""run_test.sh の結果を 1 つの表にまとめる。

使い方: summarize.py <結果のフォルダ> [出力 JSON]
環境変数: READING（evaluate.py と同じ）
結果のない方法（途中で足した条件の vqe など）は「-」にする。合計は、結果のある条件だけを足すので、かっこ内に条件の数を付ける

数えるもの
- 混入: 相手だけが話した区間が「自分」として書き起こされた文字数と、そうなった区間の数
- 誤り率: 自分の発言を読み（ローマ字）で比べた誤り（自分だけの区間 near、同時に話した区間 both）
- 失われた割合: 誤りのうち、話したのに書き起こしに出なかった読みの割合。除きすぎると増える
"""
import glob, json, os, random, subprocess, sys
from evaluate import reading

folder = sys.argv[1]
# ours-before は 0952f06（マイクが 0 の間も覚えていた）、ours-e6b051a は、相手より小さい自分の声が消えていた版、ours-bab999e は、雑音除去マイクで長い発言が消えていた版
METHODS = ["clean", "mic", "ours", "ours-bab999e", "ours-e6b051a", "ours-before", "vqe", "clean-kanaria", "mic-kanaria", "ours-kanaria", "ours-bab999e-kanaria", "ours-e6b051a-kanaria"]


def lost(ref, hyp):
    """最も誤りの少ない並べ方のうち、抜けが最も少ないものの、抜けの数"""
    p = [(j, 0) for j in range(len(hyp) + 1)]
    for i, x in enumerate(ref, 1):
        c = [(i, i)]
        for j, y in enumerate(hyp, 1):
            c.append(min((p[j][0] + 1, p[j][1] + 1), (c[-1][0] + 1, c[-1][1]), (p[j - 1][0] + (x != y), p[j - 1][1])))
        p = c
    return p[-1][1]


def count(r):
    rows = [d for d in r["details"] if d["kind"] != "far"]
    out = dict(leak=r["leak"], leaked=r["leaked_events"], far=r["far_events"], near=r["near"], both=r["both"], near_lost=0, both_lost=0,
               missing=sum(not d["text"] for d in rows), spoken=len(rows))
    for d, a, b in zip(rows, reading([d["ref"] for d in rows]), reading([d["text"] for d in rows])):
        out[d["kind"] + "_lost"] += lost(a, b)
    return out


table = {}
for done in sorted(glob.glob(f"{folder}/*.done")):
    name = os.path.basename(done)[:-5]
    load = lambda m: next(iter(json.load(open(f"{folder}/{name}.{m}.json")).values()))
    table[name] = {m: count(load(m)) for m in METHODS if os.path.exists(f"{folder}/{name}.{m}.json")}

rate = lambda a, b: f"{100 * a / max(1, b):5.2f}"
def line(name, rs):
    s = lambda f: sum(f(r) for r in rs)
    return (f"| {name} | {s(lambda r: r['leak'])} | {s(lambda r: r['leaked'])}/{s(lambda r: r['far'])} | {rate(s(lambda r: r['near'][0]), s(lambda r: r['near'][1]))}"
            f" | {rate(s(lambda r: r['near_lost']), s(lambda r: r['near'][1]))} | {rate(s(lambda r: r['both'][0]), s(lambda r: r['both'][1]))}"
            f" | {rate(s(lambda r: r['both_lost']), s(lambda r: r['both'][1]))} | {s(lambda r: r['missing'])}/{s(lambda r: r['spoken'])} |")

head = "| | 混入の文字 | 混入した区間 | 自分だけ 誤り% | うち抜け% | 同時 誤り% | うち抜け% | 消えた発言 |\n|---|---|---|---|---|---|---|---|"
print(f"## 合計（{len(table)} 条件）\n\n{head}")
for m in METHODS:
    rows = [t[m] for t in table.values() if m in t]
    if rows: print(line(f"{m}（{len(rows)}）", rows))
common = [t for n, t in table.items() if n != "dictation"]
print(f"\n## 合計（前と同じ {len(common)} 条件。dictation を除く）\n\n{head}")
for m in METHODS:
    if all(m in t for t in common): print(line(m, [t[m] for t in common]))
for m in ["clean", "mic", "ours", "ours-before", "vqe"]:
    print(f"\n## {m}\n\n{head}")
    for name, t in table.items(): print(line(name, [t[m]]) if m in t else f"| {name} | - | - | - | - | - | - | - |")

# 条件を選び直したときの、clean との差の幅（95%）。本数の少なさによるばらつきの目安
rng, names = random.Random(0), [n for n, t in table.items() if "vqe" in t]
print("\n## clean との差（ポイント、かっこ内は条件を選び直したときの 95% の幅）\n")
for m in ["mic", "ours", "vqe"]:
    for kind in ["near", "both"]:
        def gap(ns):
            f = lambda k: 100 * sum(table[n][k][kind][0] for n in ns) / sum(table[n][k][kind][1] for n in ns)
            return f(m) - f("clean")
        tries = sorted(gap(rng.choices(names, k=len(names))) for _ in range(2000))
        print(f"- {m} {kind}: {gap(names):+.2f}（{tries[50]:+.2f}〜{tries[1949]:+.2f}）")
if len(sys.argv) > 2: json.dump(table, open(sys.argv[2], "w"), ensure_ascii=False, indent=1)
