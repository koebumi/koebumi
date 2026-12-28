"""除いた後の音を書き起こし、発言ごとに文に残ったかを数える。使い方: recall.py <WAV のフォルダ>... （examples の 8 文。読みで 7 割以上合えば残ったとみなす）"""
import collections, glob, json, os, re, sys
import os as _o; sys.path.insert(0, _o.path.join(_o.path.dirname(_o.path.abspath(__file__)), "../.."))
from evaluate import distance, reading, transcribe
TEXTS = ["はい。", "はい、金曜日で大丈夫です。", "いえ。", "資料は私が作ります。", "わかりました。", "今週中に更新しません。", "来週の木曜日でお願いします。", "ありがとうございました。"]
refs = [re.sub(r"\W", "", r) for r in reading(TEXTS)]
def inside(a, b):
    """a が b のどこかに入っているときの、最も少ない違い"""
    p = [0] * (len(b) + 1)
    for i, x in enumerate(a, 1):
        c = [i]
        for j, y in enumerate(b, 1): c.append(min(p[j] + 1, c[-1] + 1, p[j - 1] + (x != y)))
        p = c
    return min(p)
for folder in sys.argv[1:]:
    total = collections.defaultdict(lambda: [0, 0])
    for f in sorted(glob.glob(folder + "/*.wav")):
        name = os.path.basename(f); kind = name.split("_")[0]; key = kind + " " + " ".join(re.findall(r"(?:every|zero)=\d+|random", name)) if kind == "chop" else kind
        hyp = re.sub(r"\W", "", reading([" ".join(s["text"] for s in transcribe(f, "haas-ja-v1.5"))])[0])
        only = [int(name.split("text=")[1][:-4])] if kind in ("after", "start") else [1, 3, 4, 5, 6, 7]  # 短い「はい」「いえ」は、ほかの文の中にも出るので、1 発言の録音でだけ数える
        for t in only: total[key][0] += inside(refs[t], hyp) <= 0.3 * len(refs[t]); total[key][1] += 1
    print(os.path.basename(folder), "  ".join(f"{k}: {a}/{b}" for k, (a, b) in total.items()), flush=True)
