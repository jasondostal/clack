#!/usr/bin/env python3
"""Checks a predict-* screenshot (tools/shots/shoot.sh) to the pixel.

The demo prints "demo:~$ echo predicted text" for real, then types the same line
again, which is drawn by the prediction overlay. This finds the predicted cursor
(the only caret-coloured block), takes its text row and the row two above it (the
real copy), and compares them pixel by pixel left of the cursor, searching small
vertical/horizontal shifts. It also counts caret-coloured pixels anywhere else
on the cursor's row (a stray second caret).

    tools/shots/align.py tools/shots/out/predict-portrait.png [--flagged]

Needs numpy and Pillow.
"""
import sys

import numpy as np
from PIL import Image

CARET = np.array([102, 217, 143])  # TerminalViewRepresentable's caretColor

path = sys.argv[1]
flagged = "--flagged" in sys.argv
rgb = np.asarray(Image.open(path).convert("RGB")).astype(int)
gray = rgb.mean(axis=2)

caret = (np.abs(rgb - CARET).sum(axis=2) < 40)
ys, xs = np.nonzero(caret)
if len(ys) == 0:
    sys.exit("no caret-coloured pixels: predicted cursor not shown")
# The predicted cursor: the bottom-most solid block of caret colour (the test screen's
# colour cube has a cell of nearly the same green higher up).
rows_with = np.bincount(ys, minlength=rgb.shape[0])
cy1 = int(np.nonzero(rows_with > 5)[0].max()) + 1
cy0 = cy1
while cy0 > 0 and rows_with[cy0 - 1] > 5:
    cy0 -= 1
block = caret[cy0:cy1]
cx = np.nonzero(block.any(axis=0))[0]
cx0, cx1 = int(cx.min()), int(cx.max()) + 1
cell_h = cy1 - cy0
print(f"predicted cursor block x {cx0}..{cx1} y {cy0}..{cy1} (cell {cx1 - cx0}x{cell_h} px)")

# SwiftTerm's own caret would be on this same row, at the end of the real text.
stray = caret[cy0:cy1].copy()
stray[:, cx0:cx1] = False
print(f"caret-coloured pixels on the cursor's row outside the predicted cursor: {int(stray.sum())}")

# Real copy two rows up; compare left of the cursor, a little inset at the left edge.
x0, x1 = 4, cx0 - 1
a_y0 = cy0 - 2 * cell_h
best = None
for dy in range(-4, 5):
    for dx in range(-3, 4):
        a = gray[a_y0 + dy:cy0 - cell_h + dy, x0 + dx:x1 + dx]
        b = gray[cy0:cy1, x0:x1]
        d = np.abs(a - b)
        if flagged:
            # The underline is not in the real copy: compare above the underline band.
            d = d[: int(cell_h * 0.78)]
        score = d.sum()
        if best is None or score < best[0]:
            best = (score, dy, dx, int(d.max()), int((d > 8).sum()), d.size)
score, dy, dx, worst, differing, size = best
print(f"best match: shift dy={dy} dx={dx} px, max diff {worst}, pixels differing >8: {differing} of {size}")
ok = dy == 0 and dx == 0 and differing == 0 and not stray.any()
print("ALIGNED, ONE CARET" if ok else "NOT OK")
