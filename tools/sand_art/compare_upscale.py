"""AI 확대 전/후 비교: 잘라낸 원본 | 모래(확대 없이) | 모래(AI 확대 후)"""
import json, os, sys, time
import numpy as np
from PIL import Image, ImageDraw, ImageFont
sys.stdout.reconfigure(encoding='utf-8')
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_levels as b

L = json.load(open(b.OUT_JSON, encoding='utf-8'))
cands = b.expand_crops(json.load(open(b.candidates_path('ko'), encoding='utf-8')))

def match(lv):
    best = None
    b.USE_UPSCALE = False
    for d in cands:
        if d['source'] != lv['source']:
            continue
        im = b.load_image(d)
        r = abs(im.width / im.height - lv['w'] / lv['h'])
        if best is None or r < best[0]:
            best = (r, d, im)
    return best[1], best[2]

def sand(r):
    pal = [tuple(int(c[j:j + 2], 16) for j in (0, 2, 4)) for c in r['palette']]
    arr = np.array([pal[ord(ch) - 48] for ch in r['data']], dtype=np.uint8).reshape(r['h'], r['w'], 3)
    return Image.fromarray(arr)

def fit(im, bw, bh, res):
    s = min(bw / im.width, bh / im.height)
    return im.resize((int(im.width * s), int(im.height * s)), res)

levels = [int(x) for x in sys.argv[1:]]
font = ImageFont.truetype('C:/Windows/Fonts/malgun.ttf', 16)
bw, bh = 300, 300
rows = []
for lvno in levels:
    lv = L[lvno - 1]
    d, small = match(lv)
    b.USE_UPSCALE = False
    r0 = b.convert(d, lvno)
    b.USE_UPSCALE = True
    t = time.time()
    up = b.load_image(d)
    r1 = b.convert(d, lvno)
    dt = time.time() - t
    row = Image.new('RGB', (bw * 3 + 40, bh + 40), (40, 40, 48))
    dr = ImageDraw.Draw(row)
    for i, (im, label, res) in enumerate([
            (small, f'Lv{lvno} {lv["title"]} 잘라낸 원본 {small.width}x{small.height}', Image.LANCZOS),
            (sand(r0), f'모래 (확대 없이) {r0["w"]}x{r0["h"]}', Image.NEAREST),
            (sand(r1), f'모래 (AI 확대 {up.width}x{up.height} 후)', Image.NEAREST)]):
        f = fit(im, bw, bh, res)
        row.paste(f, (10 + i * (bw + 10) + (bw - f.width) // 2, 34 + (bh - f.height) // 2))
        dr.text((10 + i * (bw + 10), 6), label, fill=(240, 240, 240), font=font)
    rows.append(row)
    print(f'Lv{lvno}: 원본 {small.size} → AI {up.size}, {dt:.1f}초')
sheet = Image.new('RGB', (rows[0].width, sum(r.height for r in rows)))
y = 0
for r in rows:
    sheet.paste(r, (0, y)); y += r.height
out = os.path.join(b.ROOT, 'compare_upscale.png')
sheet.save(out)
print(out)
