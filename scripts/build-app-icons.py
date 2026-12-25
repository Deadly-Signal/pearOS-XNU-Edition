#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Generate missing per-app icons (AppIcon.icns + AppIcon.png).

Most upstream pearOS-apps bundles declare CFBundleIconFile=AppIcon but ship
no artwork (ICON="" in their bsd.manifest), so the Dock and Finder showed
blank tiles for them.  This tool scans a staged tree for *.app bundles and,
for every bundle without an AppIcon, draws a Tahoe-style icon from scratch
with cairo: a continuous-corner (squircle) tile with the reference gradient
and a simple centred glyph.  Colours/placements were measured from the
pearOS-bsd desktop reference screenshot (icon tile corners at 1x).

Usage: build-app-icons.py ROOT [--check]
  ROOT    tree to scan (every *.app below it)
  --check print the bundles that would still lack an icon, exit 1 if any
"""
import io
import json
import math
import plistlib
import struct
import sys
from pathlib import Path

import cairo
from PIL import Image

W = 1024.0


def _squircle(c, x, y, w, h, n=5.0):
    cx, cy, a, b = x + w / 2, y + h / 2, w / 2, h / 2
    c.new_sub_path()
    for i in range(0, 361, 3):
        t = math.radians(i)
        ct, st = math.cos(t), math.sin(t)
        px = cx + a * math.copysign(abs(ct) ** (2 / n), ct)
        py = cy + b * math.copysign(abs(st) ** (2 / n), st)
        (c.move_to if i == 0 else c.line_to)(px, py)
    c.close_path()


def _rrect(c, x, y, w, h, r):
    c.new_sub_path()
    c.arc(x + w - r, y + r, r, -math.pi / 2, 0)
    c.arc(x + w - r, y + h - r, r, 0, math.pi / 2)
    c.arc(x + r, y + h - r, r, math.pi / 2, math.pi)
    c.arc(x + r, y + r, r, math.pi, 1.5 * math.pi)
    c.close_path()


def _vgrad(c, y0, y1, top, bottom):
    g = cairo.LinearGradient(0, y0, 0, y1)
    g.add_color_stop_rgba(0, *(v / 255 for v in top), 1)
    g.add_color_stop_rgba(1, *(v / 255 for v in bottom), 1)
    return g


def _diag(c, top, bottom):
    g = cairo.LinearGradient(96, 96, 928, 928)
    g.add_color_stop_rgba(0, *(v / 255 for v in top), 1)
    g.add_color_stop_rgba(1, *(v / 255 for v in bottom), 1)
    return g


def _fill(c, rgb=(255, 255, 255)):
    c.set_source_rgba(*(v / 255 for v in rgb), 1)


WHITE = (255, 255, 255)


def _bubble(c):
    _fill(c)
    _rrect(c, 232, 232, 572, 400, 160)
    c.fill()
    c.move_to(340, 600)
    c.line_to(290, 790)
    c.line_to(540, 610)
    c.close_path()
    c.fill()


def _envelope(c):
    _fill(c)
    _rrect(c, 200, 262, 624, 416, 36)
    c.fill()
    c.set_source_rgba(26 / 255, 111 / 255, 249 / 255, 1)
    c.set_line_width(40)
    c.set_line_cap(cairo.LINE_CAP_ROUND)
    c.move_to(240, 306)
    c.line_to(512, 500)
    c.line_to(784, 306)
    c.stroke()


def _pin(c):
    # colour-block map (measured): white base, green right/bottom, a blue
    # bar at top centre, pink at left, yellow at bottom right, white roads,
    # and the blue roundel with a white navigation arrow in the centre
    c.save()
    _squircle(c, 96, 96, 832, 832)
    c.clip()
    c.set_source_rgba(1, 1, 1, 1)
    c.paint()
    c.set_source_rgba(80 / 255, 215 / 255, 105 / 255, 1)
    c.rectangle(580, 96, 348, 560)
    c.fill()
    c.rectangle(560, 700, 368, 228)
    c.fill()
    c.set_source_rgba(245 / 255, 150 / 255, 180 / 255, 1)
    c.rectangle(96, 470, 200, 458)
    c.fill()
    c.set_source_rgba(250 / 255, 215 / 255, 60 / 255, 1)
    c.rectangle(580, 730, 348, 198)
    c.fill()
    c.set_source_rgba(40 / 255, 130 / 255, 250 / 255, 1)
    _rrect(c, 440, 96, 150, 380, 20)
    c.fill()
    c.set_source_rgba(120 / 255, 220 / 255, 140 / 255, 1)
    c.rectangle(96, 96, 300, 260)
    c.fill()
    c.restore()
    _fill(c, (40, 130, 250))
    c.arc(512, 512, 190, 0, 2 * math.pi)
    c.fill()
    _fill(c)
    c.move_to(512, 398)
    c.line_to(612, 612)
    c.line_to(512, 558)
    c.line_to(412, 612)
    c.close_path()
    c.fill()


def _flower(c):
    # eight round petals in a ring (measured order starting at the top)
    cols = [(245, 140, 30), (250, 210, 50), (110, 210, 60), (40, 190, 110),
            (50, 140, 240), (165, 100, 220), (235, 90, 180), (240, 80, 70)]
    for i, col in enumerate(cols):
        a = -math.pi / 2 + i * math.pi / 4
        c.set_source_rgba(*(v / 255 for v in col), 0.88)
        c.arc(512 + 175 * math.cos(a), 512 + 175 * math.sin(a), 135, 0, 2 * math.pi)
        c.fill()
    c.set_source_rgba(1, 1, 1, 1)
    c.arc(512, 512, 62, 0, 2 * math.pi)
    c.fill()


def _video(c):
    # measured: body .20-.68 x, .25-.72 y of the tile; cone base .68-.88
    _fill(c)
    _rrect(c, 215, 260, 420, 440, 55)
    c.fill()
    c.move_to(635, 480)
    c.line_to(800, 340)
    c.line_to(800, 620)
    c.close_path()
    c.fill()


def _handset(c):
    # Measured from the 40 px reference tile (x,y in tile pixels, 0..40):
    # a solid handset: tall earpiece top-left, a round spine bending down and
    # right, and a wider mouthpiece bottom-right, all joined into one shape.
    # The coefficients below were fitted by minimising the alpha-mask error
    # against the reference tile (white ink covers ~10% of the tile).
    def U(v):
        return 96 + 20.8 * v

    pts = [(10.3, 13.88), (11.99, 16.95), (15.94, 21.83), (22.23, 27.46)]

    def catmull(t):
        n = len(pts) - 1
        s = min(int(t * n), n - 1)
        u = t * n - s
        p0 = pts[max(s - 1, 0)]
        p1 = pts[s]
        p2 = pts[s + 1]
        p3 = pts[min(s + 2, n)]

        def q(a, b, d, e):
            return 0.5 * (2 * b + (-a + d) * u
                          + (2 * a - 5 * b + 4 * d - e) * u * u
                          + (-a + 3 * b - 3 * d + e) * u * u * u)

        return q(p0[0], p1[0], p2[0], p3[0]), q(p0[1], p1[1], p2[1], p3[1])

    _fill(c)
    c.set_line_cap(cairo.LINE_CAP_ROUND)
    c.set_line_join(cairo.LINE_JOIN_ROUND)
    c.set_line_width(3.95 * 20.8)
    c.move_to(U(pts[0][0]), U(pts[0][1]))
    for i in range(1, 41):
        x, y = catmull(i / 40.0)
        c.line_to(U(x), U(y))
    c.stroke()
    # earpiece and mouthpiece ellipses
    for ex, ey, rx, ry, rot in ((11.7, 11.68, 3.95, 5.94, -0.275),
                                (28.06, 28.06, 5.78, 3.58, 0.211)):
        c.save()
        c.translate(U(ex), U(ey))
        c.rotate(rot)
        c.scale(rx * 20.8, ry * 20.8)
        c.arc(0, 0, 1, 0, 2 * math.pi)
        c.restore()
        c.fill()


def _calendar(c):
    _fill(c, (28, 28, 30))
    for r in range(4):
        for col in range(5):
            x = 300 + col * 106
            y = 470 + r * 106
            if r == 1 and col == 2:
                _fill(c, (255, 60, 68))
            else:
                _fill(c, (28, 28, 30))
            c.arc(x, y, 20, 0, 2 * math.pi)
            c.fill()


def _person(c):
    # measured: pale warm background, a grey disc, a WHITE person inside it
    # (head circle + shoulders clipped to the disc), colour tabs at the edge
    for col, y0, y1 in (((0, 190, 240), 96, 380), ((250, 160, 40), 380, 650),
                        ((60, 200, 110), 650, 928)):
        c.set_source_rgba(*(v / 255 for v in col), 1)
        c.rectangle(862, y0, 66, y1 - y0)
        c.fill()
    c.save()
    c.arc(500, 512, 325, 0, 2 * math.pi)
    c.clip()
    _fill(c, (168, 168, 163))
    c.paint()
    _fill(c)
    c.arc(500, 430, 118, 0, 2 * math.pi)
    c.fill()
    c.save()
    c.translate(500, 665)
    c.scale(1.55, 1.0)
    c.arc(0, 0, 140, 0, 2 * math.pi)
    c.fill()
    c.restore()
    c.restore()


def _list(c):
    dots = [(60, 130, 250), (250, 160, 40), (240, 70, 70)]
    for i, col in enumerate(dots):
        y = 360 + i * 170
        _fill(c, col)
        c.arc(310, y, 42, 0, 2 * math.pi)
        c.fill()
        _fill(c, (170, 170, 175))
        _rrect(c, 400, y - 18, 340, 36, 18)
        c.fill()


def _note(c):
    _fill(c, (120, 120, 125))
    for i in range(3):
        _rrect(c, 300, 430 + i * 140, 424, 34, 17)
        c.fill()


def _music(c):
    # measured: filled beamed pair - a thick slanted beam, two stems and
    # tilted oval heads (the right head sits higher than the left)
    _fill(c)
    c.rectangle(355, 300, 82, 470)
    c.fill()
    c.rectangle(663, 245, 82, 400)
    c.fill()
    c.move_to(355, 300)
    c.line_to(745, 232)
    c.line_to(745, 410)
    c.line_to(355, 478)
    c.close_path()
    c.fill()
    for cx, cy in ((350, 775), (660, 655)):
        c.save()
        c.translate(cx, cy)
        c.rotate(math.radians(-18))
        c.scale(1.35, 1.0)
        c.arc(0, 0, 82, 0, 2 * math.pi)
        c.fill()
        c.restore()


def _gear(c):
    _fill(c, (245, 245, 247))
    for i in range(8):
        c.save()
        c.translate(512, 512)
        c.rotate(i * math.pi / 4)
        _rrect(c, -62, -330, 124, 160, 30)
        c.fill()
        c.restore()
    c.arc(512, 512, 235, 0, 2 * math.pi)
    c.fill()
    _fill(c, (120, 125, 135))
    c.arc(512, 512, 120, 0, 2 * math.pi)
    c.fill()


def _tv_text(c):
    # Measured from the 40 px reference tile: an iridescent apple (white at
    # the top, lavender bottom-left, cyan bottom-right, small leaf tilted
    # up-right) plus a rounded lowercase "tv" with tinted feet (yellow-green
    # on the t, pink on the v).  Geometry was fitted to the reference alpha
    # mask (MAD ~0.045); coordinates are reference-tile pixels (0..40).
    def U(v):
        return 96 + 20.8 * (v + 0.5)

    def spline(pts):
        n = len(pts)
        c.new_sub_path()
        for i in range(n):
            p0, p1 = pts[(i - 1) % n], pts[i]
            p2, p3 = pts[(i + 1) % n], pts[(i + 2) % n]
            c1 = (p1[0] + (p2[0] - p0[0]) / 6.0,
                  p1[1] + (p2[1] - p0[1]) / 6.0)
            c2 = (p2[0] - (p3[0] - p1[0]) / 6.0,
                  p2[1] - (p3[1] - p1[1]) / 6.0)
            if i == 0:
                c.move_to(U(p1[0]), U(p1[1]))
            c.curve_to(U(c1[0]), U(c1[1]), U(c2[0]), U(c2[1]),
                       U(p2[0]), U(p2[1]))
        c.close_path()

    s = 1.066
    ax, ay = 0.038, -0.287

    def A(pt):
        return (ax + 10 + (pt[0] - 10) * s, ay + 13 + (pt[1] - 13) * s)

    body = [A(p) for p in [
        (5.6, 15.0), (6.6, 13.8), (8.2, 13.1), (9.5, 13.5), (10.4, 14.2),
        (11.6, 13.2), (13.3, 13.0), (14.9, 13.7), (15.7, 15.0),
        (15.3, 16.3), (15.0, 17.4), (15.4, 18.7), (16.2, 19.7),
        (16.6, 20.9), (16.0, 22.4), (14.8, 23.8), (13.4, 24.7),
        (12.1, 24.8), (11.4, 24.3), (10.4, 24.8), (8.8, 24.6),
        (7.3, 23.6), (6.1, 21.9), (5.3, 19.9), (5.0, 17.6)]]

    # apple body: white -> lavender vertical base, cyan over the right foot
    c.save()
    spline(body)
    c.clip()
    g = cairo.LinearGradient(0, U(13), 0, U(25))
    g.add_color_stop_rgba(0.0, 1, 1, 1, 1)
    g.add_color_stop_rgba(0.55, 0.93, 0.91, 0.99, 1)
    g.add_color_stop_rgba(1.0, 0.66, 0.61, 0.90, 1)
    c.set_source(g)
    c.paint()
    g = cairo.LinearGradient(U(10.5), 0, U(17), 0)
    g.add_color_stop_rgba(0.0, 0.60, 0.88, 0.90, 0.0)
    g.add_color_stop_rgba(1.0, 0.60, 0.88, 0.90, 0.95)
    c.set_source(g)
    c.paint()
    c.restore()
    # leaf
    c.save()
    c.translate(U(12.61), U(11.1))
    c.rotate(-2.382)
    c.scale(1.05 * 20.8, 2.125 * 20.8)
    c.set_source_rgba(1, 1, 1, 1)
    c.arc(0, 0, 1, 0, 2 * math.pi)
    c.fill()
    c.restore()

    # "t": stem with curved foot, tinted yellow-green toward the baseline
    c.set_line_cap(cairo.LINE_CAP_ROUND)
    c.set_line_join(cairo.LINE_JOIN_ROUND)
    gt = cairo.LinearGradient(0, U(12), 0, U(25))
    gt.add_color_stop_rgba(0.0, 1, 1, 1, 1)
    gt.add_color_stop_rgba(0.65, 1, 1, 0.95, 1)
    gt.add_color_stop_rgba(1.0, 0.93, 0.95, 0.65, 1)
    c.set_source(gt)
    c.set_line_width(2.3 * 20.8)
    c.move_to(U(21.65), U(11.825))
    c.line_to(U(21.5), U(20.85))
    c.curve_to(U(21.45), U(23.0), U(22.05), U(24.3), U(23.59), U(24.35))
    c.stroke()
    c.set_line_width(2.175 * 20.8)
    c.move_to(U(19.525), U(14.55))
    c.line_to(U(24.0), U(14.55))
    c.stroke()

    # "v": two rounded strokes meeting at the bottom, tinted pink at the foot
    gv = cairo.LinearGradient(0, U(14), 0, U(25))
    gv.add_color_stop_rgba(0.0, 1, 1, 1, 1)
    gv.add_color_stop_rgba(0.65, 1, 0.97, 0.97, 1)
    gv.add_color_stop_rgba(1.0, 0.95, 0.70, 0.78, 1)
    c.set_source(gv)
    c.set_line_width(2.25 * 20.8)
    c.move_to(U(27.275), U(14.4))
    c.line_to(U(31.25), U(24.675))
    c.line_to(U(35.1), U(14.4))
    c.stroke()


# High-resolution vector recreations of the macOS 26 app icons.  The artwork
# was traced from our own high-resolution reference measurements into cubic
# Beziers with multi-stop linear/radial gradients (no raster Apple assets are
# shipped; this JSON holds geometry and colours only).  Data lives in
# lib/app-icon-vectors.json.
_VECTOR_PATH = Path(__file__).resolve().parent / "lib" / "app-icon-vectors.json"
_VECTOR_DATA = None


def _vector_entry(name):
    global _VECTOR_DATA
    if _VECTOR_DATA is None:
        _VECTOR_DATA = json.loads(_VECTOR_PATH.read_text())
    return _VECTOR_DATA[name]


def _path(c, curves):
    c.new_path()
    for cv in curves:
        c.move_to(cv[0], cv[1])
        i = 2
        while i < len(cv):
            if cv[i] == 0:  # line
                c.line_to(cv[i + 1], cv[i + 2])
                c.line_to(cv[i + 3], cv[i + 4])
                i += 5
            else:  # cubic bezier
                c.curve_to(cv[i + 1], cv[i + 2], cv[i + 3], cv[i + 4],
                           cv[i + 5], cv[i + 6])
                i += 7
        c.close_path()


def _set_vector_fill(c, fill):
    kind = fill[0]
    if kind == 1:  # flat RGB
        c.set_source_rgb(fill[1] / 255, fill[2] / 255, fill[3] / 255)
        return
    if kind == 3:  # linear: p0x,p0y,p1x,p1y in 0..1 canvas units + stops
        g = cairo.LinearGradient(fill[1] * W, fill[2] * W,
                                 fill[3] * W, fill[4] * W)
        stops = fill[5:]
    else:  # radial: cx,cy,r0,r1 in canvas units + stops
        cx, cy = fill[1] * W, fill[2] * W
        g = cairo.RadialGradient(cx, cy, fill[3] * W,
                                 cx, cy, fill[4] * W)
        stops = fill[5:]
    for i in range(0, len(stops), 4):
        g.add_color_stop_rgb(stops[i], *(v / 255 for v in stops[i + 1:i + 4]))
    c.set_source(g)


def draw_vector_icon(c, name):
    """Draw one vector-recreated icon on a 1024-unit canvas."""
    entry = _vector_entry(name)
    _path(c, entry["alpha"])
    c.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
    c.save()
    c.clip()
    for fill, curves in entry["layers"]:
        _set_vector_fill(c, fill)
        _path(c, curves)
        c.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
        # Thin matching stroke seals sub-pixel seams between traced regions.
        c.fill_preserve()
        c.set_line_width(2.0)
        c.stroke()
    c.restore()


def _traced(name):
    def glyph(c):
        draw_vector_icon(c, name)
    glyph._vector_name = name
    return glyph


_TRACED = {}


def _oc_traced(name):
    if name not in _TRACED:
        _TRACED[name] = _traced(name)
    return _TRACED[name]


# name/id -> (gradient top, bottom, glyph fn)
# Every entry draws from the traced macOS 26 vector set in
# lib/app-icon-vectors.json (see trace-app-icons.py).
ICONS = {
    # Dock / core apps
    "Finder": (None, None, _oc_traced("Finder")),
    "Apps": (None, None, _oc_traced("Apps")),
    "com.apple.apps.launcher": (None, None, _oc_traced("Apps")),
    "launcher": (None, None, _oc_traced("Apps")),
    "Messages": (None, None, _oc_traced("Messages")),
    "com.apple.MobileSMS": (None, None, _oc_traced("Messages")),
    "Mail": (None, None, _oc_traced("Mail")),
    "com.apple.mail": (None, None, _oc_traced("Mail")),
    "Maps": (None, None, _oc_traced("Maps")),
    "com.apple.Maps": (None, None, _oc_traced("Maps")),
    "Photos": (None, None, _oc_traced("Photos")),
    "com.apple.Photos": (None, None, _oc_traced("Photos")),
    "FakeTime": (None, None, _oc_traced("FaceTime")),
    "FaceTime": (None, None, _oc_traced("FaceTime")),
    "com.apple.FaceTime": (None, None, _oc_traced("FaceTime")),
    "Phone": (None, None, _oc_traced("Phone")),
    "com.apple.MobilePhone": (None, None, _oc_traced("Phone")),
    "Calendar": (None, None, _oc_traced("Calendar")),
    "com.apple.iCal": (None, None, _oc_traced("Calendar")),
    "Contacts": (None, None, _oc_traced("Contacts")),
    "com.apple.AddressBook": (None, None, _oc_traced("Contacts")),
    "Reminders": (None, None, _oc_traced("Reminders")),
    "com.apple.reminders": (None, None, _oc_traced("Reminders")),
    "Notes": (None, None, _oc_traced("Notes")),
    "com.apple.mobilenotes": (None, None, _oc_traced("Notes")),
    "TV": (None, None, _oc_traced("TV")),
    "com.apple.tv": (None, None, _oc_traced("TV")),
    "Music": (None, None, _oc_traced("Music")),
    "com.apple.Music": (None, None, _oc_traced("Music")),
    "Pames": (None, None, _oc_traced("Games")),
    "com.apple.games": (None, None, _oc_traced("Games")),
    "games": (None, None, _oc_traced("Games")),
    "Pear Store": (None, None, _oc_traced("AppStore")),
    "com.apple.AppStore": (None, None, _oc_traced("AppStore")),
    "AppStore": (None, None, _oc_traced("AppStore")),
    "System Settings": (None, None, _oc_traced("SystemSettings")),
    "com.apple.systempreferences": (None, None, _oc_traced("SystemSettings")),
    # macOS system apps (including pearOS's renamed bundles)
    "Automator": (None, None, _oc_traced("Automator")),
    "com.apple.Automator": (None, None, _oc_traced("Automator")),
    "Books": (None, None, _oc_traced("Books")),
    "com.apple.iBooksX": (None, None, _oc_traced("Books")),
    "Calculator": (None, None, _oc_traced("Calculator")),
    "com.apple.calculator": (None, None, _oc_traced("Calculator")),
    "Chess": (None, None, _oc_traced("Chess")),
    "com.apple.Chess": (None, None, _oc_traced("Chess")),
    "Clock": (None, None, _oc_traced("Clock")),
    "com.apple.clock": (None, None, _oc_traced("Clock")),
    "Dictionary": (None, None, _oc_traced("Dictionary")),
    "com.apple.Dictionary": (None, None, _oc_traced("Dictionary")),
    "FindIt": (None, None, _oc_traced("FindMy")),
    "Find My": (None, None, _oc_traced("FindMy")),
    "com.apple.findmy": (None, None, _oc_traced("FindMy")),
    "Font Book": (None, None, _oc_traced("FontBook")),
    "com.apple.FontBook": (None, None, _oc_traced("FontBook")),
    "Peeform": (None, None, _oc_traced("Freeform")),
    "Freeform": (None, None, _oc_traced("Freeform")),
    "com.apple.freeform": (None, None, _oc_traced("Freeform")),
    "Game Center": (None, None, _oc_traced("GameCenter")),
    "com.apple.GameCenter": (None, None, _oc_traced("GameCenter")),
    "Home": (None, None, _oc_traced("Home")),
    "com.apple.Home": (None, None, _oc_traced("Home")),
    "Image Capture": (None, None, _oc_traced("ImageCapture")),
    "com.apple.Image_Capture": (None, None, _oc_traced("ImageCapture")),
    "Journal": (None, None, _oc_traced("Journal")),
    "com.apple.journal": (None, None, _oc_traced("Journal")),
    "Mission Control": (None, None, _oc_traced("MissionControl")),
    "Pear Control": (None, None, _oc_traced("MissionControl")),
    "com.apple.exposelauncher": (None, None, _oc_traced("MissionControl")),
    "News": (None, None, _oc_traced("News")),
    "com.apple.news": (None, None, _oc_traced("News")),
    "Passwords": (None, None, _oc_traced("Passwords")),
    "com.apple.Passwords": (None, None, _oc_traced("Passwords")),
    "Photo Booth": (None, None, _oc_traced("PhotoBooth")),
    "com.apple.PhotoBooth": (None, None, _oc_traced("PhotoBooth")),
    "Podcasts": (None, None, _oc_traced("Podcasts")),
    "com.apple.podcasts": (None, None, _oc_traced("Podcasts")),
    "Preview": (None, None, _oc_traced("Preview")),
    "com.apple.Preview": (None, None, _oc_traced("Preview")),
    "QuickTime Player": (None, None, _oc_traced("QuickTimePlayer")),
    "com.apple.QuickTimePlayerX": (None, None, _oc_traced("QuickTimePlayer")),
    "Pafari": (None, None, _oc_traced("Safari")),
    "Safari": (None, None, _oc_traced("Safari")),
    "com.apple.Safari": (None, None, _oc_traced("Safari")),
    "Shortcuts": (None, None, _oc_traced("Shortcuts")),
    "com.apple.shortcuts": (None, None, _oc_traced("Shortcuts")),
    "Piri": (None, None, _oc_traced("Siri")),
    "Siri": (None, None, _oc_traced("Siri")),
    "com.apple.siri.launcher": (None, None, _oc_traced("Siri")),
    "Stickies": (None, None, _oc_traced("Stickies")),
    "com.apple.Stickies": (None, None, _oc_traced("Stickies")),
    "Stocks": (None, None, _oc_traced("Stocks")),
    "com.apple.stocks": (None, None, _oc_traced("Stocks")),
    "TestFlight": (None, None, _oc_traced("TestFlight")),
    "com.apple.TestFlight": (None, None, _oc_traced("TestFlight")),
    "TextEdit": (None, None, _oc_traced("TextEdit")),
    "com.apple.TextEdit": (None, None, _oc_traced("TextEdit")),
    "Pime Machine": (None, None, _oc_traced("TimeMachine")),
    "Time Machine": (None, None, _oc_traced("TimeMachine")),
    "com.apple.backup.launcher": (None, None, _oc_traced("TimeMachine")),
    "Tips": (None, None, _oc_traced("Tips")),
    "com.apple.helpviewer": (None, None, _oc_traced("Tips")),
    "Voice Memos": (None, None, _oc_traced("VoiceMemos")),
    "VoiceMemos": (None, None, _oc_traced("VoiceMemos")),
    "com.apple.VoiceMemos": (None, None, _oc_traced("VoiceMemos")),
    "Weather": (None, None, _oc_traced("Weather")),
    "com.apple.weather": (None, None, _oc_traced("Weather")),
    "com.apple.weather.menu": (None, None, _oc_traced("Weather")),
    "Phone Mirroring": (None, None, _oc_traced("IPhoneMirroring")),
    "iPhone Mirroring": (None, None, _oc_traced("IPhoneMirroring")),
    "com.apple.ScreenContinuity": (None, None, _oc_traced("IPhoneMirroring")),
    # Utilities
    "Activity Monitor": (None, None, _oc_traced("ActivityMonitor")),
    "com.apple.ActivityMonitor": (None, None, _oc_traced("ActivityMonitor")),
    "AirPort Utility": (None, None, _oc_traced("AirPortUtility")),
    "com.apple.airport.airportutility": (None, None, _oc_traced("AirPortUtility")),
    "Audio MIDI Setup": (None, None, _oc_traced("AudioMIDISetup")),
    "com.apple.audio.AudioMIDISetup": (None, None, _oc_traced("AudioMIDISetup")),
    "Bluetooth File Exchange": (None, None, _oc_traced("BluetoothFileExchange")),
    "com.apple.BluetoothFileExchange": (None, None, _oc_traced("BluetoothFileExchange")),
    "ColorPink Utility": (None, None, _oc_traced("ColorSyncUtility")),
    "ColorSync Utility": (None, None, _oc_traced("ColorSyncUtility")),
    "com.apple.ColorSyncUtility": (None, None, _oc_traced("ColorSyncUtility")),
    "Console": (None, None, _oc_traced("Console")),
    "com.apple.Console": (None, None, _oc_traced("Console")),
    "Digital Color Meter": (None, None, _oc_traced("DigitalColorMeter")),
    "com.apple.DigitalColorMeter": (None, None, _oc_traced("DigitalColorMeter")),
    "Disk Utility": (None, None, _oc_traced("DiskUtility")),
    "com.apple.DiskUtility": (None, None, _oc_traced("DiskUtility")),
    "Grapher": (None, None, _oc_traced("Grapher")),
    "com.apple.grapher": (None, None, _oc_traced("Grapher")),
    "Magnifier": (None, None, _oc_traced("Magnifier")),
    "com.apple.Magnifier": (None, None, _oc_traced("Magnifier")),
    "Migration Assistant": (None, None, _oc_traced("MigrationAssistant")),
    "com.apple.MigrateAssistant": (None, None, _oc_traced("MigrationAssistant")),
    "Print Center": (None, None, _oc_traced("PrintCenter")),
    "com.apple.printcenter": (None, None, _oc_traced("PrintCenter")),
    "Screen Sharing": (None, None, _oc_traced("ScreenSharing")),
    "com.apple.ScreenSharing": (None, None, _oc_traced("ScreenSharing")),
    "Screenshot": (None, None, _oc_traced("Screenshot")),
    "com.apple.screenshot.launcher": (None, None, _oc_traced("Screenshot")),
    "PearScript Utility": (None, None, _oc_traced("ScriptEditor")),
    "Script Editor": (None, None, _oc_traced("ScriptEditor")),
    "com.apple.AppleScriptUtility": (None, None, _oc_traced("ScriptEditor")),
    "com.apple.ScriptEditor2": (None, None, _oc_traced("ScriptEditor")),
    "System Information": (None, None, _oc_traced("SystemInformation")),
    "com.apple.SystemProfiler": (None, None, _oc_traced("SystemInformation")),
    "Terminal": (None, None, _oc_traced("Terminal")),
    "org.pearos.Terminal": (None, None, _oc_traced("Terminal")),
    "VoiceOver Utility": (None, None, _oc_traced("VoiceOverUtility")),
    "com.apple.VoiceOverUtility": (None, None, _oc_traced("VoiceOverUtility")),
    # CoreServices applications and helpers
    "About This Mac": (None, None, _oc_traced("AboutThisMac")),
    "com.apple.AboutThisMacLauncher": (None, None, _oc_traced("AboutThisMac")),
    "Archive Utility": (None, None, _oc_traced("ArchiveUtility")),
    "com.apple.archiveutility": (None, None, _oc_traced("ArchiveUtility")),
    "DVD Player": (None, None, _oc_traced("DVDPlayer")),
    "com.apple.DVDPlayer": (None, None, _oc_traced("DVDPlayer")),
    "Desk View": (None, None, _oc_traced("DeskView")),
    "com.apple.DeskCam": (None, None, _oc_traced("DeskView")),
    "Directory Utility": (None, None, _oc_traced("DirectoryUtility")),
    "com.apple.DirectoryUtility": (None, None, _oc_traced("DirectoryUtility")),
    "Expansion Slot Utility": (None, None, _oc_traced("ExpansionSlotUtility")),
    "com.apple.ExpansionSlotUtility": (None, None, _oc_traced("ExpansionSlotUtility")),
    "Feedback Assistant": (None, None, _oc_traced("FeedbackAssistant")),
    "com.apple.appleseed.FeedbackAssistant": (None, None, _oc_traced("FeedbackAssistant")),
    "Folder Actions Setup": (None, None, _oc_traced("FolderActionsSetup")),
    "com.apple.FolderActionsSetup": (None, None, _oc_traced("FolderActionsSetup")),
    "Keychain Access": (None, None, _oc_traced("KeychainAccess")),
    "com.apple.keychainaccess": (None, None, _oc_traced("KeychainAccess")),
    "Ticket Viewer": (None, None, _oc_traced("TicketViewer")),
    "com.apple.Ticket-Viewer": (None, None, _oc_traced("TicketViewer")),
    "Wireless Diagnostics": (None, None, _oc_traced("WirelessDiagnostics")),
    "iOS App Installer": (None, None, _oc_traced("IOSAppInstaller")),
    "Automator Application Stub": (None, None, _oc_traced("AutomatorStub")),
    "com.apple.Automator.Automator-Application-Stub": (None, None, _oc_traced("AutomatorStub")),
    "Batteries": (None, None, _oc_traced("Batteries")),
    "com.apple.Batteries": (None, None, _oc_traced("Batteries")),
    "ControlCenter": (None, None, _oc_traced("ControlCenter")),
    "Control Center": (None, None, _oc_traced("ControlCenter")),
    "com.apple.controlcenter": (None, None, _oc_traced("ControlCenter")),
    "Dock": (None, None, _oc_traced("Dock")),
    "Erase Assistant": (None, None, _oc_traced("EraseAssistant")),
    "com.apple.EraseAssistant": (None, None, _oc_traced("EraseAssistant")),
    "Installer": (None, None, _oc_traced("Installer")),
    "com.apple.installer": (None, None, _oc_traced("Installer")),
    "Pro Display Calibrator": (None, None, _oc_traced("ProDisplayCalibrator")),
    "Pear Display Calibrator": (None, None, _oc_traced("ProDisplayCalibrator")),
    "Display Calibrator": (None, None, _oc_traced("ProDisplayCalibrator")),
    "com.apple.displaycalibrator": (None, None, _oc_traced("ProDisplayCalibrator")),
    "com.apple.ColorSyncCalibrator": (None, None, _oc_traced("ProDisplayCalibrator")),
    "Setup Assistant": (None, None, _oc_traced("SetupAssistant")),
    "com.apple.SetupAssistant": (None, None, _oc_traced("SetupAssistant")),
    "Spotlight": (None, None, _oc_traced("Spotlight")),
    "com.apple.Spotlight": (None, None, _oc_traced("Spotlight")),
    "WidgetKit Simulator": (None, None, _oc_traced("WidgetKitSimulator")),
    "com.apple.widgetkit.simulator": (None, None, _oc_traced("WidgetKitSimulator")),
}

# Bundles whose icon should always be regenerated: the vector recreations are
# the preferred system icon art.  Bundles without a vector spec keep whatever
# artwork they shipped (and are reported when they have none).
FORCE_REGENERATE = {}

ELEMENTS = [("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic11", 32),
            ("ic12", 64), ("ic07", 128), ("ic13", 256), ("ic08", 256),
            ("ic14", 512), ("ic09", 512), ("ic10", 1024)]


def render(top, bottom, glyph, size=512):
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
    c = cairo.Context(surf)
    c.scale(size / W, size / W)
    if getattr(glyph, "_vector_name", None) is None:
        _squircle(c, 96, 96, 832, 832)
        c.clip()
    if top is not None:
        c.set_source(_vgrad(c, 96, 928, top, bottom))
        c.paint()
    glyph(c)
    out = io.BytesIO()
    surf.write_to_png(out)
    return out.getvalue()


def _resized(png, size):
    im = Image.open(io.BytesIO(png)).convert("RGBA").resize((size, size), Image.LANCZOS)
    buf = io.BytesIO()
    im.save(buf, format="PNG")
    return buf.getvalue()


def make_icns(png1024):
    body = b""
    cache = {}
    for tag, size in ELEMENTS:
        if size not in cache:
            cache[size] = png1024 if size == 1024 else _resized(png1024, size)
        data = cache[size]
        body += tag.encode() + struct.pack(">I", 8 + len(data)) + data
    return b"icns" + struct.pack(">I", 8 + len(body)) + body


def bundle_keys(bundle):
    keys = []
    name = bundle.name[:-4] if bundle.name.endswith(".app") else bundle.name
    keys.append(name)
    try:
        info = plistlib.loads((bundle / "Contents" / "Info.plist").read_bytes())
    except Exception:
        info = {}
    for k in ("CFBundleDisplayName", "CFBundleName", "CFBundleIdentifier"):
        v = info.get(k)
        if isinstance(v, str) and v:
            keys.append(v)
            if k == "CFBundleIdentifier":
                keys.append(v.split(".")[-1])
    return keys


def has_icon(bundle):
    res = bundle / "Contents" / "Resources"
    return any((res / n).exists() for n in ("AppIcon.icns", "AppIcon.png"))


def main():
    check = "--check" in sys.argv
    roots = [Path(a) for a in sys.argv[1:] if not a.startswith("-")]
    if not roots:
        roots = [Path(".")]
    missing = []
    made = 0
    cache = {}
    for root in roots:
        for bundle in sorted(root.rglob("*.app")):
            spec = None
            for key in bundle_keys(bundle):
                if key in ICONS:
                    spec = ICONS[key]
                    break
            # Recognised system apps always use our vector recreation: the
            # upstream bundles' placeholder icns/icons are far below modern
            # macOS 26 quality. Unknown apps keep their own icon if present.
            if spec is None:
                if has_icon(bundle) and bundle.name not in FORCE_REGENERATE:
                    continue
                missing.append(str(bundle))
                continue
            if check:
                missing.append(str(bundle) + " (would generate)")
                continue
            top, bottom, glyph = spec
            cache_key = getattr(glyph, "_vector_name", None) or id(glyph)
            if cache_key not in cache:
                png = render(top, bottom, glyph, size=1024)
                cache[cache_key] = (png, make_icns(png))
            png, icns = cache[cache_key]
            res = bundle / "Contents" / "Resources"
            res.mkdir(parents=True, exist_ok=True)
            (res / "AppIcon.png").write_bytes(png)
            (res / "AppIcon.icns").write_bytes(icns)
            made += 1
            print(f"icon: {bundle.name} -> AppIcon.icns/png ({cache_key})")
    if check and missing:
        for m in missing:
            print("no icon:", m)
        return 1
    if missing:
        print(f"note: {len(missing)} bundle(s) without a known icon spec:", file=sys.stderr)
        for m in missing:
            print("  ", m, file=sys.stderr)
    print(f"build-app-icons: generated {made}, skipped-no-spec {len(missing)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
