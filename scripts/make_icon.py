#!/usr/bin/env python3
"""生成 ProxyBridge 图标：深色底 + 中继符号（入箭头 → 环形枢纽 → 出箭头）。

用法：
  python3 make_icon.py            # 生成带圆角描边的传统 icns（适合 macOS 15 及更早）
  python3 make_icon.py --full     # 生成满幅（full-bleed）版本，交给 macOS 26+ 的系统圆角遮罩
"""
import os
import shutil
import subprocess
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

S = 1024
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "icon")
FULL_BLEED = "--full" in sys.argv

TOP = np.array([0x17, 0x25, 0x40], dtype=float)
BOT = np.array([0x06, 0x0A, 0x12], dtype=float)
C1 = np.array([0x22, 0xD3, 0xEE], float)   # 青
C2 = np.array([0x4A, 0xDE, 0x80], float)   # 绿
GLYPH_SCALE = 1.10


def background():
    t = np.linspace(0, 1, S)[:, None, None] ** 0.85
    bg = TOP[None, None, :] * (1 - t) + BOT[None, None, :] * t
    bg = np.repeat(bg, S, axis=1)

    yy, xx = np.mgrid[0:S, 0:S].astype(float)
    d = np.sqrt(((xx - S * 0.5) / (S * 0.62)) ** 2 + ((yy - S * 0.26) / (S * 0.5)) ** 2)
    glow = np.clip(1 - d, 0, 1) ** 2.2 * 0.16
    bg = np.clip(bg + glow[:, :, None] * np.array([0x6E, 0xE7, 0xFF]), 0, 255)
    return Image.fromarray(bg.astype(np.uint8)).convert("RGB")


def squircle_mask(size, n=4.6):
    c = size / 2
    y, x = np.mgrid[0:size, 0:size].astype(float)
    u = (x - size / 2 + 0.5) / c
    v = (y - size / 2 + 0.5) / c
    r = (np.abs(u) ** n + np.abs(v) ** n) ** (1 / n)
    aa = 1.6 / c
    return Image.fromarray((np.clip((1 - r) / aa, 0, 1) * 255).astype(np.uint8), mode="L")


def glyph_layer(size, scale=GLYPH_SCALE):
    g = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(g)
    k = size / 1024.0
    cy = 512 * k

    def X(v):
        return (512 + (v - 512) * scale) * k

    def W(v):
        return v * scale * k

    stroke = W(46)
    r = W(140)
    d.ellipse([X(512) - r, cy - r, X(512) + r, cy + r], outline=255, width=int(round(stroke)))
    d.line([(X(150), cy), (X(300), cy)], fill=255, width=int(round(stroke)))
    d.polygon([(X(296), cy - W(60)), (X(296), cy + W(60)), (X(372), cy)], fill=255)
    d.line([(X(656), cy), (X(806), cy)], fill=255, width=int(round(stroke)))
    d.polygon([(X(802), cy - W(60)), (X(802), cy + W(60)), (X(876), cy)], fill=255)
    return g


def gradient_image(size):
    tt = (np.arange(size, dtype=float) / (size - 1))[:, None]
    grad = C1[None, :] * (1 - tt) + C2[None, :] * tt
    grad = np.repeat(grad[None, :, :], size, axis=0).astype(np.uint8)
    return Image.fromarray(grad, "RGB")


def compose(full_bleed=False):
    mask = squircle_mask(S) if not full_bleed else Image.new("L", (S, S), 255)
    bg = background()
    glyph = glyph_layer(S)
    grad = gradient_image(S)

    icon = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    if not full_bleed:                     # 传统模式自带投影
        shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
        shadow.putalpha(mask.point(lambda v: int(v * 0.55)))
        shadow = shadow.filter(ImageFilter.GaussianBlur(S * 0.022))
        icon.alpha_composite(shadow, (0, int(S * 0.018)))

    body = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    body.paste(bg, (0, 0), mask)
    icon.alpha_composite(body)

    if not full_bleed:                     # 边缘内高光
        eroded = mask.filter(ImageFilter.MinFilter(5))
        edge = Image.fromarray(np.clip(np.asarray(mask, float) - np.asarray(eroded, float), 0, 255).astype(np.uint8))
        edge = edge.filter(ImageFilter.GaussianBlur(S * 0.003)).point(lambda v: int(v * 0.10))
        rim = Image.new("RGBA", (S, S), (255, 255, 255, 0))
        rim.putalpha(edge)
        icon.alpha_composite(rim)

    # 顶部柔光
    toplight = np.clip(1 - np.abs(np.arange(S)[:, None] - S * 0.02) / (S * 0.30), 0, 1) ** 2
    tl = np.repeat((toplight * 26)[:, :, None], S, axis=1)
    tl_img = Image.fromarray(np.repeat(tl, 3, axis=2).astype(np.uint8)).convert("L")
    tll = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    tll.putalpha(tl_img)
    icon.alpha_composite(tll)

    halo = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    halo.paste(grad, (0, 0), glyph.point(lambda v: int(v * 0.85)))
    halo = halo.filter(ImageFilter.GaussianBlur(S * 0.035))
    halo.putalpha(halo.getchannel("A").point(lambda v: int(v * 0.75)))
    icon.alpha_composite(halo)

    solid = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    solid.paste(grad, (0, 0), glyph)
    icon.alpha_composite(solid)

    sheen = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    sheen.putalpha(glyph.point(lambda v: int(v * 0.22)))
    sheen = sheen.crop((0, 0, S, int(S * 0.46))).filter(ImageFilter.GaussianBlur(S * 0.02))
    icon.alpha_composite(sheen, (0, 0))
    return icon


def fit(mask):
    """把单色字形裁到内容边界后等比填满正方形（留 6% 内边距）。"""
    bbox = mask.getbbox()
    m = mask.crop(bbox)
    side = max(m.size)
    pad = int(side * 0.06)
    out = Image.new("L", (side + 2 * pad, side + 2 * pad), 0)
    out.paste(m, ((out.size[0] - m.size[0]) // 2, (out.size[1] - m.size[1]) // 2))
    return out


def menubar_glyph(px_height):
    """菜单栏字形：⇄ 双向箭头，按 72x52 的宽画布绘制，保证 16pt 高度下箭头够大。"""
    n = 8
    W, H = 72, 52
    g = Image.new("L", (W * n, H * n), 0)
    d = ImageDraw.Draw(g)
    k = n * 1.0
    sw = max(2, int(round(5.2 * k)))
    y1, y2 = 16 * k, 36 * k
    d.line([(4 * k, y1), (54 * k, y1)], fill=255, width=sw)
    d.polygon([(52 * k, y1 - 10 * k), (52 * k, y1 + 10 * k), (68 * k, y1)], fill=255)
    d.line([(18 * k, y2), (68 * k, y2)], fill=255, width=sw)
    d.polygon([(20 * k, y2 - 10 * k), (20 * k, y2 + 10 * k), (4 * k, y2)], fill=255)
    g = g.resize((W, H), Image.LANCZOS)
    scale = px_height / 16.0 / (H / 52.0) * (H / 52.0)
    target_h = px_height
    target_w = int(round(W * target_h / H))
    return g.resize((target_w * 2, target_h * 2), Image.LANCZOS)


def export_icns(icon):
    iconset = os.path.join(OUT, "AppIcon.iconset")
    shutil.rmtree(iconset, ignore_errors=True)
    os.makedirs(iconset, exist_ok=True)
    sizes = [(16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
             (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
             (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
             (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
             (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")]
    for px, name in sizes:
        icon.resize((px, px), Image.LANCZOS).save(os.path.join(iconset, name))
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", os.path.join(OUT, "AppIcon.icns")], check=True)


def export_menubar():
    """16pt 高的宽幅模板图：@1x 72x52 画布下的等比例版本。"""
    for px_h, name in ((16, "MenuBarIcon.png"), (32, "MenuBarIcon@2x.png"), (48, "MenuBarIcon@3x.png")):
        a = menubar_glyph(px_h)
        img = Image.new("RGBA", a.size, (0, 0, 0, 0))
        img.putalpha(a)
        img.save(os.path.join(OUT, name))


def main():
    os.makedirs(OUT, exist_ok=True)
    icon = compose(full_bleed=FULL_BLEED)
    tag = "full" if FULL_BLEED else "rounded"
    icon.save(os.path.join(OUT, f"icon_1024_{tag}.png"))
    export_icns(icon)
    export_menubar()
    print(f"icon: {tag} -> {OUT}/AppIcon.icns")


if __name__ == "__main__":
    main()
