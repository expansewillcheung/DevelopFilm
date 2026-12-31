#!/usr/bin/env python3
"""由公有领域原图生成 testdata/derived 里的小样片。结果已入库, 平时不用运行。

用法: scripts/fetch-testdata.sh && python3 tools/make_testdata.py build/testdata/photos
需要 pillow 与 rawpy。所有输入都是公有领域或 CC0, 产物同样以 CC0 放弃权利。
"""
import io
import struct
import sys
from pathlib import Path

import rawpy
from PIL import Image, ImageEnhance, ImageFilter

src = Path(sys.argv[1])
out = Path(__file__).resolve().parent.parent / "testdata/derived"
out.mkdir(parents=True, exist_ok=True)


def exif(taken, orientation=None, gps=False):
    e = Image.Exif()
    e[0x010F], e[0x0110], e[0x0132] = "DevelopFilm", "Test Camera", taken
    if orientation:
        e[0x0112] = orientation
    sub = e.get_ifd(0x8769)
    sub[0x9003], sub[0x8827], sub[0xA431] = taken, 400, "SN-SECRET-123"
    if gps:  # 肯尼迪航天中心, 公开地点
        g = e.get_ifd(0x8825)
        g[1], g[2], g[3], g[4] = "N", (28.0, 31.0, 26.0), "W", (80.0, 39.0, 3.0)
    return e


def iptc(fields):
    """Photoshop APP13 段里的 IPTC-IIM"""
    body = b"".join(struct.pack(">BBBH", 0x1C, 2, k, len(v)) + v for k, v in fields)
    res = b"8BIM" + struct.pack(">H", 0x0404) + b"\0\0" + struct.pack(">I", len(body)) + body + (b"\0" if len(body) % 2 else b"")
    data = b"Photoshop 3.0\0" + res
    return b"\xff\xed" + struct.pack(">H", len(data) + 2) + data


def save(im, name, taken, quality=88, **k):
    im.save(out / name, quality=quality, exif=exif(taken, **k))


person = Image.open(src / "portrait-1.jpg").convert("RGB")
person.thumbnail((1400, 1400), Image.LANCZOS)
w, h = person.size
# 同一瞬间的连拍: 清晰、糊、略微移动
save(person, "burst-1.jpg", "2026:05:01 10:00:00")
save(person.filter(ImageFilter.GaussianBlur(w / 220)), "burst-2-blur.jpg", "2026:05:01 10:00:00")
save(person.rotate(1.5, Image.BICUBIC).crop((50, 50, w - 50, h - 50)), "burst-3.jpg", "2026:05:01 10:00:01")
save(ImageEnhance.Brightness(person).enhance(3.0), "over.jpg", "2026:05:02 10:00:00")
save(ImageEnhance.Brightness(person).enhance(0.05), "under.jpg", "2026:05:02 11:00:00")

scene = Image.open(src / "beach-daylight.jpg").convert("RGB")
scene.thumbnail((900, 900), Image.LANCZOS)
# 像素是躺着的, 由 EXIF 方向摆正: 左上角画一块红, 摆正后应仍在左上角
mark = scene.copy()
mark.paste((255, 0, 0), (0, 0, 120, 120))
save(mark.transpose(Image.ROTATE_90), "edge-orientation-6.jpg", "2026:05:04 10:00:00", orientation=6)
save(scene.convert("L"), "edge-gray.jpg", "2026:05:04 11:00:00")
save(scene.convert("CMYK"), "edge-cmyk.jpg", "2026:05:04 12:00:00")
alpha = scene.resize((300, 196)).convert("RGBA")
alpha.putalpha(Image.linear_gradient("L").resize(alpha.size))
alpha.save(out / "edge-alpha.png")
Image.new("RGB", (1, 1), (200, 120, 40)).save(out / "edge-1x1.png")
scene.resize((6000, 120)).save(out / "edge-panorama.jpg", quality=85)
save(scene, "edge-location.jpg", "2026:05:04 13:00:00", gps=True)
p = out / "edge-location.jpg"
raw = p.read_bytes()
cut = 4 + struct.unpack(">H", raw[4:6])[0] if raw[2:4] == b"\xff\xe0" else 2
seg = iptc([(90, b"SecretCity"), (92, b"SecretPlace"), (95, b"SecretState"), (101, b"SecretCountry"), (120, b"PublicCaption")])
p.write_bytes(raw[:cut] + seg + raw[cut:])

# 与 NEF 同名的 JPEG, 用来检查 RAW+JPEG 合并
with rawpy.imread(str(src / "iss030e122639.NEF")) as r:
    twin = Image.open(io.BytesIO(r.extract_thumb().data)).convert("RGB")
twin.thumbnail((1200, 1200), Image.LANCZOS)
save(twin, "iss030e122639.JPG", "2012:03:04 17:20:59")

for f in sorted(out.iterdir()):
    print(f.name, f.stat().st_size // 1024, "KB")
