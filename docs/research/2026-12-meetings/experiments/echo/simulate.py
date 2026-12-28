"""回り込みのある会議の録音を、計算で作る。

使い方: simulate.py <音声のフォルダ（manifest*.json がある所）> <出力先> <dev|test> [条件の名前...]
出力: <出力先>/<組>-<条件>/mic.wav（マイク）・system.wav（Mac で鳴った音）・clean.wav（回り込みだけを抜いたマイク）・events.json
"""
import hashlib, json, os, sys, wave
import numpy as np
from scipy.signal import butter, fftconvolve, lfilter, sosfilt, istft, stft

SR = 16000

# 条件。level は、マイクに届いた相手の声の、自分の声に対する大きさ（dB）。None は回り込みなし（ヘッドホン）
BASE = dict(level=-12, rt=0.3, delay=60, bend=0.15, noise=-62, near="jsut")
CONDITIONS = {
    "headphone":       dict(level=None),
    "headphone-noisy": dict(level=None, noise=-48, near="other"),
    "level-06":        dict(level=-6),
    "level-12":        dict(),
    "level-18":        dict(level=-18),
    "level-30":        dict(level=-30),
    "reverb-0.6":      dict(rt=0.6, delay=120),
    "delay-20":        dict(delay=20),
    "delay-300":       dict(delay=300),
    "delay-jump":      dict(delay=60, jump=80),
    "drift-50ppm":     dict(drift=50),
    "other-voices":    dict(near="other"),
    "noise-48":        dict(noise=-48),
    "auto-gain":       dict(agc=True),
    "tight":           dict(tight=True),
    "unplug":          dict(unplug=True),
    "combined":        dict(level=-8, rt=0.5, delay=150, drift=50, agc=True, noise=-52, bend=0.3),
    # 録音の作りで起きること: 2 つの音の位置が最大 40 ミリ秒ずれる。装置の時計のずれを直すときに、片方だけが約 20 ミリ秒飛ぶ
    "early":           dict(delay=-20),
    # 会議中に音声入力を使うと、その間のマイクは 0 で埋まる
    "dictation":       dict(mute=True),
    "clock-fix":       dict(drift=100, skip=60),
    # 本物で外れそうな条件
    "bend-strong":     dict(level=-8, bend=1.0),
    "mic-denoise":     dict(level=-10, denoise=True),
    "moving":          dict(moving=True),
}


def load(path):
    with wave.open(path) as w:
        assert w.getframerate() == SR and w.getnchannels() == 1 and w.getsampwidth() == 2
        return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float64) / 32768


def save(path, x):
    with wave.open(path, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes((np.clip(x, -1, 1) * 32767).astype(np.int16).tobytes())


def active_rms(x):
    f = x[: len(x) // 320 * 320].reshape(-1, 320)
    p = (f ** 2).mean(1)
    return np.sqrt(p[p > p.max() * 10 ** -3.5].mean())


def trimmed(x):
    """前後の無音を除く。時刻を、声のある範囲で決めるため"""
    p = np.convolve(x ** 2, np.ones(320) / 320, "same")
    on = np.flatnonzero(p > p.max() * 1e-4)
    a, b = max(0, on[0] - 800), min(len(x), on[-1] + 1600)
    return x[a:b]


def room(rng, rt, drr):
    """部屋の響き。直接の音、壁からの早い反射、指数で小さくなる残響"""
    n = int(SR * rt * 1.1)
    t = np.arange(n) / SR
    tail = rng.standard_normal(n) * 10 ** (-3 * t / rt)
    tail[: int(0.002 * SR)] = 0
    for _ in range(6):
        i = int(rng.uniform(0.002, 0.03) * SR)
        tail[i] += rng.choice([-1, 1]) * rng.uniform(1, 3) * 10 ** (-3 * i / SR / rt)
    tail *= 10 ** (-drr / 20) / np.sqrt((tail ** 2).sum())
    tail[0] = 1
    return tail


def speaker(x, bend):
    """小さいスピーカー。低い音が出ず、大きい音がつぶれる（bend が大きいほど強く）"""
    x = sosfilt(butter(2, [250, 7000], "band", fs=SR, output="sos"), x)
    if bend:
        drive = bend / active_rms(x)
        y = np.tanh(x * drive + 0.15 * bend) - np.tanh(0.15 * bend)
        # つぶしたときに出る割れた音（奇数次）と、振動板の片寄り（偶数次）
        x = y / drive + 0.1 * bend * x * np.abs(x) / active_rms(x)
        x = x - x.mean()
    return x


def drifted(x, ppm):
    n = len(x)
    return np.interp(np.arange(n) * (1 + ppm * 1e-6), np.arange(n), x)


def auto_gain(x):
    """マイク側の自動音量調整。ゆっくり動く音量（-12〜+12 dB）"""
    f = 160
    frames = np.sqrt((x[: len(x) // f * f].reshape(-1, f) ** 2).mean(1))
    level, gains, g = 0.02, [], 1.0
    for r in frames:
        level += (r - level) * (0.05 if r > level else 0.002)
        want = np.clip(0.06 / max(level, 1e-4), 0.25, 4)
        g += (want - g) * 0.01
        gains.append(g)
    curve = np.interp(np.arange(len(x)), np.arange(len(gains)) * f + f / 2, gains)
    return curve


def denoise_gain(x):
    """マイク側の雑音除去。帯域ごとに、雑音との差で音を絞る"""
    _, _, s = stft(x, SR, nperseg=512, noverlap=384)
    p = np.abs(s) ** 2
    floor = np.percentile(p, 15, axis=1, keepdims=True) * 2.5
    g = np.clip(1 - floor / np.maximum(p, 1e-12), 0.05, 1)
    for i in range(1, g.shape[1]):
        g[:, i] = np.maximum(g[:, i], g[:, i - 1] * 0.75)
    return g


def apply_gain(x, g):
    _, _, s = stft(x, SR, nperseg=512, noverlap=384)
    _, y = istft(s * g, SR, nperseg=512, noverlap=384)
    return np.pad(y, (0, max(0, len(x) - len(y))))[: len(x)]


def corpus(data, split):
    items = []
    for name in ["manifest.json", "manifest-jsut.json", "manifest-say.json"]:
        for u in json.load(open(os.path.join(data, name))):
            kind = "jsut" if u["id"].startswith("jsut") else "other"
            items.append(dict(id=u["id"], kind=kind, ref=u["ref"], path=os.path.join(data, os.path.basename(u["wav"]))))
    # 種類ごとに 1 本おきに分ける。dev はしきい値を決めるとき、test は最後に測るときだけ使う
    out = {"jsut": [], "other": []}
    for kind in out:
        rows = sorted([u for u in items if u["kind"] == kind], key=lambda u: u["id"])
        out[kind] = rows[0::2] if split == "dev" else rows[1::2]
    return out


def build(data, out, split, name, count):
    c = {**BASE, **CONDITIONS[name]}
    rng = np.random.default_rng(int(hashlib.sha256(f"{split}-{name}".encode()).hexdigest()[:8], 16))
    voices = corpus(data, split)
    near_kind, far_kind = c["near"], "other" if c["near"] == "jsut" else "jsut"
    near = [voices[near_kind][i] for i in rng.permutation(len(voices[near_kind]))]
    far = [voices[far_kind][i] for i in rng.permutation(len(voices[far_kind]))]
    kinds = ["far", "near", "both"] * count
    rng.shuffle(kinds)
    # 先に相手だけが話すと、除き方を覚える時間がある。逆もあるので、並びは混ぜたままにする
    place, events, near_parts, far_parts = SR * 1, [], [], []

    def voice(pool, spread):
        u = pool.pop(0); pool.append(u)
        x = trimmed(load(u["path"]))
        return u, x / active_rms(x) * 10 ** (rng.uniform(-spread, spread) / 20)

    for kind in kinds:
        start = place
        ends = [place]
        event = dict(kind=kind)
        if kind != "far":
            u, x = voice(near, 3)
            at = place + (int(rng.uniform(0, 1.2) * SR) if kind == "both" else 0)
            near_parts.append((at, x)); ends.append(at + len(x))
            event.update(near=u["ref"], near_id=u["id"], near_start=at / SR, near_end=(at + len(x)) / SR)
        if kind != "near":
            until = ends[-1] if kind == "both" else place + int(4 * SR)
            at, refs = place, []
            while at < until:
                u, x = voice(far, 3)
                far_parts.append((at, x)); refs.append(u["ref"])
                at += len(x) + int(0.3 * SR)
            ends.append(at)
            event.update(far=refs)
        place = max(ends)
        event.update(start=start / SR, end=place / SR)
        events.append(event)
        place += int(rng.uniform(0.2, 0.7) * SR) if c.get("tight") else int(rng.uniform(2.6, 3.2) * SR)
    total = place + SR

    def lay(parts):
        y = np.zeros(total)
        for at, x in parts: y[at: at + len(x)] += x[: max(0, total - at)]
        return y

    near_x = fftconvolve(lay(near_parts), room(rng, 0.25, 8))[:total] * 10 ** (-26 / 20)
    system = lay(far_parts) * 10 ** (-24 / 20)
    echo = np.zeros(total)
    if c["level"] is not None:
        source = speaker(system, c["bend"])
        def path(delay, h):
            y = fftconvolve(source, h)[:total]
            d = int(delay / 1000 * SR)
            return np.concatenate([np.zeros(d), y])[:total] if d >= 0 else np.concatenate([y[-d:], np.zeros(-d)])
        h = room(rng, c["rt"], 3)
        echo = path(c["delay"], h)
        if c.get("jump"):
            half = total // 2
            echo[half:] = path(c["delay"] + c["jump"], h)[half:]
        if c.get("moving"):
            # 人や Mac が動いて、響き方が 4 秒ごとに別のものへ移っていく
            y, step = np.zeros(total), 4 * SR
            paths = [path(c["delay"], room(rng, c["rt"], 3)) for _ in range(5)]
            w = np.arange(total) / step
            for k, p in enumerate(paths):
                phase = (w - k) % len(paths)
                y += p * np.clip(1 - np.minimum(phase, len(paths) - phase), 0, 1)
            echo = y
        if c.get("skip"):
            # 100 ppm なら 200 秒で 20 ミリ秒たまる。飛びを何度も起こすために、60 秒ごとに 20 ミリ秒ずつ、行ったり来たりさせる
            at = np.arange(total) + np.arange(total) * c["drift"] * 1e-6 - np.floor(np.arange(total) / (c["skip"] * SR)) % 2 * 0.02 * SR
            echo = np.interp(at, np.arange(total), echo)
        elif c.get("drift"): echo = drifted(echo, c["drift"])
        echo *= 10 ** ((-26 + c["level"]) / 20) / active_rms(echo)
        if c.get("unplug"): echo[total // 2:] = 0
    b = 0.7
    noise = lfilter([1 - b], [1, -b], rng.standard_normal(total)); noise *= 10 ** (c["noise"] / 20) / noise.std()
    clean, mic = near_x + noise, near_x + noise + echo
    if c.get("agc"):
        clean, mic = clean * auto_gain(clean), mic * auto_gain(mic)
    if c.get("denoise"):
        clean, mic = apply_gain(clean, denoise_gain(clean)), apply_gain(mic, denoise_gain(mic))
    if c.get("mute"):
        # 相手だけが話している間に 1 つおきに、始まって 1 秒から 2 秒か 5 秒（相手が話し終わる 1 秒前まで）
        for k, e in enumerate([e for e in events if e["kind"] == "far"][::2]):
            a = int((e["start"] + 1) * SR)
            z = max(a, min(a + [2, 5][k % 2] * SR, int((e["end"] - 1) * SR)))
            mic[a:z] = 0; clean[a:z] = 0
    folder = os.path.join(out, f"{split}-{name}"); os.makedirs(folder, exist_ok=True)
    save(f"{folder}/mic.wav", mic); save(f"{folder}/system.wav", system); save(f"{folder}/clean.wav", clean)
    json.dump(dict(condition=c, split=split, seconds=total / SR, events=events), open(f"{folder}/events.json", "w"), ensure_ascii=False, indent=1)
    print(folder, round(total / SR), "s")


if __name__ == "__main__":
    data, out, split = sys.argv[1:4]
    for name in sys.argv[4:] or CONDITIONS:
        build(data, out, split, name, 10 if split == "dev" else 14)
