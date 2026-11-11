#!/usr/bin/env python3
"""Draws Clack's app icon: one keycap, in the Graphite identity. Procedural (Pillow),
no third-party art; the legend uses the bundled JetBrains Mono NL (SIL OFL 1.1, which
allows using the font to make images).

    tools/icon/make_icon.py            # writes both candidates into the asset catalog
    tools/icon/make_icon.py --preview  # also writes tools/icon/out/ previews (60 px, 1024 px)

Two candidates:
  prompt  a dark Graphite keycap with a prompt legend: ">" in cap white and a block
          cursor in the signal orange. Clack/Resources/Assets.xcassets/AppIcon (in use).
  esc     the orange Esc keycap with a dark "esc" legend.
          Clack/Resources/Assets.xcassets/AppIcon-Esc (alternate). To swap, set
          ASSETCATALOG_COMPILER_APPICON_NAME to AppIcon-Esc in project.yml (it is
          also bundled as an alternate icon, for UIApplication.setAlternateIconName).

The cap is drawn at 4096 px and scaled down for every size (smooth edges, no alpha).
"""
import json
import pathlib
import sys

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = pathlib.Path(__file__).resolve().parents[2]
ASSETS = ROOT / "Clack/Resources/Assets.xcassets"
FONT = ROOT / "Clack/Resources/Fonts/JetBrainsMonoNL-Bold.ttf"
S = 4096  # working size

# Graphite (Clack/Sources/Design/Palette.swift).
CANVAS_TOP, CANVAS_BOTTOM = (0x24, 0x21, 0x1E), (0x0E, 0x0D, 0x0C)
ACCENT = (0xFF, 0x6A, 0x2C)
CAP_LEGEND = (0xF2, 0xEE, 0xE8)
ON_ACCENT = (0x1A, 0x0D, 0x06)

# iPhone sizes (points x scale) and the App Store size.
SIZES = [("iphone", "20x20", 2), ("iphone", "20x20", 3), ("iphone", "29x29", 2), ("iphone", "29x29", 3),
         ("iphone", "40x40", 2), ("iphone", "40x40", 3), ("iphone", "60x60", 2), ("iphone", "60x60", 3),
         ("ios-marketing", "1024x1024", 1)]


def lerp(a, b, t):
    return tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def vertical_gradient(size, top, bottom):
    w, h = size
    column = Image.new("RGB", (1, h))
    for y in range(h):
        column.putpixel((0, y), lerp(top, bottom, y / max(1, h - 1)))
    return column.resize((w, h))


def rounded_mask(size, box, radius):
    mask = Image.new("L", size, 0)
    ImageDraw.Draw(mask).rounded_rectangle(box, radius=radius, fill=255)
    return mask


def keycap(face_top, face_bottom, wall_top, wall_bottom, legend):
    """The cap seen from the front and a little above: a wide skirt (the side walls)
    with the dished top face inset in it, nearer the back edge."""
    img = vertical_gradient((S, S), CANVAS_TOP, CANVAS_BOTTOM)
    # Skirt: the cap's full footprint.
    sx0, sy0, sx1, sy1 = int(S * 0.12), int(S * 0.14), int(S * 0.88), int(S * 0.88)
    # Soft contact shadow under the cap.
    shadow = Image.new("L", (S, S), 0)
    ImageDraw.Draw(shadow).rounded_rectangle((sx0 + 40, sy0 + 160, sx1 - 40, sy1 + 110), radius=int(S * 0.14), fill=170)
    shadow = shadow.filter(ImageFilter.GaussianBlur(90))
    img = Image.composite(Image.new("RGB", (S, S), (0, 0, 0)), img, shadow)
    skirt = rounded_mask((S, S), (sx0, sy0, sx1, sy1), int(S * 0.14))
    img.paste(vertical_gradient((S, S), wall_top, wall_bottom), (0, 0), skirt)
    # Top face: inset, shifted towards the back, slightly narrower at the front.
    fx0, fy0, fx1, fy1 = int(S * 0.21), int(S * 0.185), int(S * 0.79), int(S * 0.71)
    face = rounded_mask((S, S), (fx0, fy0, fx1, fy1), int(S * 0.10))
    img.paste(vertical_gradient((S, S), face_top, face_bottom), (0, 0), face)
    # Lit back edge of the face (a thin highlight along its top).
    rim = ImageChops.subtract(face, rounded_mask((S, S), (fx0, fy0 + 26, fx1, fy1 + 26), int(S * 0.10)))
    img.paste(lerp(face_top, (255, 255, 255), 0.35), (0, 0), rim.filter(ImageFilter.GaussianBlur(6)))
    legend(ImageDraw.Draw(img), (fx0, fy0, fx1, fy1))
    return img


def prompt_legend(draw, face):
    fx0, fy0, fx1, fy1 = face
    cx, cy = (fx0 + fx1) / 2, (fy0 + fy1) / 2 + S * 0.005
    # ">" as a heavy chevron (drawn, so it is crisp at every size), then a cursor block.
    w = S * 0.072
    x0, x1 = cx - S * 0.16, cx - S * 0.025
    h = S * 0.12
    draw.line([(x0, cy - h), (x1, cy), (x0, cy + h)], fill=CAP_LEGEND, width=int(w), joint="curve")
    for x, y in [(x0, cy - h), (x0, cy + h)]:
        draw.ellipse((x - w / 2, y - w / 2, x + w / 2, y + w / 2), fill=CAP_LEGEND)
    draw.ellipse((x1 - w / 2, cy - w / 2, x1 + w / 2, cy + w / 2), fill=CAP_LEGEND)
    bx0, bx1 = cx + S * 0.04, cx + S * 0.15
    draw.rounded_rectangle((bx0, cy - h, bx1, cy + h), radius=int(S * 0.012), fill=ACCENT)


def esc_legend(draw, face):
    fx0, fy0, fx1, fy1 = face
    font = ImageFont.truetype(str(FONT), int(S * 0.21))
    text = "esc"
    box = draw.textbbox((0, 0), text, font=font)
    w, h = box[2] - box[0], box[3] - box[1]
    cx, cy = (fx0 + fx1) / 2, (fy0 + fy1) / 2
    draw.text((cx - w / 2 - box[0], cy - h / 2 - box[1]), text, font=font, fill=ON_ACCENT)


CANDIDATES = {
    "prompt": dict(set="AppIcon",
                   cap=dict(face_top=(0x50, 0x4A, 0x44), face_bottom=(0x3A, 0x36, 0x32),
                            wall_top=(0x2E, 0x2A, 0x26), wall_bottom=(0x1C, 0x1A, 0x17), legend=prompt_legend)),
    "esc": dict(set="AppIcon-Esc",
                cap=dict(face_top=(0xFF, 0x86, 0x52), face_bottom=(0xFF, 0x6A, 0x2C),
                         wall_top=(0xD4, 0x52, 0x1E), wall_bottom=(0x8C, 0x33, 0x10), legend=esc_legend)),
}


def write_set(name, master):
    folder = ASSETS / f"{name}.appiconset"
    folder.mkdir(parents=True, exist_ok=True)
    for old in folder.glob("*.png"):
        old.unlink()
    images = []
    for idiom, size, scale in SIZES:
        px = round(float(size.split("x")[0]) * scale)
        filename = f"icon-{px}.png"
        master.resize((px, px), Image.LANCZOS).save(folder / filename)
        images.append({"filename": filename, "idiom": idiom, "scale": f"{scale}x", "size": size})
    (folder / "Contents.json").write_text(json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")
    print(folder)


def main():
    out = ROOT / "tools/icon/out"
    for key, spec in CANDIDATES.items():
        master = keycap(**spec["cap"])
        write_set(spec["set"], master)
        if "--preview" in sys.argv:
            out.mkdir(parents=True, exist_ok=True)
            master.resize((1024, 1024), Image.LANCZOS).save(out / f"{key}-1024.png")
            master.resize((60, 60), Image.LANCZOS).save(out / f"{key}-60.png")
            master.resize((40, 40), Image.LANCZOS).save(out / f"{key}-40.png")


if __name__ == "__main__":
    main()
