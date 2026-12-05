#!/usr/bin/env python3
"""
Generates ApexAgent/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png.

A brass layered apex on an obsidian plate: the OLED/burnished-metal palette the
app UI uses. Pure stdlib (zlib + struct), no Pillow, deterministic output, so the
icon can be regenerated in CI or on any machine.

    python3 tools/make_app_icon.py
"""
import math, struct, zlib

SIZE, SS = 1024, 2
W = SIZE * SS

BRASS_HI = (247, 222, 138)
BRASS    = (201, 162, 39)
BRASS_LO = (128, 97, 18)
INK_TOP  = (24, 28, 35)
INK_BOT  = (9, 11, 14)
BLACK    = (5, 6, 8)

def clamp(v, lo=0.0, hi=1.0):
    return lo if v < lo else hi if v > hi else v

def lerp(a, b, t):
    t = clamp(t)
    return (a[0] + (b[0]-a[0])*t, a[1] + (b[1]-a[1])*t, a[2] + (b[2]-a[2])*t)

def add(base, color, amount):
    """Screen-ish additive blend, amount 0..1."""
    amount = clamp(amount)
    return (base[0] + (color[0]-base[0])*amount,
            base[1] + (color[1]-base[1])*amount,
            base[2] + (color[2]-base[2])*amount)

def sd_round_rect(px, py, cx, cy, hw, hh, r):
    qx = abs(px-cx) - (hw-r)
    qy = abs(py-cy) - (hh-r)
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - r

def triangle_vertices(cx, cy, r):
    h = r * 1.7320508 * 0.5
    return [(cx, cy-r), (cx-h, cy+r*0.5), (cx+h, cy+r*0.5)]

def inside_convex(px, py, verts):
    pos = neg = False
    n = len(verts)
    for i in range(n):
        ax, ay = verts[i]
        bx, by = verts[(i+1) % n]
        cr = (bx-ax)*(py-ay) - (by-ay)*(px-ax)
        if cr > 0: pos = True
        elif cr < 0: neg = True
        if pos and neg:
            return False
    return True

def dist_to_edges(px, py, verts):
    best = 1e9
    n = len(verts)
    for i in range(n):
        ax, ay = verts[i]
        bx, by = verts[(i+1) % n]
        ex, ey = bx-ax, by-ay
        wx, wy = px-ax, py-ay
        t = clamp((wx*ex + wy*ey) / (ex*ex + ey*ey))
        best = min(best, math.hypot(wx-ex*t, wy-ey*t))
    return best

CENTER = SIZE * 0.5
PLATE_H = SIZE * 0.328
PLATE_R = SIZE * 0.086
TRI_R   = SIZE * 0.205
TRI_CY  = SIZE * 0.492
VERTS = triangle_vertices(CENTER, TRI_CY, TRI_R)

def shade(x, y):
    # ── background: deep OLED with a brass vignette glow behind the plate ──
    d_center = math.hypot(x-CENTER, y-CENTER) / (SIZE*0.62)
    color = lerp((17, 20, 26), BLACK, clamp(d_center**0.75))
    glow = clamp(1.0 - math.hypot(x-CENTER, y-CENTER) / (SIZE*0.50))
    color = add(color, BRASS_LO, 0.16 * glow*glow)

    plate_d = sd_round_rect(x, y, CENTER, CENTER, PLATE_H, PLATE_H, PLATE_R)

    # soft contact shadow
    if plate_d > 0 and plate_d < SIZE*0.030:
        k = 1.0 - plate_d/(SIZE*0.030)
        color = add(color, (0, 0, 0), 0.55*k*k)

    if plate_d >= 0:
        return color

    # ── plate body: obsidian glass ──
    t = clamp((y - (CENTER-PLATE_H)) / (2*PLATE_H))
    body = lerp(INK_TOP, INK_BOT, t**0.85)
    # top-left sheen
    sheen = clamp(1.0 - (math.hypot(x-CENTER*0.78, y-CENTER*0.72)
                         - SIZE*0.10) / (SIZE*0.46))
    body = add(body, (58, 66, 80), 0.30 * sheen*sheen)
    # bottom brass reflection
    body = add(body, BRASS_LO, 0.16 * clamp((t-0.55)/0.45)**2)

    # ── brass frame: brightest at the top-left, fading at the bottom-right ──
    edge = -plate_d
    if edge < SIZE*0.0068:
        ang = math.atan2(y-CENTER*0.72, x-CENTER*0.86)
        lit = 0.55 + 0.45*math.cos(ang + 2.30)
        frame = lerp(BRASS_LO, BRASS_HI, clamp(lit))
        k = clamp(edge / (SIZE*0.0068))
        body = add(body, frame, 0.95 * (1.0 - k*0.55))
    # inner hairline
    inner = sd_round_rect(x, y, CENTER, CENTER, PLATE_H-SIZE*0.024,
                          PLATE_H-SIZE*0.024, PLATE_R-SIZE*0.020)
    if abs(inner) < SIZE*0.0013:
        body = add(body, BRASS, 0.30)

    # ── apex triangle: brass monolith with a glow ──
    tri_d = dist_to_edges(x, y, VERTS)
    tri_in = inside_convex(x, y, VERTS)

    if not tri_in and tri_d < SIZE*0.045:
        bloom = (1.0 - tri_d/(SIZE*0.045))**2.2
        body = add(body, BRASS, 0.34 * bloom)

    if tri_in:
        ty = clamp((y - (TRI_CY-TRI_R)) / (TRI_R*1.5))
        face = lerp(BRASS_HI, BRASS, clamp(ty*1.15))
        face = lerp(face, BRASS_LO, clamp((ty-0.62)/0.38))
        # facet shading: left plane catches light, right plane falls away
        fx = (x - CENTER) / (TRI_R*1.05)
        face = add(face, (255, 248, 220), 0.22 * clamp(-fx))
        face = add(face, (60, 44, 6),        0.55 * clamp(fx))
        body = face

        # Memory strata: three thin graphite bands cutting the monolith.
        # Widths taper toward the apex so the layers look like a stack.
        for i, ly in enumerate((0.462, 0.517, 0.568)):
            half = SIZE*(0.0034 - i*0.0004)
            line_d = abs(y - SIZE*ly)
            if line_d < half:
                k = 1.0 - line_d/half
                body = add(body, (10, 12, 15), 0.86*k)

        # Apex slit: a narrow vertical light seam just under the peak.
        if y > TRI_CY - TRI_R*0.70 and y < TRI_CY - TRI_R*0.36:
            seam = abs(x - CENTER)
            if seam < SIZE*0.0022:
                body = add(body, (255, 249, 226),
                           0.55*(1.0 - seam/(SIZE*0.0022)))

        # crisp rim
        if tri_d < SIZE*0.0045:
            k = 1.0 - tri_d/(SIZE*0.0045)
            body = add(body, (255, 246, 214), 0.75*k)

    return body

print("rasterising", W, "x", W)
rows = []
for yy in range(SIZE):
    row = bytearray()
    for xx in range(SIZE):
        r = g = b = 0.0
        for sy in range(SS):
            for sx in range(SS):
                c = shade((xx*SS + sx + 0.5)/SS, (yy*SS + sy + 0.5)/SS)
                r += c[0]; g += c[1]; b += c[2]
        n = SS*SS
        row += bytes((int(r/n+0.5), int(g/n+0.5), int(b/n+0.5)))
    rows.append(bytes(row))
    if yy % 256 == 0: print("  row", yy)

raw = b"".join(b"\x00" + r for r in rows)
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag+data) & 0xFFFFFFFF)
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(raw, 9))
       + chunk(b"IEND", b""))
import os
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.join(
    ROOT, "ApexAgent", "Resources", "Assets.xcassets", "AppIcon.appiconset", "icon-1024.png"
)
open(out, "wb").write(png)
print("wrote", len(png), "bytes")
