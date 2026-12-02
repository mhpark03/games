"""레벨 원본에 10% 눈금을 그려서 자를 영역을 정하기 쉽게"""
import json, os, sys
from PIL import Image, ImageDraw, ImageFont
sys.stdout.reconfigure(encoding='utf-8')
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_levels as b
L = json.load(open(b.OUT_JSON, encoding='utf-8'))
C = {d['source']: d for d in json.load(open(b.candidates_path('ko'), encoding='utf-8'))}
font = ImageFont.truetype('C:/Windows/Fonts/malgun.ttf', 14)
tiles = []
for i, lv in enumerate(L, 1):
    d = C[lv['source']]
    im = b.load_image(d)
    im.thumbnail((300, 300))
    t = Image.new('RGB', (310, 330), (40, 40, 48))
    t.paste(im, (5, 25))
    dr = ImageDraw.Draw(t)
    for k in range(1, 10):
        x = 5 + im.width * k / 10; y = 25 + im.height * k / 10
        col = (255, 60, 60) if k == 5 else (255, 255, 0)
        dr.line([(x, 25), (x, 25 + im.height)], fill=col, width=1)
        dr.line([(5, y), (5 + im.width, y)], fill=col, width=1)
    dr.text((5, 4), f"Lv{i} {lv['title']}  {d['key'][:28]}", fill=(255, 255, 255), font=font)
    tiles.append(t)
cols = 4
sheet = Image.new('RGB', (cols * 310, ((len(tiles) + cols - 1) // cols) * 330), (30, 30, 36))
for i, t in enumerate(tiles):
    sheet.paste(t, ((i % cols) * 310, (i // cols) * 330))
sheet.save(os.path.join(b.ROOT, 'crop_sheet.png'))
for i, lv in enumerate(L, 1):
    print(i, lv['title'], C[lv['source']]['key'])
