#!/usr/bin/env python3
"""Side-by-side palette comparison sheets from tools/shots/out/ (run by shoot.sh).

    tools/shots/compare.py tools/shots/out

Writes compare-hosts-terminal.png (hosts, empty state, terminal, connecting),
compare-editor-keys.png (editor states, plus the key row cropped at full size in
every state), palette A on the left of each pair, B on the right, and
compare-phase2.png (the panels restyled in phase 2, the terminal colour schemes,
the prediction indicator's three states, the key row before and after, and the app
icon candidates at small and large size). Needs Pillow (and numpy, to find the key
row).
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


# ---------------------------------------------------------------- phase 2 sheet

ICONS = ROOT / "Clack/Resources/Assets.xcassets"


def label(im, text, size=30, pad=56):
    width = max(im.width, round(ImageDraw.Draw(im).textlength(text, font=font(size))) + 8)
    out = Image.new("RGB", (width, im.height + pad), BG)
    ImageDraw.Draw(out).text((0, 8), text, font=font(size), fill=DIM)
    out.paste(im, (0, pad))
    return out


def row(images, gap=28):
    width = sum(i.width for i in images) + gap * (len(images) - 1)
    height = max(i.height for i in images)
    out = Image.new("RGB", (width, height), BG)
    x = 0
    for im in images:
        out.paste(im, (x, 0))
        x += im.width + gap
    return out


def column(images, gap=48):
    width = max(i.width for i in images)
    height = sum(i.height for i in images) + gap * (len(images) - 1)
    out = Image.new("RGB", (width, height), BG)
    y = 0
    for im in images:
        out.paste(im, (0, y))
        y += im.height + gap
    return out


def heading(text, width):
    out = Image.new("RGB", (width, 90), BG)
    ImageDraw.Draw(out).text((0, 24), text, font=font(40), fill=INK)
    return out


def bar_right(im):
    """The session bar's right end (paste, keyboard, prediction bolt), 3x."""
    w, h = im.size
    crop = im.crop((w - 420, 30, w - 20, 150))
    return crop.resize((crop.width * 2, crop.height * 2), Image.LANCZOS)


def colour_lines(im):
    """The test screen's colour swatches and coloured words, full size."""
    return im.crop((0, 180, im.width, 1300))


def icon(name, px, show):
    im = Image.open(ICONS / f"{name}.appiconset/icon-{px}.png").convert("RGB")
    return im.resize((show, show), Image.NEAREST if show > px else Image.LANCZOS)


H = 1100
panels = ["hostkey-new", "hostkey-changed", "hostkey-changed-confirm", "password-retry", "password-prompt",
          "quick-connect", "quick-connect-bad", "known-hosts", "known-hosts-forget", "keys", "keys-delete",
          "key-import-bad", "key-import-filled", "save-offer", "hosts-reorder", "hosts-delete",
          "settings-switched", "hostkey-changed-xl"]
tiles = [label(scaled(shot(f"{p}-{name}"), H), f"{p.upper()}  {name}") for name in panels for p in "ab"]
panel_rows = [row(tiles[i:i + 8]) for i in range(0, len(tiles), 8)]

schemes = row([label(scaled(shot(f"{p}-terminal-keyboard-down"), H), f"{p.upper()}  terminal, keyboard down")
               for p in "ab"]
              + [label(colour_lines(shot(f"{p}-terminal-keyboard-down")).resize((660, 560)), f"{p.upper()}  colours, 1:2")
                 for p in "ab"]
              + [label(scaled(shot(f"{p}-selection"), H), f"{p.upper()}  selection") for p in "ab"])

states = []
for p in "ab":
    for state, name in [("off", "predict-off"), ("armed", "predict-armed"), ("covering", "predict-portrait")]:
        states.append(label(bar_right(shot(f"{p}-{name}")), f"{p.upper()}  {state}"))
indicator = row(states)

keyrows = stack([("A  default: 44 pt keys, keyboard key in the bar", key_row(shot("a-terminal"), "a")),
                 ("A  phase 1: 40 pt keys, hide key in the row", key_row(shot("a-keys-classic"), "a")),
                 ("B  default", key_row(shot("b-terminal"), "b"))], label_width=900)

terminal_states = row([label(scaled(shot(f"a-{name}"), H), f"A  {name}") for name in
                       ["terminal", "pinch", "paste-confirm", "link-confirm"]]
                      + [label(scaled(shot(f"b-{name}"), H), f"B  {name}") for name in
                         ["terminal-landscape", "predict-pinched"]])

icons = row([label(icon("AppIcon", 1024, 520), "chosen: AppIcon (prompt), 1024 px"),
             label(icon("AppIcon", 120, 120), "60 pt @2x"),
             label(icon("AppIcon", 120, 60), "60 px"),
             label(icon("AppIcon-Esc", 1024, 520), "alternate: AppIcon-Esc, 1024 px"),
             label(icon("AppIcon-Esc", 120, 120), "60 pt @2x"),
             label(icon("AppIcon-Esc", 120, 60), "60 px")], gap=60)

parts = [("Restyled panels (A graphite, B slate)", column(panel_rows)),
         ("Terminal colour schemes", schemes),
         ("Prediction indicator: off / armed / covering (session bar, right end, 2x)", indicator),
         ("Key row", keyrows),
         ("Terminal: pinch readout, paste and link confirmations, landscape, predictions after a pinch", terminal_states),
         ("App icon candidates", icons)]
width = max(img.width for _, img in parts) + 80
blocks = []
for title, img in parts:
    blocks.append(heading(title, width))
    blocks.append(img)
sheet_img = column(blocks, gap=28)
out = Image.new("RGB", (sheet_img.width + 80, sheet_img.height + 160), BG)
ImageDraw.Draw(out).text((40, 34), "Clack design phase 2", font=font(52), fill=INK)
out.paste(sheet_img, (40, 120))
out.save(OUT / "compare-phase2.png")
print(OUT / "compare-phase2.png")
