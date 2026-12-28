"""マイクに 0 が多い録音を作るための部品（相手の声、回り込み、自分の短い発言）を書き出す。混ぜるのは main.swift。

使い方: stems.py <音声のフォルダ> <作業用のフォルダ>
声は macOS の say でファイルに書く（鳴らさない）のと、JSUT。形は float32、16 kHz モノラル。大きさは声のある所で 0 dB にそろえる
"""
import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.."))
import numpy as np
from scipy.signal import fftconvolve
from examples import say
from simulate import SR, active_rms, corpus, load, room, speaker, trimmed

data, work = sys.argv[1:3]
os.makedirs(work + "/say", exist_ok=True); os.makedirs(work + "/stems", exist_ok=True)
write = lambda name, x: np.asarray(x, np.float32).tofile(f"{work}/stems/{name}.f32")
TEXTS = ["はい。", "はい、金曜日で大丈夫です。", "いえ。", "資料は私が作ります。", "わかりました。", "今週中に更新しません。", "来週の木曜日でお願いします。", "ありがとうございました。"]
rng = np.random.default_rng(7)
for v, name in enumerate(["Reed", "Kyoko", "Sandy"]):
    h = room(rng, 0.25, 8)
    for t, text in enumerate(TEXTS):
        x = say(work + "/say", name, text)
        x = fftconvolve(np.pad(x, (0, int(0.15 * SR))), h)[: len(x) + int(0.15 * SR)]
        write(f"near-{v}-{t}", x / active_rms(x))
# 相手は切れ目を 0.3 秒だけ空けて、70 秒話し続ける。1 組目は JSUT、2 組目は say とほかの話者
voices = corpus(data, "dev")
for f, pool in enumerate([voices["jsut"], voices["other"]]):
    parts, n = [np.zeros(SR // 2)], 0
    for i in rng.permutation(len(pool)):
        x = trimmed(load(pool[i]["path"])); parts += [x / active_rms(x), np.zeros(int(0.3 * SR))]; n += len(parts[-2]) + len(parts[-1])
        if n > 71 * SR: break
    s = np.concatenate(parts)[: 70 * SR]
    write(f"far-{f}", s)
    e = np.concatenate([np.zeros(960), fftconvolve(speaker(s * 10 ** (-24 / 20), 0.15), room(rng, 0.3, 3))])[: len(s)]
    write(f"echo-{f}", e / active_rms(e))
