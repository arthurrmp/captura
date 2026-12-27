#!/usr/bin/env python3
"""Draws the app icon in every size. Needs rsvg-convert (brew install librsvg).

The mark lives on an 18 x 18 grid, the same one as NSImage.capturaMark in
Captura/UI/Design.swift. Small sizes get a thicker C, a wider opening and, at
16 pixels, a plain square in place of the picture.
"""
import math
import pathlib
import subprocess

OUT = pathlib.Path(__file__).parent.parent / "Captura/Assets.xcassets/AppIcon.appiconset"


def tile(x, y, size, r):
    """A square with the smooth corners of macOS."""
    k = (1.528665, 1.08849296, 0.86840694, 0.63149379, 0.37282383, 0.16905956, 0.07491139)
    a, b, c, d, e, f, g = k
    right, bottom = x + size, y + size
    corners = (
        lambda u, v: (right - r * u, y + r * v),
        lambda u, v: (right - r * v, bottom - r * u),
        lambda u, v: (x + r * u, bottom - r * v),
        lambda u, v: (x + r * v, y + r * u),
    )
    path = f"M{x + r * a:.2f},{y}"
    for corner in corners:
        p = lambda u, v: "{:.2f},{:.2f}".format(*corner(u, v))
        path += (f"L{p(a, 0)} C{p(b, 0)} {p(c, 0)} {p(d, g)} C{p(e, f)} {p(f, e)} {p(g, d)}"
                 f" C{p(0, c)} {p(0, b)} {p(0, a)} ")
    return path + "Z"


def c_frame(opening, width):
    end = 9 - opening / 2 - width / 2
    x = 12 + 4 * math.cos(math.asin((6 - end) / 4)) if end < 6 else 16
    start = f"M{x:.3f},{end} " + ("V6 " if end > 6 else "")
    finish = f" V{18 - end}" if end > 6 else ""
    last = f"{x:.3f},{18 - end}" if end < 6 else "16,12"
    return (f'<path d="{start}A4,4 0 0 0 12,2 H6 A4,4 0 0 0 2,6 V12 A4,4 0 0 0 6,16 H12 A4,4 0 0 0 {last}{finish}"'
            f' fill="none" stroke="#fff" stroke-width="{width}" stroke-linecap="round"/>')


def picture(size, radius):
    o = 9 - size / 2
    at = lambda u: o + size * u
    box = f'<rect x="{o}" y="{o}" width="{size}" height="{size}" rx="{radius}"'
    return f'''<clipPath id="picture">{box}/></clipPath><g clip-path="url(#picture)">{box} fill="url(#sky)"/>
<circle cx="{at(.67)}" cy="{at(.36)}" r="{size * .15}" fill="#fff6dd"/>
<path d="M{at(0)},{at(.78)} C{at(.2)},{at(.5)} {at(.38)},{at(.5)} {at(.58)},{at(.68)} S{at(.88)},{at(.76)} {at(1)},{at(.66)} V{at(1)} H{at(0)}Z" fill="#23a094"/></g>'''


def icon(pixels):
    if pixels <= 16:
        scale, mark = 36, c_frame(5.4, 2.5) + '<rect x="5.8" y="5.8" width="6.4" height="6.4" rx="1.4" fill="#5cc3ee"/>'
    elif pixels <= 32:
        scale, mark = 34, c_frame(4.4, 2.2) + picture(7, 1.75)
    else:
        scale, mark = 32, c_frame(4, 1.95) + picture(7, 1.75)
    body, origin = tile(100, 100, 824, 186), 512 - 9 * scale
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><defs>
<linearGradient id="graphite" x2="0" y2="1"><stop stop-color="#3a3c43"/><stop offset="1" stop-color="#1a1b1f"/></linearGradient>
<linearGradient id="rim" x2="0" y2="1"><stop stop-color="#fff" stop-opacity=".38"/><stop offset=".35" stop-color="#fff" stop-opacity=".06"/><stop offset="1" stop-color="#fff" stop-opacity=".12"/></linearGradient>
<linearGradient id="sky" x2="0" y2="1"><stop stop-color="#2b8fd6"/><stop offset=".5" stop-color="#8fdbe6"/><stop offset=".8" stop-color="#ffe0a6"/></linearGradient>
<filter id="shadow" x="-20%" y="-20%" width="140%" height="140%"><feDropShadow dx="0" dy="12" stdDeviation="14" flood-opacity=".35"/></filter></defs>
<path d="{body}" fill="url(#graphite)" filter="url(#shadow)"/><path d="{body}" fill="none" stroke="url(#rim)" stroke-width="4"/>
<g transform="translate({origin + .15 * scale} {origin}) scale({scale})">{mark}</g></svg>'''


for pixels in (16, 32, 64, 128, 256, 512, 1024):
    subprocess.run(["rsvg-convert", "-w", str(pixels), "-h", str(pixels), "-o", str(OUT / f"icon_{pixels}.png")],
                   input=icon(pixels).encode(), check=True)
