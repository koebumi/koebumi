"""話者の聞き分けを調べるための、作り物の会議の音。1 人ずつ順に話し、一部は前の人に重なる。
使い方: python3 make.py <bench/data> <作業フォルダ>
real-N: Common Voice の別々の録音を 1 人とみなし、静かな所で約 1.6 秒ずつに分けて何度も話させる（人ごとにマイクも違う）
say-N : macOS の読み上げの声。人ごとに 8 回話す
"""
import glob, json, random, subprocess, sys, wave
from pathlib import Path
import numpy as np
R = 16000; data, out = Path(sys.argv[1]), Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)
def read(p):
    w = wave.open(str(p)); assert (w.getframerate(), w.getnchannels(), w.getsampwidth()) == (R, 1, 2), p
    return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768
def level(x): return x * (0.06 / max(1e-6, float(np.sqrt(np.mean(x[np.abs(x) > 0.004] ** 2))) if (np.abs(x) > 0.004).any() else 1))
def parts(x, each=1.6):
    """前後の無音を除き、だいたい each 秒ごとに、いちばん静かな所で分ける"""
    on = np.flatnonzero(np.abs(x) > .01); x = x[on[0]:on[-1]]; k = max(1, round(len(x) / R / each)); n = R // 50; cuts = [0]
    for j in range(1, k):
        c = len(x) * j // k; at = range(c - R // 3, c + R // 3, n // 2); cuts.append(min(at, key=lambda a: float(np.mean(x[a:a + n] ** 2))) + n // 2)
    return [x[a:b] for a, b in zip(cuts, cuts[1:] + [len(x)])]
def meeting(name, people, r, overlap=0.0):
    """people: 人ごとの発言の並び"""
    turns = [(i, p) for i, ps in enumerate(people) for p in ps]; order = []
    left = {i: list(ps) for i, ps in enumerate(people)}; last = None
    while any(left.values()):
        c = [i for i in left if left[i] and i != last] or [i for i in left if left[i]]; last = r.choices(c, [len(left[i]) for i in c])[0]; order.append((last, left[last].pop(0)))
    at, truth, pieces = 0.5, [], []
    for i, p in order:
        s = max(0, at - (r.uniform(.3, .8) if r.random() < overlap else -r.uniform(.15, .9))); pieces.append((s, p)); truth.append([round(s, 2), round(s + len(p) / R, 2), i]); at = s + len(p) / R
    x = np.random.default_rng(0).normal(0, .0008, int((at + 1) * R)).astype(np.float32)
    for s, p in pieces: k = int(s * R); x[k:k + len(p)] += p
    w = wave.open(str(out / f"{name}.wav"), "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(R); w.writeframes((np.clip(x, -1, 1) * 32767).astype(np.int16).tobytes()); w.close()
    (out / f"{name}.json").write_text(json.dumps(dict(speakers=len(people), seconds=len(x) / R, truth=truth)))
    print(name, len(people), "人", len(truth), "発言", f"{len(x) / R:.0f} 秒")
voices = [parts(level(read(p))) for p in sorted(glob.glob(str(data / "common_voice*.wav")))]; voices = [v for v in voices if len(v) >= 3]
print("分けて使える人", len(voices), [len(v) for v in voices])
r = random.Random(7)
for n in (2, 3, 4, 6):
    for t in range(3): meeting(f"real-{n}-{t}", r.sample(voices, n), r, .15)
texts = json.loads((Path(__file__).parent / "texts.json").read_text())
# Grandma は say が途中で止まったので使わない
def speak(v, k, text):
    p = out / f"tts-{v}-{k}.wav"
    if not p.exists(): subprocess.run(["say", "-v", v if v == "Kyoko" else f"{v} (日本語（日本）)", "-o", str(p), "--file-format=WAVE", f"--data-format=LEI16@{R}", text], check=True)
    x = level(read(p)); on = np.flatnonzero(np.abs(x) > .01); return x[on[0]:on[-1]]
for n, who in ((2, ["Kyoko", "Rocko"]), (3, ["Kyoko", "Reed", "Sandy"]), (4, ["Kyoko", "Eddy", "Rocko", "Sandy"]), (5, ["Kyoko", "Eddy", "Reed", "Rocko", "Sandy"])):
    meeting(f"say-{n}", [[speak(v, k, texts[(i * 8 + k) % len(texts)]) for k in range(8)] for i, v in enumerate(who)], r, .15)
