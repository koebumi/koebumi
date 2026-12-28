"""マイクの音声を書き起こし、相手の声の混ざり方と自分の声の誤りを数える。

使い方: evaluate.py <simulate.py の出力先> <音声のフォルダ> <結果の JSON> [--model haas-ja-v1.5] [--jobs 1]
<音声のフォルダ>/<組>-<条件>.wav を書き起こす。フォルダの名前を mic / clean / system にすると、simulate.py が作った音声をそのまま使う。
環境変数: KOEBUMI（実行ファイル）、READING（読みに直す道具）。モデルの場所は QWEN3_CACHE_DIR
"""
import argparse, json, os, subprocess, sys, unicodedata
from concurrent.futures import ThreadPoolExecutor


def reading(lines):
    out = subprocess.run([os.environ["READING"]], input="\n".join(x.replace("\n", " ") for x in lines) + "\n", capture_output=True, text=True).stdout.split("\n")
    return out[: len(lines)]


def letters(s):
    return "".join(c for c in unicodedata.normalize("NFKC", s) if unicodedata.category(c)[0] in "LN" or c == "ー")


def distance(a, b):
    p = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        c = [i]
        for j, y in enumerate(b, 1): c.append(min(p[j] + 1, c[-1] + 1, p[j - 1] + (x != y)))
        p = c
    return p[-1]


def transcribe(path, model):
    r = subprocess.run([os.environ["KOEBUMI"], "--transcribe-file", path, "--stt", "local" if model != "apple" else "apple", *(["--stt-model", model] if model != "apple" else []), "--lang", "ja-JP", "--json"],
                       capture_output=True, text=True)
    try: return json.loads(r.stdout.strip().split("\n")[-1])["sections"]
    except Exception: raise SystemExit(f"{path}: {r.stdout[-300:]} {r.stderr[-300:]}")


def score(events, sections):
    """区間を、重なりの長い出来事に付ける。1 つの区間が 2 つ以上の出来事にまたがったら、まとめて 1 つとして数える"""
    n = len(events)
    group = list(range(n))
    def root(i):
        while group[i] != i: i = group[i]
        return i
    texts = {i: [] for i in range(n)}
    stray = []
    for s in sections:
        over = [min(s["end"], e["end"] + 0.6) - max(s["start"], e["start"] - 0.1) for e in events]
        best = max(range(n), key=lambda i: over[i])
        if over[best] <= 0: stray.append(s["text"]); continue
        texts[best].append((s["start"], s["text"]))
        for i in range(n):
            if i != best and events[i]["kind"] != "far" and over[i] > 0.4: group[root(i)] = root(best)
    result = dict(leak=sum(len(letters(t)) for t in stray), leak_sections=len(stray), far_events=0, leaked_events=0,
                  near=[0, 0], both=[0, 0], details=[])
    members = {}
    for i in range(n): members.setdefault(root(i), []).append(i)
    for ids in members.values():
        kinds = {events[i]["kind"] for i in ids}
        text = "".join(t for _, t in sorted(x for i in ids for x in texts[i]))
        ref = "".join(events[i].get("near", "") for i in sorted(ids))
        if kinds == {"far"}:
            result["far_events"] += 1
            result["leak"] += len(letters(text)); result["leaked_events"] += bool(letters(text)); result["leak_sections"] += len(texts[ids[0]])
        kind = "far" if kinds == {"far"} else "near" if kinds == {"near"} else "both"
        result["details"].append(dict(kind=kind, start=events[ids[0]]["start"], ref=ref, text=text))
    rows = [d for d in result["details"] if d["kind"] != "far"]
    for d, r, h in zip(rows, reading([d["ref"] for d in rows]), reading([d["text"] for d in rows])):
        d["errors"], d["length"] = distance(r, h), len(r)
        result[d["kind"]][0] += d["errors"]; result[d["kind"]][1] += d["length"]
    return result


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("sim"); a.add_argument("audio"); a.add_argument("out")
    a.add_argument("--model", default="haas-ja-v1.5"); a.add_argument("--jobs", type=int, default=1)
    a.add_argument("--split", default="dev"); a.add_argument("--only", nargs="*")
    a = a.parse_args()
    names = [d for d in sorted(os.listdir(a.sim)) if d.startswith(a.split) and (not a.only or d.split("-", 1)[1] in a.only)]
    stem = a.audio if a.audio in ("mic", "clean", "system") else None
    def one(name):
        path = f"{a.sim}/{name}/{stem}.wav" if stem else f"{a.audio}/{name}.wav"
        sections = transcribe(path, a.model)
        return name.split("-", 1)[1], dict(score(json.load(open(f"{a.sim}/{name}/events.json"))["events"], sections), sections=sections)
    with ThreadPoolExecutor(a.jobs) as pool: results = dict(pool.map(one, names))
    json.dump(results, open(a.out, "w"), ensure_ascii=False, indent=1)
    rate = lambda x: 100 * x[0] / max(1, x[1])
    for name, r in results.items():
        print(f"{name:16s} leak {r['leak']:4d} chars in {r['leaked_events']:2d}/{r['far_events']:2d} | near {rate(r['near']):6.2f}% | both {rate(r['both']):6.2f}%")
