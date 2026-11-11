#!/usr/bin/env python3
"""Side-by-side palette comparison sheets from tools/shots/out/ (run by shoot.sh).

    tools/shots/compare.py tools/shots/out

Writes compare-hosts-terminal.png (hosts, empty state, terminal, connecting) and
compare-editor-keys.png (editor states, plus the key row cropped at full size in
every state), palette A on the left of each pair, B on the right. Needs Pillow
(and numpy, to find the key row).
"""
import pathlib
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFont

OUT = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "tools/shots/out")
ROOT = pathlib.Path(__file__).resolve().parents[2]
FONT = ROOT / "Clack/Resources/Fonts/JetBrainsMonoNL-SemiBold.ttf"
BG = (24, 24, 24)
INK = (235, 232, 226)
DIM = (150, 146, 140)
PLATES = {"a": (0x16, 0x14, 0x12), "b": (0x11, 0x18, 0x20)}
NAMES = {"a": "A  graphite / signal orange", "b": "B  slate / sky blue"}


def font(size):
    try:
        return ImageFont.truetype(str(FONT), size)
    except OSError:
        return ImageFont.load_default()


def shot(name):
    return Image.open(OUT / f"{name}.png").convert("RGB")


def scaled(im, height):
    return im.resize((round(im.width * height / im.height), height), Image.LANCZOS)


def key_row(im, palette):
    """The accessory row: the longest run of rows whose left edge is the plate colour."""
    a = np.asarray(im).astype(int)
    match = np.abs(a[:, 6] - np.array(PLATES[palette])).sum(axis=1) < 6
    best, start = (0, 0), None
    for y, m in enumerate(list(match) + [False]):
        if m and start is None:
            start = y
        elif not m and start is not None:
            if y - start > best[1] - best[0]:
                best = (start, y)
            start = None
    y0, y1 = best
    return im.crop((0, max(0, y0 - 6), im.width, min(im.height, y1 + 6)))


def sheet(title, columns, height, path, extra=None):
    """columns: [(caption, image)] laid out left to right; extra: image under them."""
    gap, pad, head = 28, 40, 120
    ims = [scaled(im, height) for _, im in columns]
    width = sum(i.width for i in ims) + gap * (len(ims) - 1) + 2 * pad
    total = head + 60 + height + pad
    if extra is not None:
        extra = extra if extra.width <= width - 2 * pad else scaled(extra, round(extra.height * (width - 2 * pad) / extra.width))
        total += extra.height + pad
    out = Image.new("RGB", (width, total), BG)
    draw = ImageDraw.Draw(out)
    draw.text((pad, 34), title, font=font(46), fill=INK)
    x = pad
    for (caption, _), im in zip(columns, ims):
        draw.text((x, head + 8), caption, font=font(28), fill=DIM)
        out.paste(im, (x, head + 60))
        x += im.width + gap
    if extra is not None:
        out.paste(extra, (pad, head + 60 + height + pad))
    out.save(path)
    print(path)


def stack(rows, gap=24, label_width=640):
    """rows: [(label, image)] stacked, label on the left."""
    width = label_width + max(im.width for _, im in rows)
    height = sum(im.height for _, im in rows) + gap * (len(rows) - 1)
    out = Image.new("RGB", (width, height), BG)
    draw = ImageDraw.Draw(out)
    y = 0
    for label, im in rows:
        draw.text((0, y + im.height // 2 - 18), label, font=font(30), fill=DIM)
        out.paste(im, (label_width, y))
        y += im.height + gap
    return out


pairs = lambda name: [(f"{NAMES[p][:1]}  {name}", shot(f"{p}-{name}")) for p in "ab"]

sheet("Clack palettes: hosts and terminal   (left of each pair A graphite, right B slate)",
      pairs("hosts") + pairs("hosts-empty") + pairs("terminal") + pairs("connecting"),
      1300, OUT / "compare-hosts-terminal.png")

keys = []
for p in "ab":
    for state, label in [("keys-pressed", "pipe held"), ("keys-latched", "ctrl one-shot, left held"),
                         ("keys-locked", "ctrl locked"), ("keys-strip", "strip scrolled")]:
        keys.append((f"{p.upper()}  {label}", key_row(shot(f"{p}-{state}"), p)))
sheet("Clack palettes: host editor and key row   (left of each pair A graphite, right B slate)",
      pairs("editor-error") + pairs("editor-mosh") + pairs("ended"),
      1300, OUT / "compare-editor-keys.png", extra=stack(keys))
