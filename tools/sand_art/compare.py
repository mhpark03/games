"""원본 그림과 변환된 모래 그림을 나란히 비교하는 이미지 생성"""
import json, os, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFont
sys.stdout.reconfigure(encoding='utf-8')
ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, ROOT)
import build_levels as b

levels = json.load(open(b.OUT_JSON, encoding='utf-8'))
cands = {d['source'].rsplit('/', 1)[-1]: d for d in []}
ids = [lv['source'].rsplit('/', 1)[-1] for lv in levels]
n = int(sys.argv[1]) if len(sys.argv) > 1 else 6
tw, th = 360, 270
font = ImageFont.truetype('malgun.ttf', 16) if os.path.exists('C:/Windows/Fonts/malgun.ttf') else ImageFont.load_default()
sheet = Image.new('RGB', (tw * 2 + 30, n * (th + 36) + 10), (40, 40, 48))
dr = ImageDraw.Draw(sheet)
for i in range(n):
    lv = levels[i]
    orig = b.crop43(Image.open(os.path.join(b.CACHE, ids[i] + '.jpg')).convert('RGB')).resize((tw, th), Image.LANCZOS)
    pal = [tuple(int(c[j:j + 2], 16) for j in (0, 2, 4)) for c in lv['palette']]
    arr = np.array([pal[int(ch)] for ch in lv['data']], dtype=np.uint8).reshape(lv['h'], lv['w'], 3)
    conv = Image.fromarray(arr).resize((tw, th), Image.NEAREST)
    y = 10 + i * (th + 36)
    sheet.paste(orig, (10, y)); sheet.paste(conv, (tw + 20, y))
    dr.text((10, y + th + 6), f"원본  Lv{i+1} {lv['title'][:30]}", fill=(230, 230, 230), font=font)
    dr.text((tw + 20, y + th + 6), f"모래 {lv['w']}x{lv['h']}, {len(pal)}색", fill=(255, 210, 110), font=font)
out = os.path.join(ROOT, 'compare.png')
sheet.save(out)
print(out)
