"""会話の文（*.txt）と正解（../gold/*.json）から、評価の問題（../*.json）を作る。

2 つの音声を別々に書き起こすアプリの動きに合わせ、番号は「話し終わった順」に付ける。
短い相づちは相手の話の途中に重なることがあるので、番号の順と話し始めた順は一部で食い違う。
使い方: python3 build.py [--show 名前]
"""
import json, pathlib, random, re, sys

here = pathlib.Path(__file__).parent
out = here.parent
SPEAKER = {"M": "me", "T": "others", "R": "room"}

def build(path):
    lines = path.read_text().splitlines()
    kind, minutes = re.match(r"# kind: (\w+) / minutes: (\d+)", lines[0]).groups()
    rows = [(l[0], l[2:].strip()) for l in lines[1:] if l.strip()]
    rnd = random.Random(path.stem)
    now, said = 0.0, []
    for i, (who, text) in enumerate(rows):
        length = 0.4 + len(text) / 6.5
        start = now + rnd.uniform(0.1, 1.2)
        if i and len(text) <= 8 and who != rows[i - 1][0] and rnd.random() < 0.3 and len(rows[i - 1][1]) > 20:
            start = said[-1]["end"] - length - 0.6
        said.append({"speaker": SPEAKER[who], "start": start, "end": start + length, "text": text})
        now = max(now, start + length)
    scale = int(minutes) * 60 / now
    for u in said:
        u["start"], u["end"] = round(u["start"] * scale, 1), round(u["end"] * scale, 1)
    said.sort(key=lambda u: u["end"])
    return kind, [{"id": i, **u} for i, u in enumerate(said)]

show = sys.argv[2] if len(sys.argv) > 2 else None
for path in sorted(here.glob("*.txt")):
    kind, utterances = build(path)
    if show:
        if path.stem == show:
            for u in utterances: print(u["id"], {"me": "M", "others": "T", "room": "R"}[u["speaker"]], u["text"])
        continue
    gold = out / "gold" / path.name.replace(".txt", ".json")
    if not gold.exists():
        print("no gold", path.stem); continue
    g = json.loads(gold.read_text())
    ids = {u["id"] for u in utterances}
    for part in ("decisions", "actions", "openQuestions", "summary"):
        for item in g["gold"][part]:
            missing = set(item.get("sources") or []) - ids
            assert not missing, (path.stem, item["id"], missing)
    case = {"id": path.stem, "kind": kind, **{k: g[k] for k in ("title", "notes", "dictionary") if k in g}, "utterances": utterances, "gold": g["gold"]}
    (out / path.name.replace(".txt", ".json")).write_text(json.dumps(case, ensure_ascii=False, indent=1) + "\n")
    print(path.stem, kind, len(utterances), "utterances", sum(len(u["text"]) for u in utterances), "chars", round(utterances[-1]["end"] / 60, 1), "min")
