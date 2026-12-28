"""相手の話と同じ言葉で返した短い発言の録音を作る。文の比較だけでは、回り込みと見分けられない例。

使い方: examples.py <作業用のフォルダ> <出力先> <組の名前>
声は macOS の say でファイルに書く（鳴らさない）。出力の形は simulate.py と同じ。reply は、自分の声が 0.4 秒遅れて相手側から返ってくる場合
"""
import json, os, subprocess, sys
import numpy as np
from simulate import SR, active_rms, load, room, save, speaker, trimmed
from scipy.signal import fftconvolve

# 自分の発言と、重なった相手の発言
PAIRS = [
    ("わかりました。", "ここまでわかりましたでしょうか。では次に、費用の話に移ります。"),
    ("資料は私が作ります。", "資料は私が作りますか、それとも佐藤さんが作りますか。"),
    ("500万円でお願いします。", "では300万円でお願いします。支払いは来月の末になります。"),
    ("今週中に更新しません。", "今週中に更新します。終わったら連絡します。"),
    ("来週の木曜日でお願いします。", "来週の金曜日でお願いします。時間は午後三時です。"),
    ("ありがとうございました。", "本日はありがとうございました。また来週お願いします。"),
]
VOICES = [("Reed", "Kyoko"), ("Kyoko", "Eddy"), ("Sandy", "Flo")]
# 回り込みの大きさ（自分の声に対する dB）。None はイヤホン。正の値は、自分の声より回り込みのほうが大きい
LEVELS = {"none": None, "m30": -30, "m12": -12, "m06": -6, "p00": 0, "p06": 6}


def say(folder, voice, text):
    path = f"{folder}/{voice}-{abs(hash_of(text))}.wav"
    if not os.path.exists(path):
        name = voice if voice == "Kyoko" else f"{voice} (日本語（日本）)"
        subprocess.run(["say", "-v", name, "-o", path, "--data-format=LEI16@16000", text], check=True)
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", path, path + ".tmp"], check=True)
        # say が書く余分なチャンクを読み飛ばす
        d = open(path + ".tmp", "rb").read(); os.remove(path + ".tmp")
        at = d.index(b"data") + 8
        save(path, np.frombuffer(d[at: at + (len(d) - at) // 2 * 2], np.int16) / 32768)
    x = trimmed(load(path))
    return x / active_rms(x)


def hash_of(text):
    import hashlib
    return int(hashlib.sha256(text.encode()).hexdigest()[:8], 16)


if __name__ == "__main__":
    work, out, split = sys.argv[1:4]
    os.makedirs(work, exist_ok=True)
    for v, (mine, other) in enumerate(VOICES):
        for level, db in LEVELS.items():
            for reply in [False, True]:
                rng = np.random.default_rng(v * 1000 + (500 if db is None else db + 100) * 2 + reply)
                near, far, events, place = np.zeros(SR * 90), np.zeros(SR * 90), [], SR
                for text, theirs in PAIRS:
                    x, y = say(work, mine, text), say(work, other, theirs)
                    at = place + int(rng.uniform(0.1, 0.6) * SR)
                    near[at: at + len(x)] += x
                    if reply:
                        back = at + int(0.4 * SR)
                        far[back: back + len(x)] += x * 0.7
                        end = back + len(x)
                    else:
                        far[place: place + len(y)] += y
                        end = max(at + len(x), place + len(y))
                    events.append(dict(kind="both", near=text, far=[text if reply else theirs], near_start=at / SR, near_end=(at + len(x)) / SR, start=place / SR, end=end / SR))
                    place = end + int(2.5 * SR)
                total = place + SR
                near, far = near[:total], far[:total]
                clean = fftconvolve(near, room(rng, 0.25, 8))[:total] * 10 ** (-26 / 20) + rng.standard_normal(total) * 10 ** (-62 / 20)
                system, mic = far * 10 ** (-24 / 20), clean.copy()
                if db is not None:
                    echo = np.concatenate([np.zeros(960), fftconvolve(speaker(system, 0.15), room(rng, 0.3, 3))])[:total]
                    mic += echo / active_rms(echo) * 10 ** ((-26 + db) / 20)
                folder = f"{out}/{split}-{mine.lower()}-{level}{'-reply' if reply else ''}"
                os.makedirs(folder, exist_ok=True)
                save(f"{folder}/mic.wav", mic); save(f"{folder}/clean.wav", clean); save(f"{folder}/system.wav", system)
                json.dump(dict(split=split, seconds=total / SR, events=events), open(f"{folder}/events.json", "w"), ensure_ascii=False, indent=1)
