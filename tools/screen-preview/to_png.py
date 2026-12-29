"""Lays the page dumps of preview.cpp (stdin) out as one PNG. Needs pillow."""
import sys

from PIL import Image

COLUMNS, BORDER, GAP = 2, 8, 12
pages, lines = [], sys.stdin.read().split("\n")
i = 0
while i < len(lines) and lines[i].startswith("page "):
    _, _, w, h = lines[i].split()
    w, h = int(w), int(h)
    img = Image.new("RGB", (w, h), (8, 10, 14))
    img.putdata([(205, 235, 255) if c == "1" else (8, 10, 14) for row in lines[i + 1:i + 1 + h] for c in row])
    scale = 3 if w <= 128 else 1
    pages.append(img.resize((w * scale, h * scale), Image.NEAREST))
    i += 1 + h
w, h = pages[0].size
cw, ch = w + 2 * BORDER + GAP, h + 2 * BORDER + GAP
rows = (len(pages) + COLUMNS - 1) // COLUMNS
sheet = Image.new("RGB", (COLUMNS * cw + GAP, rows * ch + GAP), (240, 242, 244))
for n, img in enumerate(pages):
    x, y = GAP + n % COLUMNS * cw, GAP + n // COLUMNS * ch
    sheet.paste((8, 10, 14), (x, y, x + w + 2 * BORDER, y + h + 2 * BORDER))
    sheet.paste(img, (x + BORDER, y + BORDER))
sheet.save(sys.argv[1])
