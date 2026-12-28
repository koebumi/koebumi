"""録音中に出た文の速さと正しさ。使い方: score.py <data> <out/*.jsonl...>
1 文ごとに、話し始めから最初の字（その文の字が 2 つ以上合う）まで、話し終わりから 7 割・ほぼ全部（その文の中で合った字の最大の 95%）が出るまで、
話し終わりの 1 秒後に画面にある字の誤り（正解の文に対する、足りない字と違う字の割合）を測る。区切れてから出る文（final）も同じ数え方で測る"""
import json, sys, unicodedata, statistics as st, difflib
from pathlib import Path
def norm(s): return "".join(c for c in unicodedata.normalize("NFKC", s).lower() if c.isalnum())
def hit(ref, text):
    """ref の字のうち、text の中に順に現れる塊（2 字以上）の数"""
    return sum(b.size for b in difflib.SequenceMatcher(None, ref, text, autojunk=False).get_matching_blocks() if b.size >= 2)
data = Path(sys.argv[1]); truth = [json.load(open(data / f"{n}.json")) for n in ("others", "me")]
def q(v, p): v = sorted(v); return v[min(len(v) - 1, int(p * len(v)))] if v else float("nan")
for path in sys.argv[2:]:
    ev = [json.loads(l) for l in open(path)]; end = ev[-1]; print("==", Path(path).stem, "プロセスの CPU", round(end["cpu"], 1), "秒 / 75 秒")
    took = [e["took"] for e in ev if e["kind"] == "final"]; print("   確定の認識 1 回", f"中央 {st.median(took):.2f} 最大 {max(took):.2f} 秒、待ちを含む区切りから文まで 中央 {st.median(e['t']-e['cut'] for e in ev if e['kind']=='final'):.2f} 最大 {max(e['t']-e['cut'] for e in ev if e['kind']=='final'):.2f}")
    for kind in ("draft", "final"):
        for i, name in ((0, "相手（続けて話す）"), (1, "自分（間がある）")):
            es = [e for e in ev if e["kind"] == kind and e["track"] == i]
            if not es: continue
            first, most, full, wrong, never = [], [], [], [], 0
            for u in truth[i]:
                ref = norm(u["text"]); seen, shown, acc = [], "", ""
                for e in es:
                    acc = acc + e["text"] if kind == "final" else e["text"]
                    # この文の近くだけを見る
                    seen.append((e["t"], hit(ref, norm(acc)[-(len(ref) * 2 + 60):])))
                seen = [(t, h) for t, h in seen if t >= u["start"]]; best = max((h for t, h in seen if t < u["end"] + 30), default=0)
                if best < 0.5 * len(ref): never += 1; continue
                at = lambda n: next(t for t, h in seen if h >= n)
                first.append(at(2) - u["start"]); most.append(at(.7 * best) - u["end"]); full.append(at(.95 * best) - u["end"])
                late = [h for t, h in seen if t <= u["end"] + 1]; wrong.append(1 - (late[-1] if late else 0) / len(ref))
            f = lambda v: f"中央 {q(v,.5):5.2f} 9割 {q(v,.9):5.2f}"
            print(f"   {'仮' if kind=='draft' else '確定'} {name}: 始めの字 {f(first)} | 7 割 {f(most)} | ほぼ全部 {f(full)} | 終わり1秒後に足りない字 {100*st.mean(wrong):.0f}% | 出ない文 {never}/{len(truth[i])}")
    busy = [e["t"] for e in ev if e["kind"] == "busy"]
    if busy: print("   仮の認識の回数", len(busy))
