"""모래 아트 트럭 레벨 생성기

퍼블릭 도메인(CC0) 그림을 미술관 Open Access API에서 받아
레벨별 격자 크기로 잘라 색 모래 데이터(levels.json)로 변환한다.

사용법:
  python -I tools/sand_art/build_levels.py fetch [ko|west]   # 후보 검색 + 이미지 다운로드 (cache/)
  python -I tools/sand_art/build_levels.py build [ko|west]   # 변환 → assets/sand_art/levels.json + preview.png

그림 모음:
  ko   : 한국화 (민화 + 채색 산수화) - 클리블랜드 미술관 CC0   ← 기본값
  west : 서양 풍경화 - 시카고 미술관 CC0

레벨 규칙 (앱의 sand_art_screen.dart 와 동일하게 유지):
  - 모래 수 = 기본 격자(24x18 → 40x30) 넓이 × 9, 그림 원래 비율(세로 0.62 ~ 가로 1.6) 유지
  - 색 수   = min(6 + (level-1)//3, 8)
  - 트럭 적재량은 앱에서 "모래 수 / 목표 트럭 수"로 계산
"""
import colorsys
import hashlib
import subprocess
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

import numpy as np
from PIL import Image, ImageDraw, ImageEnhance, ImageFont

ROOT = os.path.dirname(os.path.abspath(__file__))
CACHE = os.path.join(ROOT, 'cache')
APP_ROOT = os.path.abspath(os.path.join(ROOT, '..', '..'))
OUT_JSON = os.path.join(APP_ROOT, 'assets', 'sand_art', 'levels.json')
OUT_PREVIEW = os.path.join(ROOT, 'preview.png')
UA = {'AIC-User-Agent': 'sand-art-level-builder', 'User-Agent': 'sand-art-level-builder'}

MAX_LEVELS = 40
FINE = 6  # 게임 격자 = 기본 격자 × 6 (모래 한 알이 아주 작아짐)
MIN_ASPECT, MAX_ASPECT = 0.62, 1.6  # 그림 비율(가로/세로) 허용 범위, 벗어나면 가운데를 자름

# 색 변환 설정
MIN_DE = 4  # 그림 색끼리 최소 차이 (ΔE) - 64색으로 자연스러운 명암을 남김
MIN_SHARE = 0.001  # 이보다 적은 색은 가까운 색으로 합침
VIVID = 0.25  # 채도/밝기 보정 강도 (0 = 원본 색 유지) - 약하게 해서 원래 색에 가깝게
TRUCK_VIVID = 1.2  # 트럭 색 계열을 나눌 때·트럭 색에 쓰는 선명도 (그림 색과 별개)


def candidates_path(dataset):
    return os.path.join(CACHE, f'candidates_{dataset}.json')


def base_grid(level):
    """기본 격자: 24x18 → 32x24 (실제 모래 격자는 × FINE: 144x108 → 192x144)"""
    gw = min(24 + (level - 1) * 2, 32)
    return gw, round(gw * 3 / 4)


def grid_for(level, aspect):
    """실제 모래 격자: 넓이는 기본 격자 × 9, 비율은 그림을 따름"""
    bw, bh = base_grid(level)
    area = bw * bh * FINE * FINE
    gw = max(FINE, round((area * aspect) ** 0.5 / FINE) * FINE)
    gh = max(FINE, round(gw / aspect / FINE) * FINE)
    return gw, gh


MAX_COLORS = 64  # 그림 색 (화면 표시용). 트럭은 이를 묶은 색 계열(MAX_GROUPS)로 판정


MAX_GROUPS = 8  # 트럭 색 계열 수 (그림 16색을 비슷한 색끼리 묶음)
GROUP_MIN_DE = 24  # 색 계열끼리 최소 색 차이 (트럭 색 구분)


def colors_for_level(level):
    return MAX_COLORS


# ─── 다운로드 ─────────────────────────────────────────────
def _get_json(url, data=None):
    headers = dict(UA)
    if data is not None:
        headers['Content-Type'] = 'application/json'
        data = json.dumps(data).encode()
    req = urllib.request.Request(url, data=data, headers=headers, method='POST' if data else 'GET')
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def search_west():
    """시카고 미술관: 서양 풍경화"""
    queries = ['landscape', 'seascape', 'impressionism landscape', 'Monet', 'harbor', 'sunset', 'village',
               'river', 'mountains', 'coast', 'countryside', 'Pissarro', 'Sisley']
    out, seen = [], set()
    for q in queries:
        body = {
            'q': q,
            'query': {'bool': {'must': [
                {'term': {'is_public_domain': True}},
                {'term': {'classification_title.keyword': 'painting'}},
            ]}},
            'fields': ['id', 'title', 'artist_title', 'date_display', 'image_id', 'subject_titles'],
            'limit': 40,
        }
        for d in _get_json('https://api.artic.edu/api/v1/artworks/search', body)['data']:
            if not d.get('image_id') or d['id'] in seen:
                continue
            seen.add(d['id'])
            subj = [t.lower() for t in (d.get('subject_titles') or [])]
            if any(n in t for t in subj for n in ('portrait', 'still life', 'interior', 'nude')):
                continue
            if not any(k in t for t in subj[:2] for k in ('landscape', 'seascape', 'marine', 'coast', 'river',
                                                          'mountain', 'harbor', 'water', 'garden', 'sea')):
                continue
            out.append({
                'key': f"aic_{d['id']}", 'title': d['title'], 'artist': d.get('artist_title') or '',
                'date': d.get('date_display') or '',
                'image': f"https://www.artic.edu/iiif/2/{d['image_id']}/full/600,/0/default.jpg",
                'source': f"https://www.artic.edu/artworks/{d['id']}", 'license': 'CC0 (Art Institute of Chicago)',
            })
        time.sleep(0.5)
    return out


# 한국화에서 뺄 그림: 초상화, 불화, 글씨 등
KO_EXCLUDE = ('portrait', 'buddha', 'arhat', 'bodhisattva', 'ksitigarbha', 'king of hell', 'assembly',
              'avalokiteshvara', 'amitabha', 'sutra', 'official', 'monk', 'calligraphy', 'punhyang',
              'guardian', 'deity', 'deities', 'shaman', 'kings', 'mandala', 'nirvana', 'preaching',
              'manjusri', 'samantabhadra', 'buddhist', 'king', 'gojong', 'souvenir', 'photograph',
              'interior', 'sungmundang', 'bn-uv')

# 영어/로마자 제목 → 한국어 제목 + 종류 (앞에서부터 먼저 맞는 것)
KO_GENRES = [
    (('tiger and magpie', 'hojak', 'kkachi'), '까치호랑이', 'tiger'),
    (('tiger family',), '호랑이 가족도', 'tiger'),
    (('munja', 'character', '文字', '글자도', '음자도', '소자도'), '문자도', 'munjado'),
    (('chaek', 'bookshelf', 'books', '책가도', '책거리'), '책거리', 'chaekgeori'),
    (('peon', 'morando', '모란'), '모란도', 'flower'),
    (('hwajo', 'hwajeop', 'flowers and birds', 'lotus', '연화'), '화조도', 'flower'),
    (('gammo', 'kam mo'), '감모여재도', 'shrine'),
    (('eohae', 'fish'), '어해도', 'fish'),
    (('sansin',), '산신도', 'figure'),
    (('irwor', 'sun and moon', 'five peaks'), '일월오봉도', 'landscape'),
    (('gibbon', '원숭이'), '원숭이 유희도', 'animal'),
    (('deer', 'turtle', 'longevity', 'sipjang', 'jangsaeng'), '십장생도', 'landscape'),
    (('tiger', 'folk village', 'folk.village'), '호랑이 그림', 'tiger'),
]
GENRE_CAP = 8  # 같은 종류는 최대 8단계 (골고루 섞이도록)
MIN_SOURCE_RATIO = 0.7  # 잘라낸 원본 폭이 모래 격자 폭의 이 비율보다 작으면 제외


def ko_title(d):
    """표시용 한국어 제목과 종류"""
    text = (d.get('title', '') + ' ' + d.get('title_en', '')).lower()
    for keys, name, genre in KO_GENRES:
        if any(k in text for k in keys):
            # 클리블랜드처럼 원래 한국어 제목이 있으면 그대로 사용
            t = d.get('title', '')
            return (t if re.search('[가-힣]', t) else name), genre
    t = d.get('title', '')
    return (t if re.search('[가-힣]', t) else '민화'), 'other'


def search_ko():
    """클리블랜드 미술관: 한국 채색화 (민화 + 채색 산수화)"""
    out, seen = [], set()
    for q in ('korea', 'korean', 'joseon'):
        params = urllib.parse.urlencode({'q': q, 'type': 'Painting', 'cc0': 1, 'has_image': 1, 'limit': 200})
        for d in _get_json('https://openaccess-api.clevelandart.org/api/artworks/?' + params)['data']:
            if d['id'] in seen:
                continue
            seen.add(d['id'])
            culture = ' '.join(d.get('culture') or [])
            tech = (d.get('technique') or '').lower()
            title = d.get('title') or ''
            if 'korea' not in culture.lower():
                continue
            if 'color' not in tech:  # 수묵화(먹만 사용)는 색 모래로 표현이 안 됨
                continue
            if any(x in title.lower() for x in KO_EXCLUDE):
                continue
            img = ((d.get('images') or {}).get('web') or {}).get('url')
            if not img:
                continue
            ko = d.get('title_in_original_language') or ''
            ko = re.sub(r'\s*[\[(（].*$', '', ko).strip()  # 한자 표기 제거: "까치호랑이 [鵲虎圖]" → "까치호랑이"
            artist = ', '.join(c.get('description', '').split('(')[0].strip() for c in d.get('creators') or [])
            out.append({
                'key': f"cma_{d['id']}", 'title': ko or title, 'title_en': title, 'artist': artist,
                'date': d.get('creation_date') or '', 'image': img, 'source': d.get('url') or '',
                'license': 'CC0 (Cleveland Museum of Art)', 'technique': d.get('technique') or '',
            })
        time.sleep(0.5)
    return out


COMMONS_API = 'https://commons.wikimedia.org/w/api.php'
COMMONS_CATS = ['Minhwa', 'Munjado', 'Irworobongdo', 'Chaekgeori',
                'Eight Ideographs of Confucian Virtues']


def _commons(params):
    params = dict(params, format='json')
    return _get_json(COMMONS_API + '?' + urllib.parse.urlencode(params))


def _strip_html(t):
    return re.sub(r'\s+', ' ', re.sub(r'<[^>]+>', '', t or '')).strip()


def search_commons():
    """위키미디어 공용: 퍼블릭 도메인 민화 (문자도, 일월오봉도, 책거리 등)"""
    files, seen = [], set()
    for cat in COMMONS_CATS:
        m = _commons({'action': 'query', 'list': 'categorymembers', 'cmtitle': 'Category:' + cat,
                      'cmtype': 'file', 'cmlimit': 500})
        for x in m.get('query', {}).get('categorymembers', []):
            if x['title'] not in seen:
                seen.add(x['title'])
                files.append(x['title'])
        time.sleep(0.3)
    out = []
    for i in range(0, len(files), 40):
        batch = files[i:i + 40]
        r = _commons({'action': 'query', 'titles': '|'.join(batch), 'prop': 'imageinfo',
                      'iiprop': 'url|extmetadata|mime', 'iiurlwidth': 960})  # 위키미디어 표준 썸네일 크기
        for page in r.get('query', {}).get('pages', {}).values():
            ii = (page.get('imageinfo') or [{}])[0]
            if ii.get('mime') not in ('image/jpeg', 'image/png', 'image/tiff'):
                continue
            meta = ii.get('extmetadata') or {}
            lic = _strip_html((meta.get('LicenseShortName') or {}).get('value'))
            if not ('public domain' in lic.lower() or lic.lower().startswith('pd') or 'cc0' in lic.lower()):
                continue
            name = _strip_html((meta.get('ObjectName') or {}).get('value')) or                 page['title'].replace('File:', '').rsplit('.', 1)[0]
            out.append({
                'key': 'wmc_' + re.sub(r'[^0-9A-Za-z]+', '_', page['title'][5:])[:60],
                'title': name[:40], 'title_en': name, 'artist': _strip_html((meta.get('Artist') or {}).get('value'))[:40],
                'date': _strip_html((meta.get('DateTimeOriginal') or {}).get('value'))[:30],
                'image': ii.get('thumburl') or ii.get('url'), 'source': ii.get('descriptionurl', ''),
                'license': f'{lic} (Wikimedia Commons)',
            })
        time.sleep(0.5)
    return out


MANUAL = os.path.join(ROOT, 'manual')


def search_manual():
    """직접 받은 그림: tools/sand_art/manual/제목_출처.jpg (공공누리 제1유형 등)"""
    out = []
    if not os.path.isdir(MANUAL):
        return out
    for fn in sorted(os.listdir(MANUAL)):
        if not fn.lower().endswith(('.jpg', '.jpeg', '.png')):
            continue
        stem = fn.rsplit('.', 1)[0]
        title, _, credit = stem.partition('_')
        out.append({
            'key': 'man_' + re.sub(r'[^0-9A-Za-z가-힣]+', '_', stem)[:60], 'title': title, 'title_en': '',
            'artist': '', 'date': '', 'image': 'file://' + os.path.join(MANUAL, fn), 'source': credit,
            'license': f'공공누리 제1유형 (출처: {credit})' if credit else '직접 추가',
        })
    return out


def fetch(dataset):
    os.makedirs(CACHE, exist_ok=True)
    if dataset == 'ko':
        items = search_ko() + search_commons() + search_manual()
    else:
        items = search_west()
    print(f'후보 {len(items)}개')
    ok = []
    for i, d in enumerate(items):
        path = os.path.join(CACHE, d['key'] + '.jpg')
        if not os.path.exists(path):
            try:
                if d['image'].startswith('file://'):
                    with open(d['image'][7:], 'rb') as f:
                        blob = f.read()
                else:
                    req = urllib.request.Request(d['image'], headers=UA)
                    with urllib.request.urlopen(req, timeout=60) as r:
                        blob = r.read()
                if len(blob) > 8_000_000:
                    continue
                if 'wikimedia' in d['image']:
                    time.sleep(2.0)  # 위키미디어 요청 제한 준수
                with open(path, 'wb') as f:
                    f.write(blob)
                # 캐시 용량을 줄이기 위해 긴 변 800px로 축소 저장
                im = Image.open(path).convert('RGB')
                im.thumbnail((800, 800))
                im.save(path, quality=90)
                time.sleep(0.3)
            except Exception as e:  # noqa: BLE001
                print('  실패', d['key'], e)
                if '429' in str(e):
                    time.sleep(15)  # 요청 제한에 걸리면 잠시 쉬기
                continue
        ok.append(d)
        print(f"  [{i + 1}/{len(items)}] {d['title']} ({d.get('title_en', '')}) - {d['artist']}")
    with open(candidates_path(dataset), 'w', encoding='utf-8') as f:
        json.dump(ok, f, ensure_ascii=False, indent=1)


# ─── 변환 ────────────────────────────────────────────────
def crop_aspect(img):
    """그림 비율을 허용 범위 안으로 (벗어나면 가운데 부분 사용)"""
    w, h = img.size
    a = w / h
    if a > MAX_ASPECT:
        nw = int(h * MAX_ASPECT)
        return img.crop(((w - nw) // 2, 0, (w - nw) // 2 + nw, h))
    if a < MIN_ASPECT:
        nh = int(w / MIN_ASPECT)
        return img.crop((0, (h - nh) // 2, w, (h - nh) // 2 + nh))
    return img


def kmeans(px, k, iters=25, seed=1):
    rng = np.random.default_rng(seed)
    cent = [px[rng.integers(len(px))]]  # k-means++ 초기화
    for _ in range(1, k):
        d = np.min(((px[:, None, :] - np.array(cent)[None]) ** 2).sum(-1), axis=1)
        cent.append(px[rng.choice(len(px), p=d / d.sum())])
    cent = np.array(cent, dtype=float)
    for _ in range(iters):
        lab = ((px[:, None, :] - cent[None]) ** 2).sum(-1).argmin(1)
        for j in range(k):
            if (lab == j).any():
                cent[j] = px[lab == j].mean(0)
    return cent, lab


def majority(grid, k):
    """3x3 다수결 필터로 잡티 제거"""
    h, w = grid.shape
    pad = np.pad(grid, 1, mode='edge')
    counts = np.zeros((k, h, w), dtype=np.int16)
    for dy in range(3):
        for dx in range(3):
            win = pad[dy:dy + h, dx:dx + w]
            for j in range(k):
                counts[j] += win == j
    best = counts.argmax(0)
    return np.where(counts.max(0) >= 6, best, grid)


def to_lab(rgb):
    """sRGB(0~255) → CIE Lab (사람 눈 기준 색 차이 계산용)"""
    c = np.asarray(rgb, dtype=float) / 255
    c = np.where(c > 0.04045, ((c + 0.055) / 1.055) ** 2.4, c / 12.92)
    m = np.array([[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]])
    xyz = c @ m.T / np.array([0.95047, 1.0, 1.08883])
    f = np.where(xyz > 0.008856, np.cbrt(xyz), 7.787 * xyz + 16 / 116)
    return np.stack([116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], -1)


def vivid(rgb, strength=None):
    """모래처럼 선명하게: 채도/명도 살짝 올리기 (VIVID 로 강도 조절)"""
    VIVID = strength if strength is not None else globals()['VIVID']  # noqa: N806
    h, l, s = colorsys.rgb_to_hls(*(np.clip(rgb, 0, 255) / 255))
    s = min(1.0, s * (1 + 0.35 * VIVID) + 0.08 * VIVID)
    # 밝은 색이 잘 보이도록 명도를 올림 (어두운 색은 덜, 밝은 색은 더)
    l = min(0.94, max(0.16, l * (1 + 0.12 * VIVID) + 0.06 * VIVID))
    return np.array(colorsys.hls_to_rgb(h, l, s)) * 255


_CROPS = None


def crops():
    """tools/sand_art/crop.json: 그림별 자를 영역 (확대해서 주인공을 크게)"""
    global _CROPS
    if _CROPS is None:
        path = os.path.join(ROOT, 'crop.json')
        _CROPS = {}
        if os.path.exists(path):
            with open(path, encoding='utf-8') as f:
                _CROPS = {k: v for k, v in json.load(f).items() if not k.startswith('_')}
    return _CROPS


def expand_crops(cands):
    """crop.json 에 영역이 여러 개면 그림 하나를 여러 단계로 나눔 (key#1, key#2 …)"""
    out = []
    for d in cands:
        c = crops().get(d['key'])
        if c and isinstance(c[0], list):
            for i, rect in enumerate(c, 1):
                out.append(dict(d, key=f"{d['key']}#{i}", file=d['key'], crop=rect))
        else:
            out.append(dict(d, file=d['key'], crop=c))
    return out


def trim_plain(img, max_frac=0.35, thresh=10.0):
    """잘라낸 뒤 가장자리에 그림 없는 밋밋한 바탕(표구·빈 종이)이 있으면 더 잘라냄"""
    g = np.asarray(img.convert('L').resize((200, max(1, int(200 * img.height / img.width)))), dtype=float)
    h, w = g.shape
    rs, cs = g.std(1), g.std(0)
    top, bot, left, right = 0, h, 0, w
    while top < h * max_frac and rs[top] < thresh:
        top += 1
    while h - bot < h * max_frac and rs[bot - 1] < thresh:
        bot -= 1
    while left < w * max_frac and cs[left] < thresh:
        left += 1
    while w - right < w * max_frac and cs[right - 1] < thresh:
        right -= 1
    sx, sy = img.width / w, img.height / h
    return img.crop((int(left * sx), int(top * sy), int(right * sx), int(bot * sy)))


def fetch_hi():
    """crop.json 에서 확대해서 쓰는 그림은 고해상도 원본을 따로 받음 (cache/<key>_hi.jpg)"""
    cands = {d['key']: d for d in json.load(open(candidates_path('ko'), encoding='utf-8'))}
    for key in crops():
        d = cands.get(key)
        path = os.path.join(CACHE, key + '_hi.jpg')
        if not d or os.path.exists(path):
            continue
        try:
            if key.startswith('cma_'):
                url = d['image'].replace('_web.jpg', '_print.jpg')
            elif key.startswith('wmc_'):
                title = urllib.parse.unquote(d['source'].rsplit('/wiki/', 1)[1])
                r = _commons({'action': 'query', 'titles': title, 'prop': 'imageinfo',
                              'iiprop': 'url', 'iiurlwidth': 1920})  # 위키미디어 표준 썸네일 크기
                url = next(iter(r['query']['pages'].values()))['imageinfo'][0]['thumburl']
                time.sleep(3)
            else:
                continue
            req = urllib.request.Request(url, headers=UA)
            with urllib.request.urlopen(req, timeout=120) as resp:
                blob = resp.read()
            with open(path, 'wb') as f:
                f.write(blob)
            im = Image.open(path).convert('RGB')
            im.thumbnail((2400, 2400))
            im.save(path, quality=92)
            print('  고해상도:', key, im.size)
        except Exception as e:  # noqa: BLE001
            print('  고해상도 실패', key, e)
            if '429' in str(e):
                time.sleep(20)


# ─── AI 확대 (Real-ESRGAN) ─────────────────────────────────
# psd-editor 프로젝트에 있는 실행 파일·모델을 그대로 사용 (환경변수 SAND_ART_REALESRGAN 으로 바꿀 수 있음)
REALESRGAN = os.environ.get('SAND_ART_REALESRGAN', 'C:/pmh/psd-editor/main/bin/realesrgan-ncnn-vulkan.exe')
UPSCALE_BELOW = 500  # 잘라낸 그림의 긴 변이 이보다 작으면 AI 로 확대 (모래 격자 최대 175칸의 약 3배)
UPSCALE_DIR = os.path.join(CACHE, 'upscaled')


def _pick_model():
    """설치된 animevideov3 모델 중 큰 배율부터 (x4 → x3 → x2). 민화처럼 색 면이 넓은 그림에 잘 맞음"""
    mdir = os.path.join(os.path.dirname(REALESRGAN), 'models')
    for sc in (4, 3, 2):
        name = f'realesr-animevideov3-x{sc}'
        if os.path.exists(os.path.join(mdir, name + '.param')) and os.path.exists(os.path.join(mdir, name + '.bin')):
            return name, sc
    return None


def ai_upscale(img, tag):
    """작은 그림을 Real-ESRGAN 으로 확대 (결과는 cache/upscaled/ 에 저장해 재사용). 실패하면 원본 그대로"""
    if max(img.size) >= UPSCALE_BELOW or not os.path.exists(REALESRGAN):
        return img
    model = _pick_model()
    if not model:
        return img
    os.makedirs(UPSCALE_DIR, exist_ok=True)
    h = hashlib.md5(f'{tag}|{img.size}|{model[0]}'.encode()).hexdigest()[:16]
    out = os.path.join(UPSCALE_DIR, h + '.png')
    if not os.path.exists(out):
        src = os.path.join(UPSCALE_DIR, h + '_in.png')
        img.save(src)
        try:
            subprocess.run([REALESRGAN, '-i', src, '-o', out, '-n', model[0], '-s', str(model[1])],
                           check=True, capture_output=True, timeout=300)
        except Exception as e:  # noqa: BLE001
            print('  AI 확대 실패 → 원본 사용:', tag, e)
            return img
        finally:
            if os.path.exists(src):
                os.remove(src)
    return Image.open(out).convert('RGB')


def load_image(d):
    name = d.get('file', d['key'])
    hi = os.path.join(CACHE, name + '_hi.jpg')
    path = hi if os.path.exists(hi) else os.path.join(CACHE, name + '.jpg')
    img = crop_aspect(Image.open(path).convert('RGB'))
    c = d.get('crop') if 'crop' in d else crops().get(d['key'])
    if c:
        w, h = img.size
        img = crop_aspect(trim_plain(img.crop((int(c[0] * w), int(c[1] * h), int(c[2] * w), int(c[3] * h)))))
    # 잘라낸 그림이 작으면 AI 로 확대 (경계가 또렷해지고 잡티가 줄어 색 나누기가 깔끔해짐)
    return ai_upscale(img, f"{d['key']}|{c}") if USE_UPSCALE else img


USE_UPSCALE = True


MIN_GROUP_SHARE = 0.015  # 그림의 1.5% 미만인 작은 계열은 가장 가까운 계열에 합침 (트럭 색 자리를 큰 색 구분에 씀)


def group_colors(pal, counts, max_groups):
    """처음 나누는 수를 늘려 가며 _group_colors 실행 → 작은 계열을 합친 뒤 max_groups 이하인 것 중 가장 잘게 나뉜 결과"""
    labs = to_lab(np.array(pal))
    total = float(sum(counts))
    best = None
    for extra in range(0, 12):
        of, _ = _group_colors(pal, counts, max_groups + extra)
        groups = {}
        for i, g in enumerate(of):
            groups.setdefault(g, []).append(i)
        groups = list(groups.values())

        def mean(g):
            w = np.array([counts[i] for i in g], float) + 1e-9
            return (labs[g] * w[:, None]).sum(0) / w.sum()

        while len(groups) > 3:
            small = min(groups, key=lambda g: sum(counts[i] for i in g))
            if sum(counts[i] for i in small) >= total * MIN_GROUP_SHARE:
                break
            groups.remove(small)
            near = min(groups, key=lambda g: np.linalg.norm(mean(g) - mean(small)))
            near += small
        if len(groups) > max_groups:
            break
        if best is None or len(groups) >= len(best):
            best = [list(g) for g in groups]
    best.sort(key=lambda g: -sum(counts[i] for i in g))
    of = [0] * len(pal)
    for gi, g in enumerate(best):
        for i in g:
            of[i] = gi
    # 트럭 색: 계열 평균색에 가장 가까운 실제 색 (트럭끼리 평균색만큼 구분되고, 계열 모래와도 잘 맞음)
    def rep(g):
        w = np.array([counts[i] for i in g], float) + 1e-9
        m = (labs[g] * w[:, None]).sum(0) / w.sum()
        return pal[min(g, key=lambda i: np.linalg.norm(labs[i] - m))]
    return of, [rep(g) for g in best]


def _group_colors(pal, counts, max_groups):
    """그림 색들을 비슷한 색끼리 묶어 트럭 색 계열로.
    묶음 안의 '가장 먼 두 색' 거리(완전 연결)가 가장 작은 두 묶음부터 합침
    (묶음 수가 max_groups 이하이고 서로 GROUP_MIN_DE 이상 차이 날 때까지).
    평균색끼리 비교하면 비슷한 색이 사슬처럼 이어져 검정과 갈색이 한 계열이 되는 문제가 있었음."""
    labs = to_lab(np.array(pal))
    n = len(pal)
    d = np.linalg.norm(labs[:, None, :] - labs[None, :, :], axis=-1)
    groups = [[i] for i in range(n)]
    gd = d.copy()  # 묶음 사이 거리 (완전 연결)
    np.fill_diagonal(gd, np.inf)
    alive = list(range(n))
    w = np.array(counts, float) + 1e-9

    def gmean(g):
        return (labs[g] * w[g][:, None]).sum(0) / w[g].sum()

    while len(alive) > 1:
        sub = gd[np.ix_(alive, alive)]
        k = int(np.argmin(sub))
        a, b = alive[k // len(alive)], alive[k % len(alive)]
        if len(alive) <= max_groups:
            # 트럭 색끼리 구분되도록: 계열 평균색이 서로 GROUP_MIN_DE 이상 떨어져 있어야 멈춤
            ms = [gmean(groups[x]) for x in alive]
            mind = min(np.linalg.norm(ms[i] - ms[j]) for i in range(len(ms)) for j in range(i + 1, len(ms)))
            if mind >= GROUP_MIN_DE:
                break
        groups[a] += groups[b]
        groups[b] = []
        alive.remove(b)
        for o in alive:
            if o != a:
                gd[a, o] = gd[o, a] = max(gd[a, o], gd[b, o])
    groups = sorted((g for g in groups if g), key=lambda g: -sum(counts[i] for i in g))
    of = [0] * n
    for gi, g in enumerate(groups):
        for i in g:
            of[i] = gi
    truck = []
    for g in groups:  # 트럭 색: 계열 안에서 가장 많은 색
        truck.append(pal[max(g, key=lambda i: counts[i])])
    return of, truck


def convert(d, level, groups=None):
    """그림은 16색, 트럭은 비슷한 색을 묶은 최대 [groups]가지 색 계열"""
    img = load_image(d)
    gw, gh = grid_for(level, img.width / img.height)
    k = colors_for_level(level)
    groups = groups or MAX_GROUPS
    img = ImageEnhance.Color(img).enhance(1.05)
    img = ImageEnhance.Contrast(img).enhance(1.05)
    img = ImageEnhance.Brightness(img).enhance(1.03)
    small = img.resize((gw, gh), Image.BOX)
    px = np.asarray(small, dtype=float).reshape(-1, 3)
    _, lab = kmeans(to_lab(px), k)
    grid = lab.reshape(gh, gw)
    cent = np.array([vivid(px[lab == j].mean(0)) if (lab == j).any() else np.zeros(3) for j in range(k)])
    cl = to_lab(cent)

    def remap(src, dst):
        grid[grid == src] = dst

    changed = True
    while changed:
        changed = False
        used = [j for j in range(k) if (grid == j).any()]
        for j in used:  # 너무 적은 색 제거
            if (grid == j).sum() < grid.size * MIN_SHARE and len(used) > 1:
                near = min((o for o in used if o != j), key=lambda o: np.linalg.norm(cl[o] - cl[j]))
                remap(j, near)
                changed = True
                break
        if changed:
            continue
        best = None  # 비슷한 색 합치기 (트럭 색 구분)
        for a in used:
            for b in used:
                if a < b:
                    dist = np.linalg.norm(cl[a] - cl[b])
                    if dist < MIN_DE and (best is None or dist < best[0]):
                        best = (dist, a, b)
        if best:
            _, a, b = best
            if (grid == a).sum() < (grid == b).sum():
                a, b = b, a
            remap(b, a)
            changed = True
    grid = majority(grid, k)

    used = [j for j in range(k) if (grid == j).any()]
    idx = {j: i for i, j in enumerate(used)}
    pal = [cent[j] for j in used]
    out = np.vectorize(idx.get)(grid)

    counts = np.bincount(out.ravel(), minlength=len(pal))
    # 트럭 색 계열은 '선명하게 한 색'으로 묶음 → 바랜 바탕색도 여러 계열로 나뉘고, 트럭 색끼리 구분이 잘 됨
    # (화면에 보이는 그림 색은 원래 색에 가까운 pal 그대로)
    pal_vivid = [vivid(c, TRUCK_VIVID) for c in pal]
    gof, truck = group_colors(pal_vivid, counts, groups)
    gout = np.array(gof)[out]  # 트럭 색 계열 격자 (게임 판정용)

    diff = (gout[:, 1:] != gout[:, :-1]).mean() + (gout[1:, :] != gout[:-1, :]).mean()
    lum = float(to_lab(np.array(pal))[:, 0] @ counts / out.size)
    chroma = float(np.mean([np.hypot(*to_lab(c)[1:]) for c in pal]))
    hexs = lambda cs: ['%02X%02X%02X' % tuple(int(round(v)) for v in np.clip(c, 0, 255)) for c in cs]
    return {
        'w': gw, 'h': gh,
        'palette': hexs(pal),  # 그림 색 (최대 16)
        'groups': gof,  # 그림 색 → 트럭 색 계열 번호
        'truckColors': hexs(truck),  # 트럭 색 계열
        'data': ''.join(chr(48 + int(v)) for v in out.ravel()),  # 색 번호 0~63 → 문자 '0'~'o'
        'grid': gout,
        'frag': float(diff / 2), 'lum': lum, 'chroma': chroma,
        'dominant': float(np.bincount(gout.ravel()).max() / gout.size),
        'nColors': len(truck), 'nDisplay': len(pal),
    }


# ─── 풀이 가능성 검사 (앱의 _assignColors 와 같은 방식) ───────────
def target_trucks(level):
    """앱의 _targetTrucks 와 동일. 가장 작은 화면(주차장 12x9 → 최대 30대) 기준으로 검사"""
    return min(18 + level * 2, 30)


def car_capacity(grains, level):
    """앱의 _carCapacityFor 와 동일: 10 단위 올림"""
    return max(10, int(np.ceil(grains / (target_trucks(level) * 1.02) / 10)) * 10)


class _Board:
    def __init__(self, grid):
        h, w = grid.shape
        self.cols = [[int(grid[r, c]) for r in range(h)] for c in range(w)]  # 위→아래, 맨 아래 = 끝
        self.bottom = {}
        for c, col in enumerate(self.cols):
            self.bottom.setdefault(col[-1], set()).add(c)

    def copy(self):
        b = _Board.__new__(_Board)
        b.cols = [list(c) for c in self.cols]
        b.bottom = {k: set(v) for k, v in self.bottom.items()}
        return b

    def take(self, color):
        cs = self.bottom.get(color)
        if not cs:
            return False
        c = next(iter(cs))
        col = self.cols[c]
        col.pop()
        cs.discard(c)
        if col:
            self.bottom.setdefault(col[-1], set()).add(c)
        return True

    def visible(self):
        return [k for k, v in self.bottom.items() if v]


def _pour(board, slots):
    removed = 0
    progress = True
    while progress:
        progress = False
        for sl in slots:
            while sl[1] > 0 and board.take(sl[0]):
                sl[1] -= 1
                removed += 1
                progress = True
    slots[:] = [sl for sl in slots if sl[1] > 0]
    return removed


def solvable(grid, cap, rng, slot_limit=4, max_trucks=30):
    grains = grid.size
    count = {int(k): int(v) for k, v in zip(*np.unique(grid, return_counts=True))}
    assigned = {k: 0 for k in count}
    board = _Board(grid)
    left, slots, trucks = grains, [], 0
    while True:
        left -= _pour(board, slots)
        if left == 0:
            return True
        if len(slots) >= slot_limit or trucks >= max_trucks:
            return False
        # 앱과 같이: 소형 40% (0.8배), 중형 40% (1배), 대형 20% (1.5배)
        rr = rng.random()
        vcap = max(10, int(round(cap * 0.8 / 10)) * 10) if rr < 0.4 else (cap if rr < 0.8 else int(round(cap * 1.5 / 10)) * 10)
        cands = [k for k in board.visible() if assigned[k] < count[k]]
        if not cands:
            return False
        best = None
        for color in cands:
            c = min(vcap, count[color] - assigned[color])
            b2, s2 = board.copy(), [list(x) for x in slots] + [[color, c]]
            got = _pour(b2, s2)
            sc = -len(s2) * 1000 + got + rng.random() * 30
            if best is None or sc > best[0]:
                best = (sc, color, c)
        _, color, c = best
        assigned[color] += c
        slots.append([color, c])
        trucks += 1


def solve_rate(r, level, trials=3):
    """앱과 같은 실제 격자/적재량으로 풀이 가능성 검사.
    앱처럼 여유 1칸(4칸)으로 먼저, 안 되면 대기칸 5칸을 모두 쓰는 풀이 허용"""
    grid = r['grid']  # 트럭 색 계열 기준으로 검사
    cap = car_capacity(grid.size, level)
    rng = np.random.default_rng(level)
    ok4 = sum(solvable(grid, cap, rng, slot_limit=4, max_trucks=40) for _ in range(trials))
    if ok4 >= trials * 0.75:
        return ok4 / trials
    return sum(solvable(grid, cap, rng, slot_limit=5, max_trucks=40) for _ in range(trials)) / trials


def clean_artist(a):
    """작자 미상 표기는 비움"""
    a = (a or '').strip()
    if not a or re.search(r'unknown|anonymous|미상', a, re.I):
        return ''
    return a[:30]


def load_exclude():
    """tools/sand_art/exclude.txt: 직접 뺄 그림 목록"""
    path = os.path.join(ROOT, 'exclude.txt')
    if not os.path.exists(path):
        return set()
    with open(path, encoding='utf-8') as f:
        return {ln.split('#')[0].strip() for ln in f if ln.split('#')[0].strip()}


def build(dataset):
    excluded = load_exclude()
    with open(candidates_path(dataset), encoding='utf-8') as f:
        cands = [d for d in json.load(f) if os.path.exists(os.path.join(CACHE, d['key'] + '.jpg'))
                 and not any(x in d.get('title_en', '').lower() for x in KO_EXCLUDE)
                 and d['key'] not in excluded]
    cands = [d for d in expand_crops(cands) if d['key'] not in excluded]
    scored = []
    global USE_UPSCALE
    for d in cands:
        # 잘라낸 원본(확대 전)이 모래 격자보다 많이 작으면 흐릿하므로 제외
        USE_UPSCALE = False
        raw = load_image(d)
        USE_UPSCALE = True
        gw8, gh8 = grid_for(8, raw.width / raw.height)
        if raw.width < gw8 * MIN_SOURCE_RATIO:
            print(f"  제외: {d['title']} {d['key'][-6:]} (원본 {raw.width}px < 격자 {gw8}칸 × {MIN_SOURCE_RATIO})")
            continue
        r = convert(d, 8)
        # 색이 너무 적거나, 어둡거나, 칙칙하거나, 너무 잘게 쪼개진 그림 제외
        if (r['nColors'] < 4 or r['lum'] < 20 or r['chroma'] < 18 or r['frag'] > 0.4
                or r['dominant'] > 0.55):  # 한 색(바탕)이 55% 넘으면 그림이 잘 안 보임
            print(f"  제외: {d['title']} (색 {r['nColors']}, 밝기 {r['lum']:.0f}, 채도 {r['chroma']:.0f}, "
                  f"복잡도 {r['frag']:.2f}, 바탕 {r['dominant']:.0%})")
            continue
        score = r['chroma'] * 0.6 + r['lum'] * 0.3 - r['frag'] * 150
        scored.append((score, r['frag'], d))
    # 점수 높은 그림만 고르고, 레벨 순서는 단순한(덜 쪼개진) 그림부터 → 민화/산수화가 자연스럽게 섞임
    scored.sort(key=lambda t: -t[0])
    # 중복(같은 그림의 다른 사진) 제거 + 종류별 개수 제한
    picked, thumbs, per_genre = [], [], {}
    for sc, frag, d in scored:
        th = np.asarray(load_image(d).convert('L').resize((16, 12)), dtype=float)
        if any(np.abs(th - t).mean() < 12 for t in thumbs):
            print(f"  중복 제외: {d['title']}")
            continue
        d['title'], genre = ko_title(d)
        d['genre'] = genre
        if per_genre.get(genre, 0) >= GENRE_CAP:
            continue
        per_genre[genre] = per_genre.get(genre, 0) + 1
        thumbs.append(th)
        picked.append((sc, frag, d))
    print('종류별:', per_genre)
    by_frag = [d for _, _, d in sorted(picked[:MAX_LEVELS], key=lambda t: t[1])]
    # 단순한 그림부터 하되, 같은 종류가 연달아 나오지 않게 섞기
    pool, recent = [], []
    while by_frag:
        d = next((x for x in by_frag if x['genre'] not in recent), by_frag[0])
        by_frag.remove(d)
        pool.append(d)
        recent = (recent + [d['genre']])[-2:]
    print(f'사용 가능 {len(pool)} / 후보 {len(cands)}')

    levels, pairs = [], []
    while pool and len(levels) < MAX_LEVELS:
        lv = len(levels) + 1
        found = False
        for d in pool:  # 이 레벨 격자에서 3색 이상 + 풀이 가능한 첫 그림 사용
            # 복잡한 그림은 색을 하나씩 줄여가며(최소 5색) 풀이 가능한지 다시 검사
            for g in range(MAX_GROUPS, 4, -1):  # 트럭 색 계열 8 → 7 → 6 → 5
                r = convert(d, lv, g)
                if r['nColors'] >= 3 and solve_rate(r, lv) >= 0.75:
                    found = True
                    break
            if found:
                break
        if not found:
            break
        pool.remove(d)
        levels.append({
            'title': d['title'], 'artist': clean_artist(d.get('artist', '')), 'date': d.get('date', ''),
            'source': d['source'], 'license': d['license'],
            'w': r['w'], 'h': r['h'], 'palette': r['palette'], 'groups': r['groups'],
            'truckColors': r['truckColors'], 'data': r['data'],
        })
        pairs.append(d)
        print(f"  레벨 {lv}: {r['w']}x{r['h']} 그림 {r['nDisplay']}색 / 트럭 {r['nColors']}색 적재량 {car_capacity(r['w'] * r['h'], lv)} "
              f"복잡도 {r['frag']:.2f}  {d['title']}")
    os.makedirs(os.path.dirname(OUT_JSON), exist_ok=True)
    with open(OUT_JSON, 'w', encoding='utf-8') as f:
        json.dump(levels, f, ensure_ascii=False, separators=(',', ':'))
    print('저장:', OUT_JSON, os.path.getsize(OUT_JSON) // 1024, 'KB')
    preview(levels, pairs)


def _fit(im, bw, bh, resample):
    s = min(bw / im.width, bh / im.height)
    return im.resize((max(1, int(im.width * s)), max(1, int(im.height * s))), resample)


def preview(levels, pairs):
    """레벨마다 원본 | 모래 그림을 나란히"""
    cols, bw, bh = 3, 200, 200
    cell_w, cell_h = bw * 2 + 30, bh + 44
    rows = (len(levels) + cols - 1) // cols
    sheet = Image.new('RGB', (cols * cell_w + 10, rows * cell_h + 10), (40, 40, 48))
    dr = ImageDraw.Draw(sheet)
    try:
        font = ImageFont.truetype('C:/Windows/Fonts/malgun.ttf', 13)
    except OSError:
        font = ImageFont.load_default()
    for i, (lv, d) in enumerate(zip(levels, pairs)):
        x0 = 10 + (i % cols) * cell_w
        y0 = 10 + (i // cols) * cell_h
        orig = _fit(load_image(d), bw, bh, Image.LANCZOS)
        pal = [tuple(int(c[j:j + 2], 16) for j in (0, 2, 4)) for c in lv['palette']]
        arr = np.array([pal[ord(ch) - 48] for ch in lv['data']], dtype=np.uint8).reshape(lv['h'], lv['w'], 3)
        sand = _fit(Image.fromarray(arr), bw, bh, Image.NEAREST)
        sheet.paste(orig, (x0 + (bw - orig.width) // 2, y0 + (bh - orig.height) // 2))
        sheet.paste(sand, (x0 + bw + 10 + (bw - sand.width) // 2, y0 + (bh - sand.height) // 2))
        dr.text((x0, y0 + bh + 4), f"Lv{i + 1} {lv['title'][:24]}", fill=(235, 235, 235), font=font)
        dr.text((x0, y0 + bh + 22), f"{lv['w']}x{lv['h']} = {lv['w'] * lv['h']}알, 그림 {len(pal)}색 / 트럭 {len(lv['truckColors'])}색",
                fill=(255, 210, 110), font=font)
    sheet.save(OUT_PREVIEW)
    print('미리보기:', OUT_PREVIEW)


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8')
    cmd = sys.argv[1] if len(sys.argv) > 1 else 'build'
    dataset = sys.argv[2] if len(sys.argv) > 2 else 'ko'
    if cmd == 'fetch':
        fetch(dataset)
    elif cmd == 'fetch_hi':
        fetch_hi()
    else:
        build(dataset)
