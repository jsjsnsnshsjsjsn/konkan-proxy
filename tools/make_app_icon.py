#!/usr/bin/env python3
"""
Generates the complete iOS app icon set for ApexAgent.

A brass layered apex on an obsidian plate — the OLED/burnished-metal palette
the app UI uses.

Why this script exists
──────────────────────
The icon must satisfy four things that `actool` is strict about, and getting
any one wrong makes Xcode silently fall back to the placeholder grid icon:

  1. **sRGB colour space.** A PNG with no `sRGB`/`iCCP` chunk has an unknown
     colour space. actool cannot convert it to Display P3, warns once in the
     build log, and skips icon generation. The app then shows the grey
     blueprint placeholder. This script always writes an `sRGB` chunk.
  2. **No alpha.** iOS rejects transparency in the marketing icon.
     We emit colour type 2 (truecolour, no alpha).
  3. **Explicit 8-bit depth.**
  4. **Every size iOS asks for**, not only 1024. Modern Xcode accepts a single
     universal 1024, but the full legacy set removes all doubt on older
     toolchains.

Everything is pure stdlib (zlib + struct): no Pillow, no network, deterministic
output, so the icons can be regenerated in CI or on any machine.

    python3 tools/make_app_icon.py
"""

from __future__ import annotations

import json
import math
import os
import struct
import zlib

SIZE, SS = 1024, 2

BRASS_HI = (247, 222, 138)
BRASS = (201, 162, 39)
BRASS_LO = (128, 97, 18)
INK_TOP = (24, 28, 35)
INK_BOT = (9, 11, 14)
BLACK = (5, 6, 8)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ICONSET = os.path.join(
    ROOT, "ApexAgent", "Resources", "Assets.xcassets", "AppIcon.appiconset"
)


# ────────────────────────────────────────────────────────────── rasteriser ──


def clamp(v, lo=0.0, hi=1.0):
    return lo if v < lo else hi if v > hi else v


def lerp(a, b, t):
    t = clamp(t)
    return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t)


def add(base, color, amount):
    amount = clamp(amount)
    return (
        base[0] + (color[0] - base[0]) * amount,
        base[1] + (color[1] - base[1]) * amount,
        base[2] + (color[2] - base[2]) * amount,
    )


def sd_round_rect(px, py, cx, cy, hw, hh, r):
    qx = abs(px - cx) - (hw - r)
    qy = abs(py - cy) - (hh - r)
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - r


def triangle_vertices(cx, cy, r):
    h = r * 1.7320508 * 0.5
    return [(cx, cy - r), (cx - h, cy + r * 0.5), (cx + h, cy + r * 0.5)]


def inside_convex(px, py, verts):
    pos = neg = False
    for i in range(len(verts)):
        ax, ay = verts[i]
        bx, by = verts[(i + 1) % len(verts)]
        cross = (bx - ax) * (py - ay) - (by - ay) * (px - ax)
        if cross > 0:
            pos = True
        elif cross < 0:
            neg = True
        if pos and neg:
            return False
    return True


def dist_to_edges(px, py, verts):
    best = 1e9
    for i in range(len(verts)):
        ax, ay = verts[i]
        bx, by = verts[(i + 1) % len(verts)]
        ex, ey = bx - ax, by - ay
        wx, wy = px - ax, py - ay
        t = clamp((wx * ex + wy * ey) / (ex * ex + ey * ey))
        best = min(best, math.hypot(wx - ex * t, wy - ey * t))
    return best


CENTER = SIZE * 0.5
# Vertically centred: the triangle spans TRI_CY-1.0·R (apex) to TRI_CY+0.5·R
# (base), so this leaves an equal margin above and below.
TRI_R = SIZE * 0.300
TRI_CY = SIZE * 0.545
VERTS = triangle_vertices(CENTER, TRI_CY, TRI_R)


def shade(x, y):
    """Full-bleed obsidian field with a luminous brass apex.

    No inset plate: iOS applies its own rounded mask, so a bordered badge
    reads as a shrunken sticker next to other home-screen icons. Filling the
    canvas keeps the mark bold at 60 pt.
    """
    nx = (x - CENTER) / SIZE
    ny = (y - CENTER) / SIZE
    radial = math.hypot(nx, ny)

    # 1 · background: deep OLED, lit from behind the emblem
    color = lerp((26, 31, 40), BLACK, clamp((radial - 0.05) / 0.62) ** 0.8)
    glow = clamp(1.0 - radial / 0.55)
    color = add(color, BRASS_LO, 0.22 * glow * glow)
    # fine vertical sheen across the top third
    color = add(color, (70, 80, 96), 0.10 * clamp((0.30 - ny) / 0.60) ** 2)

    # 2 · volumetric bloom around the triangle
    tri_d = dist_to_edges(x, y, VERTS)
    tri_in = inside_convex(x, y, VERTS)

    if not tri_in and tri_d < SIZE * 0.10:
        bloom = (1.0 - tri_d / (SIZE * 0.10)) ** 2.6
        color = add(color, BRASS, 0.42 * bloom)

    if not tri_in:
        return color

    # 3 · the triangle face: brushed brass, lit from the upper left
    ty = clamp((y - (TRI_CY - TRI_R)) / (TRI_R * 1.62))
    face = lerp(BRASS_HI, BRASS, clamp(ty * 1.05))
    face = lerp(face, BRASS_LO, clamp((ty - 0.58) / 0.42))
    fx = (x - CENTER) / (TRI_R * 1.06)
    face = add(face, (255, 250, 226), 0.26 * clamp(-fx))
    face = add(face, (52, 38, 4), 0.60 * clamp(fx))
    color = face

    # 4 · memory strata — three graphite bands, tapering toward the apex
    for i, fraction in enumerate((0.455, 0.545, 0.625)):
        half = SIZE * (0.0062 - i * 0.0009)
        line_d = abs(y - SIZE * fraction)
        if line_d < half:
            k = 1.0 - line_d / half
            color = add(color, (12, 14, 18), 0.90 * k)

    # 5 · apex light seam
    if TRI_CY - TRI_R * 0.62 < y < TRI_CY - TRI_R * 0.30:
        seam = abs(x - CENTER)
        half = SIZE * 0.0030
        if seam < half:
            color = add(color, (255, 252, 236), 0.70 * (1.0 - seam / half))

    # 6 · crisp rim light so the silhouette survives at 20 pt
    if tri_d < SIZE * 0.0060:
        k = 1.0 - tri_d / (SIZE * 0.0060)
        color = add(color, (255, 248, 220), 0.80 * k)

    return color


def render_master() -> list[bytes]:
    """Returns SIZE rows of RGB bytes at the master resolution."""
    print(f"rasterising {SIZE}x{SIZE} at {SS}x supersampling…")
    rows: list[bytes] = []
    for y in range(SIZE):
        row = bytearray()
        for x in range(SIZE):
            r = g = b = 0.0
            for sy in range(SS):
                for sx in range(SS):
                    c = shade((x * SS + sx + 0.5) / SS, (y * SS + sy + 0.5) / SS)
                    r += c[0]
                    g += c[1]
                    b += c[2]
            n = SS * SS
            row += bytes((int(r / n + 0.5), int(g / n + 0.5), int(b / n + 0.5)))
        rows.append(bytes(row))
        if y % 256 == 0:
            print(f"  row {y}")
    return rows


# ──────────────────────────────────────────────────────────────── downscale ──


def downscale(rows: list[bytes], src: int, dst: int) -> list[bytes]:
    """Box-filter (area average) downscale. Good enough for icons, and it is
    exactly what a naive nearest-neighbour resize gets wrong at 20×20."""
    if dst == src:
        return rows
    scale = src / dst
    out: list[bytes] = []
    for y in range(dst):
        y0 = int(y * scale)
        y1 = max(y0 + 1, int((y + 1) * scale))
        acc = [0, 0, 0]
        row = bytearray()
        for x in range(dst):
            x0 = int(x * scale)
            x1 = max(x0 + 1, int((x + 1) * scale))
            r = g = b = 0
            count = 0
            for yy in range(y0, min(y1, src)):
                srcrow = rows[yy]
                for xx in range(x0, min(x1, src)):
                    i = xx * 3
                    r += srcrow[i]
                    g += srcrow[i + 1]
                    b += srcrow[i + 2]
                    count += 1
            count = count or 1
            row += bytes((r // count, g // count, b // count))
        out.append(bytes(row))
    return out


# ───────────────────────────────────────────────────────────────────── PNG ──


def chunk(tag: bytes, data: bytes) -> bytes:
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    )


def write_png(path: str, rows: list[bytes], size: int) -> None:
    raw = b"".join(b"\x00" + r for r in rows)
    png = (
        b"\x89PNG\r\n\x1a\n"
        # 8-bit, colour type 2 (RGB, no alpha), no interlace
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
        # THE critical chunk: declares the colour space as sRGB (perceptual).
        # Without it actool treats the colour space as unknown and skips the
        # icon, which is what produces the grey placeholder on the home screen.
        + chunk(b"sRGB", b"\x00")
        # Standard sRGB transfer function, for readers that want it explicit.
        + chunk(b"gAMA", struct.pack(">I", 45455))
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )
    with open(path, "wb") as handle:
        handle.write(png)


# ─────────────────────────────────────────────────────────────────── sizes ──

# Every size iOS can ask for. `scale` is used to compose the filename.
IOS_SIZES = [
    ("20x20", 1, 20, "iphone"),
    ("20x20", 2, 40, "iphone"),
    ("20x20", 3, 60, "iphone"),
    ("29x29", 1, 29, "iphone"),
    ("29x29", 2, 58, "iphone"),
    ("29x29", 3, 87, "iphone"),
    ("40x40", 1, 40, "iphone"),
    ("40x40", 2, 80, "iphone"),
    ("40x40", 3, 120, "iphone"),
    ("60x60", 2, 120, "iphone"),
    ("60x60", 3, 180, "iphone"),
    ("20x20", 1, 20, "ipad"),
    ("20x20", 2, 40, "ipad"),
    ("29x29", 1, 29, "ipad"),
    ("29x29", 2, 58, "ipad"),
    ("40x40", 1, 40, "ipad"),
    ("40x40", 2, 80, "ipad"),
    ("76x76", 1, 76, "ipad"),
    ("76x76", 2, 152, "ipad"),
    ("83.5x83.5", 2, 167, "ipad"),
]


def main() -> None:
    os.makedirs(ICONSET, exist_ok=True)

    master = render_master()
    cache: dict[int, list[bytes]] = {SIZE: master}

    images = []
    written = 0

    for label, scale, pixels, idiom in IOS_SIZES:
        if pixels not in cache:
            cache[pixels] = downscale(master, SIZE, pixels)
        name = f"icon-{pixels}.png"
        write_png(os.path.join(ICONSET, name), cache[pixels], pixels)
        images.append(
            {
                "filename": name,
                "idiom": idiom,
                "scale": f"{scale}x",
                "size": label,
            }
        )
        written += 1

    # Marketing icon: single 1024 entry, the modern form Xcode 14+ expects.
    name = "icon-1024.png"
    write_png(os.path.join(ICONSET, name), master, SIZE)
    images.append(
        {
            "filename": name,
            "idiom": "universal",
            "platform": "ios",
            "size": "1024x1024",
        }
    )
    written += 1

    contents = {"images": images, "info": {"author": "apexagent", "version": 1}}
    with open(os.path.join(ICONSET, "Contents.json"), "w") as handle:
        json.dump(contents, handle, indent=2)
        handle.write("\n")

    print(f"\nwrote {written} PNG files + Contents.json to {ICONSET}")


if __name__ == "__main__":
    main()
