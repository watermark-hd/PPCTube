# -*- coding: utf-8 -*-
"""アプリのアイコンを描き、Tigerが読める形式（is32/il32/it32など）のPPCTube.icnsを作る。

使い方（新しいMac上、要Pillow）: python3 icon.py [確認用PNGの出力先]
"""
import struct
import sys
from PIL import Image, ImageChops, ImageDraw, ImageFilter

S = 1024


def gradient(top, bottom, y0, y1):
    """縦方向のグラデーション"""
    im = Image.new('RGB', (1, S))
    for y in range(S):
        t = min(1, max(0, (y - y0) / (y1 - y0)))
        im.putpixel((0, y), tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
    return im.resize((S, S)).convert('RGBA')


def rounded(box, r):
    m = Image.new('L', (S, S), 0)
    ImageDraw.Draw(m).rounded_rectangle(box, r, fill=255)
    return m


def draw():
    im = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    # Dockでほかのアプリと高さが揃うよう、枠いっぱいに描く
    # 脚
    d.polygon(((215, 860), (315, 860), (275, 985), (185, 985)), fill=(110, 116, 124, 255))
    d.polygon(((809, 860), (709, 860), (749, 985), (839, 985)), fill=(110, 116, 124, 255))
    # 白い本体（iBook風）
    body = (22, 42, 1002, 900)
    m = rounded(body, 150)
    im.paste(gradient((255, 255, 255), (196, 203, 212), 42, 900), (0, 0), m)
    d = ImageDraw.Draw(im)
    d.rounded_rectangle(body, 150, outline=(140, 148, 158, 255), width=12)
    # 画面
    screen = (94, 122, 770, 820)
    m = rounded(screen, 105)
    im.paste(gradient((38, 120, 178), (10, 34, 74), 122, 820), (0, 0), m)
    # 上半分のつや
    gloss = Image.new('L', (S, S), 0)
    ImageDraw.Draw(gloss).ellipse((-30, -180, 900, 430), fill=62)
    im.paste(Image.new('RGBA', (S, S), (255, 255, 255, 255)), (0, 0), ImageChops.multiply(gloss, m))
    d = ImageDraw.Draw(im)
    d.rounded_rectangle(screen, 105, outline=(70, 80, 92, 255), width=18)
    # 再生の三角
    triangle = ((332, 305), (332, 637), (612, 471))
    d.polygon(triangle, fill=(255, 255, 255, 255))
    d.line(triangle + triangle[:2], fill=(255, 255, 255, 255), width=40, joint='curve')
    # つまみとスピーカー
    for y, c in ((230, (236, 122, 40, 255)), (395, (120, 128, 138, 255))):
        d.ellipse((830, y - 55, 940, y + 55), fill=c, outline=(90, 96, 104, 255), width=9)
    for y in (570, 632, 694):
        d.rounded_rectangle((830, y, 940, y + 24), 12, fill=(120, 128, 138, 255))
    # 落ち影
    shadow = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    shadow.paste((0, 0, 0, 110), (0, 14), im.getchannel('A'))
    return Image.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(14)), im)


def pack(data):
    """icnsの圧縮（3つ以上続く同じ値をまとめる）"""
    out, i, raw = bytearray(), 0, bytearray()

    def flush():
        while raw:
            part = raw[:128]
            out.append(len(part) - 1)
            out.extend(part)
            del raw[:128]
    while i < len(data):
        n = 1
        while i + n < len(data) and n < 130 and data[i + n] == data[i]:
            n += 1
        if n >= 3:
            flush()
            out.append(n + 125)
            out.append(data[i])
        else:
            raw.extend(data[i:i + n])
        i += n
    flush()
    return bytes(out)


def main():
    big = draw()
    if len(sys.argv) > 1:
        sheet = Image.new('RGBA', (780, 540), (235, 235, 235, 255))
        x = 10
        for n in (512, 128, 48, 32, 16):
            small = big.resize((n, n), Image.LANCZOS)
            sheet.alpha_composite(small, (x, 10))
            x += n + 10
        sheet.save(sys.argv[1])
    chunks = b''
    for n, rgb, mask in ((16, b'is32', b's8mk'), (32, b'il32', b'l8mk'), (48, b'ih32', b'h8mk'), (128, b'it32', b't8mk')):
        im = big.resize((n, n), Image.LANCZOS)
        r, g, b, a = (c.tobytes() for c in im.split())
        body = (b'\0\0\0\0' if n == 128 else b'') + pack(r) + pack(g) + pack(b)
        chunks += rgb + struct.pack('>I', len(body) + 8) + body + mask + struct.pack('>I', len(a) + 8) + a
    with open('PPCTube.icns', 'wb') as f:
        f.write(b'icns' + struct.pack('>I', len(chunks) + 8) + chunks)


main()
