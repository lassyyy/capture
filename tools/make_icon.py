"""Draws the Capture app icon and writes Resources/AppIcon.icns (plus a preview PNG).

Concept: a display with a cable feeding it from below, the signal arriving from outside.
Geometry follows the macOS icon grid: an 824 pt rounded-square body on a 1024 canvas.

Run: python tools/make_icon.py   (needs Pillow)
"""
import io
import math
import struct
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
S = 2048          # supersampled working size
K = S / 1024      # scale from 1024-point design units


def u(v):
    return int(round(v * K))


def squircle_mask(box, n=5.0, steps=2000):
    x0, y0, x1, y1 = box
    cx, cy, a, b = (x0 + x1) / 2, (y0 + y1) / 2, (x1 - x0) / 2, (y1 - y0) / 2
    pts = []
    for i in range(steps):
        t = 2 * math.pi * i / steps
        c, s = math.cos(t), math.sin(t)
        pts.append((cx + a * math.copysign(abs(c) ** (2 / n), c), cy + b * math.copysign(abs(s) ** (2 / n), s)))
    m = Image.new("L", (S, S), 0)
    ImageDraw.Draw(m).polygon(pts, fill=255)
    return m


def vertical_gradient(size, top, bottom):
    w, h = size
    g = Image.new("RGB", (1, h))
    for y in range(h):
        t = y / max(h - 1, 1)
        g.putpixel((0, y), tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return g.resize((w, h))


def rounded_mask(box, r):
    m = Image.new("L", (S, S), 0)
    ImageDraw.Draw(m).rounded_rectangle(box, radius=r, fill=255)
    return m


def draw():
    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    body_box = (u(100), u(100), u(924), u(924))
    body = squircle_mask(body_box)

    # Soft contact shadow under the body.
    shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    shadow.putalpha(body.point(lambda v: v * 0.30))
    shadow = shadow.transform(shadow.size, Image.AFFINE, (1, 0, 0, 0, 1, -u(10)))
    canvas.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(u(18))))

    # Body: light aluminium.
    face = vertical_gradient((S, S), (248, 249, 251), (212, 216, 223)).convert("RGBA")
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    layer.paste(face, (0, 0), body)

    d = ImageDraw.Draw(layer)
    # Cable leaving the bottom edge, drawn first so the connector covers its end.
    cable = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(cable).rounded_rectangle((u(497), u(660), u(527), u(1000)), radius=u(15), fill=(58, 58, 62, 255))
    layer.alpha_composite(Image.composite(cable, Image.new("RGBA", (S, S)), body))
    # Connector.
    d.rounded_rectangle((u(462), u(640), u(562), u(712)), radius=u(16), fill=(72, 72, 76, 255))
    d.rounded_rectangle((u(472), u(650), u(552), u(664)), radius=u(6), fill=(96, 96, 100, 255))

    # Display bezel with a faint shadow.
    screen_box = (u(192), u(214), u(832), u(634))
    bezel_shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    bezel_shadow.putalpha(rounded_mask(screen_box, u(46)).point(lambda v: v * 0.22))
    bezel_shadow = bezel_shadow.transform(bezel_shadow.size, Image.AFFINE, (1, 0, 0, 0, 1, -u(8)))
    layer.alpha_composite(bezel_shadow.filter(ImageFilter.GaussianBlur(u(14))))
    d = ImageDraw.Draw(layer)
    d.rounded_rectangle(screen_box, radius=u(46), fill=(28, 28, 30, 255))

    # Picture: a calm dusk gradient, the "live signal".
    inner = (u(212), u(234), u(812), u(614))
    picture = vertical_gradient((S, S), (86, 140, 205), (24, 44, 82)).convert("RGBA")
    pic_mask = rounded_mask(inner, u(28))
    layer.paste(picture, (0, 0), pic_mask)

    # Subtle glass reflection across the upper left of the picture.
    glare = Image.new("L", (S, S), 0)
    ImageDraw.Draw(glare).polygon([(u(212), u(234)), (u(600), u(234)), (u(380), u(614)), (u(212), u(614))], fill=22)
    glare = ImageChops.multiply(glare, pic_mask)
    white = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    white.putalpha(glare)
    layer.alpha_composite(white)

    canvas.alpha_composite(layer)

    # Hairline edge highlight on the body's top.
    edge = ImageChops.subtract(body, body.transform(body.size, Image.AFFINE, (1, 0, 0, 0, 1, -u(3))))
    hl = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    hl.putalpha(edge.point(lambda v: v * 0.6))
    canvas.alpha_composite(hl)

    return canvas.resize((1024, 1024), Image.LANCZOS)


def icns(master):
    # (OSType, pixel size) pairs for PNG-encoded icon families.
    entries = [(b"icp4", 16), (b"icp5", 32), (b"icp6", 64), (b"ic07", 128), (b"ic08", 256),
               (b"ic09", 512), (b"ic10", 1024), (b"ic11", 32), (b"ic12", 64), (b"ic13", 256), (b"ic14", 512)]
    chunks = []
    for code, px in entries:
        buf = io.BytesIO()
        master.resize((px, px), Image.LANCZOS).save(buf, "PNG")
        data = buf.getvalue()
        chunks.append(code + struct.pack(">I", len(data) + 8) + data)
    body = b"".join(chunks)
    return b"icns" + struct.pack(">I", len(body) + 8) + body


if __name__ == "__main__":
    img = draw()
    (ROOT / "Resources").mkdir(exist_ok=True)
    img.save(ROOT / "Resources" / "AppIcon-1024.png")
    (ROOT / "Resources" / "AppIcon.icns").write_bytes(icns(img))
    print("wrote Resources/AppIcon.icns")
