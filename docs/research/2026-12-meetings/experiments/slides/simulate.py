"""画面共有のスライドの切り替わりを、画像の比較だけで見つけられるかの小さな実験。
会議のウインドウを 1 秒に 2 回撮ったことにして、合成した共有画面で調べる（本物の会議アプリの画面ではない）。
使い方: python3 simulate.py [種の数] [違うとみなすマスの割合] [止まったとみなす回数]
"""
import io, random, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFont

W, H, FPS = 1280, 720, 2
FONT = "/System/Library/Fonts/ヒラギノ角ゴシック W4.ttc"
font = {s: ImageFont.truetype(FONT, s) for s in (24, 30, 46)}
WORDS = "売上 前年 比較 目標 来期 顧客 課題 対応 予算 人員 計画 開発 公開 検証 結果 平均 増加 減少 地域 店舗 広告 費用 契約 更新 期限 担当 確認 資料 提案 導入".split()

def slide(r, dark=False):
    """同じひな形の 1 枚。題名と箇条書きと棒グラフの値だけが違う"""
    return dict(title="".join(r.sample(WORDS, 3)), lines=["・" + "の".join(r.sample(WORDS, 4)) for _ in range(r.randint(3, 6))],
                bars=[r.uniform(.2, 1) for _ in range(5)] if r.random() < .5 else None, dark=dark)

def draw(s, shown=None):
    bg, fg = ((24, 26, 32), (235, 235, 235)) if s["dark"] else ((255, 255, 255), (30, 30, 30))
    im = Image.new("RGB", (W, H), bg); d = ImageDraw.Draw(im)
    d.rectangle([0, 0, W, 14], fill=(40, 90, 200)); d.text((70, 60), s["title"], font=font[46], fill=fg)
    for i, l in enumerate(s["lines"][:shown]): d.text((80, 170 + i * 62), l, font=font[30], fill=fg)
    if s["bars"]:
        for i, b in enumerate(s["bars"]): d.rectangle([760 + i * 80, 620 - 380 * b, 815 + i * 80, 620], fill=(40, 90, 200))
    return im

def frames(kind, r, nr):
    """(画像, 正解の画面の番号) を順に返す。番号が変わったら、新しい 1 枚を撮ってほしい"""
    deck = [slide(r, kind == "dark") for _ in range(8)]; out = []; shot = 0
    def hold(im, n, seconds, extra=None):
        for k in range(int(seconds * FPS)): out.append((extra(im.copy(), k) if extra else im, n, k))
    def cursor(im, k):
        x, y = 300 + 90 * (k % 7), 200 + 60 * (k % 5); ImageDraw.Draw(im).polygon([(x, y), (x, y + 26), (x + 18, y + 18)], fill=(0, 0, 0), outline=(255, 255, 255)); return im
    def camera(im, k):
        im.paste(Image.fromarray(np.clip(nr.normal(110 + 25 * np.sin(k), 28, (135, 240, 3)), 0, 255).astype("uint8")), (W - 250, 10)); return im
    def video(im, k):
        im.paste(Image.fromarray(np.clip(nr.normal(120, 60, (45, 80, 3)), 0, 255).astype("uint8")).resize((640, 360)), (320, 230)); return im
    if kind == "build":          # 箇条書きが 1 行ずつ増える。増えるたびに 1 枚と数える（まとめるかは別の話）
        for s in deck[:4]:
            for m in range(1, len(s["lines"]) + 1): hold(draw(s, m), shot, r.uniform(3, 7)); shot += 1
    elif kind == "small":        # 数字 1 つだけが変わる
        s = deck[0]
        for v in range(8):
            im = draw(s); ImageDraw.Draw(im).text((80, 600), f"合計 {1200 + v * 37} 万円", font=font[30], fill=(30, 30, 30)); hold(im, shot, r.uniform(4, 9)); shot += 1
    elif kind == "scroll":       # 長い文書を少しずつ送る。止まったところだけ撮りたい
        page = Image.new("RGB", (W, H * 5), (255, 255, 255)); d = ImageDraw.Draw(page)
        for i in range(70): d.text((80, 30 + i * 50), "の".join(r.sample(WORDS, 6)), font=font[24], fill=(30, 30, 30))
        y = 0
        for _ in range(6):
            hold(page.crop((0, y, W, y + H)), shot, r.uniform(4, 8)); shot += 1
            for _ in range(4): y += 130; out.append((page.crop((0, y, W, y + H)), None, 0))
    else:
        extra = dict(cursor=cursor, camera=camera, video=video).get(kind)
        for s in deck: hold(draw(s), shot, r.uniform(4, 14), extra); shot += 1
        if kind == "back":       # 前の 1 枚に戻る。撮り直してほしくない
            hold(draw(deck[2]), 2, 6); hold(draw(deck[3]), 3, 6)
    return out

def stream(im, k, kind):
    """会議の映像の圧縮。切り替わった直後の 1 秒は粗い"""
    q = 12 if k == 0 else 25 if k == 1 else 60
    if k <= 1: im = im.resize((W // 3, H // 3)).resize((W, H))
    b = io.BytesIO(); im.save(b, "JPEG", quality=q); return Image.open(b).convert("RGB")

GX, GY = 64, 36
# 最初に試した形は False と 0.8（results/share-*.tsv）
MEDIAN, KEEP = True, 0.92
def small(im): return np.asarray(im.convert("L").resize((GX * 4, GY * 4), Image.BOX), dtype=np.float32)
def changed(a, b, level=9.0):
    """64×36 のマスのうち、明るさの違う点があるマスの割合"""
    d = np.abs(a - b).reshape(GY, 4, GX, 4).max(axis=(1, 3)); return d > level

def detect(shots, share=0.004, still=2):
    """直近 3 枚の中央値（動くカーソルが消える）が still 回続けて同じで、保存したどの画面とも違うときに保存する。
    いつも動いている所（カメラ・動画）は比べない"""
    saved, taken, prev, calm, last = [], [], None, 0, []; busy = np.zeros((GY, GX), np.float32)
    for i, im in enumerate(shots):
        last = (last + [small(im)])[-3:]; g = np.median(last, axis=0) if MEDIAN else last[-1]
        if prev is not None:
            c = changed(g, prev); busy = busy * KEEP + c * (1 - KEEP); fixed = busy < .45
            calm = calm + 1 if (c & fixed).mean() < share else 0
            if calm >= still and not any((changed(g, s) & fixed).mean() < share for s in saved): saved.append(g); taken.append(i)
        prev = g
    return taken

if __name__ == "__main__":
    seeds = int(sys.argv[1]) if len(sys.argv) > 1 else 5
    share, still = float(sys.argv[2]) if len(sys.argv) > 2 else 0.004, int(sys.argv[3]) if len(sys.argv) > 3 else 2
    print("種類\t正解の枚数\t撮れた\t見落とし\t余分\t遅れ（秒、中央値/最大）")
    for kind in ["plain", "dark", "cursor", "camera", "back", "scroll", "build", "small", "video"]:
        want = got = extra = 0; late = []
        for seed in range(seeds):
            r = random.Random(seed); f = frames(kind, r, np.random.default_rng(seed)); starts = {}
            for i, (_, n, _) in enumerate(f):
                if n is not None: starts.setdefault(n, i)
            seen = set()
            for i in detect([stream(im, k if n is not None else 1, kind) for im, n, k in f], share, still):
                n = f[i][1]
                if n is None or n in seen: extra += 1
                else: seen.add(n); late.append((i - starts[n]) / FPS)
            want += len(starts); got += len(seen)
        print(f"{kind}\t{want}\t{got}\t{want - got}\t{extra}\t{np.median(late) if late else '-'} / {max(late) if late else '-'}", flush=True)
