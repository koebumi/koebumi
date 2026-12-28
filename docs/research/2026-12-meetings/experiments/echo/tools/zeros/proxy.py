"""書き起こさずに、漏れと自分の声の残り方を見積もる（しきい値を選ぶとき用）。使い方: proxy.py <simulate.py の出力先> <組> <除いた結果のフォルダ>...
漏れ: 相手だけの区間で、回り込みなしの録音（clean）の雑音より 8 dB 大きい 100 ミリ秒の数を秒にしたもの。残り: 自分の声のある 40 ミリ秒のうち、clean の波形が半分より大きく入っている割合"""
import json, os, sys
import numpy as np
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.."))
from simulate import SR, load
sim, split = sys.argv[1:3]
def one(path, folder):
    out, clean = load(path), load(folder + "/clean.wav"); ev = json.load(open(folder + "/events.json"))["events"]; leak = 0; kept = []
    frames = lambda x, n: (x[: len(x) // n * n].reshape(-1, n) ** 2).mean(1)
    floor = np.percentile(frames(clean, 1600), 10) + 1e-9
    for e in ev:
        if e["kind"] == "far":
            a, z = int((e["start"] + 0.3) * SR), int((e["end"] + 0.3) * SR); p = frames(out[a:z], 1600); q = frames(clean[a:z], 1600)
            leak += int((p > np.maximum(floor, q) * 6.3).sum())
        else:
            a, z = int(e["near_start"] * SR), int(e["near_end"] * SR); n = (z - a) // 640 * 640
            c, o = clean[a:a + n].reshape(-1, 640), out[a:a + n].reshape(-1, 640); p = (c * c).sum(1); on = p > max(p.max() * 0.01, floor * 640 * 10)
            kept.append(float((((c * o).sum(1) / np.maximum(p, 1e-9))[on] > 0.5).mean()) if on.any() else 1)
    return leak / 10, kept
names = sorted(d for d in os.listdir(sim) if d.startswith(split + "-"))
for ours in sys.argv[3:]:
    with ThreadPoolExecutor(6) as pool: rows = list(pool.map(lambda n: one(f"{ours}/{n}.wav", f"{sim}/{n}"), names))
    k = sorted(x for r in rows for x in r[1])
    print(f"{os.path.basename(ours):12} 漏れ {sum(r[0] for r in rows):6.1f} 秒  自分の声: 最小 {k[0]:.0%} 1%点 {k[len(k) // 100]:.0%} 平均 {np.mean(k):.2%} 半分未満 {sum(x < 0.5 for x in k)}/{len(k)}  ", " ".join(f"{n[len(split) + 1:]}={r[0]:.1f}" for n, r in zip(names, rows) if r[0] >= 0.5))
