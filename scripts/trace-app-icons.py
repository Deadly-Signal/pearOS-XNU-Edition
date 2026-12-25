#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Recreate the app icons as compact vector artwork (geometry + gradients).

Offline authoring tool.  It takes high-resolution reference PNGs (measured or
downloaded separately; the reference assets are NOT stored in this repository)
and outputs a JSON file of cubic Bezier paths filled with flat, multi-stop
linear, or multi-stop radial gradients, which `build-app-icons.py` and
`build-desktop-icons.py` render with cairo at build time.

Method:
  1. Normalise each reference tile onto our 1024 unit canvas (tile 96..928),
     trace the smooth alpha silhouette for clipping.
  2. Over-segment the colours with k-means, split into connected components,
     fill tiny unassigned islands, and merge adjacent regions whenever their
     combined colour is well described by a multi-stop gradient.
  3. Trace every merged region with Potrace (smoothed, 2x upscaled mask) into
     cubic Beziers and fit a multi-stop gradient from the reference pixels.

Dependencies (authoring only): numpy, scipy, Pillow, potracer, pycairo.
Usage:
  scripts/trace-app-icons.py --refs DIR [--out scripts/lib/app-icon-vectors.json]
                             [--only "Finder" ...]
Reference icons were taken from the public macOS 26 icon export
https://github.com/zagnut531/macOS-26-Icons (not vendored here).
"""
import argparse
import json
import heapq
import math
import time
from pathlib import Path

import numpy as np
import potrace
from PIL import Image, ImageFilter
from scipy.cluster.vq import kmeans2
from scipy.ndimage import (distance_transform_edt, find_objects,
                           gaussian_filter, label)

# reference file stem -> (JSON key, k-means k, merge residual, trace scale)
ICON_SPECS = [
    # Dock / core apps
    ("Finder", "Finder", 30, 7.0, 2),
    ("Apps", "Apps", 30, 7.0, 2),
    ("Messages", "Messages", 30, 7.0, 2),
    ("Mail", "Mail", 30, 7.0, 2),
    ("Maps", "Maps", 30, 7.0, 2),
    ("Photos", "Photos", 30, 7.0, 2),
    ("FaceTime", "FaceTime", 30, 7.0, 2),
    ("Phone", "Phone", 30, 7.0, 2),
    ("Calendar", "Calendar", 30, 7.0, 2),
    ("Contacts", "Contacts", 30, 7.0, 2),
    ("Reminders", "Reminders", 30, 7.0, 2),
    ("Notes", "Notes", 30, 7.0, 2),
    ("TV", "TV", 30, 7.0, 2),
    ("Music", "Music", 30, 7.0, 2),
    ("Games", "Games", 30, 7.0, 2),
    ("App Store", "AppStore", 30, 7.0, 2),
    # Settings has fine metallic detail; fewer colour clusters keep the gear
    # contours clean and avoid tiny fragmented layers.
    ("System Settings", "SystemSettings", 12, 12.0, 2),
    # macOS system apps
    ("Automator", "Automator", 30, 7.0, 2),
    ("Books", "Books", 30, 7.0, 2),
    ("Calculator", "Calculator", 30, 7.0, 2),
    ("Chess", "Chess", 30, 7.0, 2),
    ("Clock", "Clock", 30, 7.0, 2),
    ("Dictionary", "Dictionary", 30, 7.0, 2),
    ("Find My", "FindMy", 30, 7.0, 2),
    ("Font Book", "FontBook", 30, 7.0, 2),
    ("Freeform", "Freeform", 30, 7.0, 2),
    ("Game Center", "GameCenter", 30, 7.0, 2),
    ("Home", "Home", 30, 7.0, 2),
    ("Image Capture", "ImageCapture", 30, 7.0, 2),
    ("Journal", "Journal", 30, 7.0, 2),
    ("Mission Control", "MissionControl", 30, 7.0, 2),
    ("News", "News", 30, 7.0, 2),
    ("Passwords", "Passwords", 30, 7.0, 2),
    ("Photo Booth", "PhotoBooth", 30, 7.0, 2),
    ("Podcasts", "Podcasts", 30, 7.0, 2),
    ("Preview", "Preview", 30, 7.0, 2),
    ("QuickTime Player", "QuickTimePlayer", 30, 7.0, 2),
    ("Safari", "Safari", 30, 7.0, 2),
    ("Shortcuts", "Shortcuts", 30, 7.0, 2),
    ("Siri", "Siri", 30, 7.0, 2),
    ("Stickies", "Stickies", 30, 7.0, 2),
    ("Stocks", "Stocks", 30, 7.0, 2),
    ("TestFlight", "TestFlight", 30, 7.0, 2),
    ("TextEdit", "TextEdit", 30, 7.0, 2),
    ("Time Machine", "TimeMachine", 30, 7.0, 2),
    ("Tips", "Tips", 30, 7.0, 2),
    ("Voice Memos", "VoiceMemos", 30, 7.0, 2),
    ("Weather", "Weather", 30, 7.0, 2),
    ("iPhone Mirroring", "IPhoneMirroring", 30, 7.0, 2),
    # Utilities
    ("Utilities/Activity Monitor", "ActivityMonitor", 30, 7.0, 2),
    ("Utilities/AirPort Utility", "AirPortUtility", 30, 7.0, 2),
    ("Utilities/Audio MIDI Setup", "AudioMIDISetup", 30, 7.0, 2),
    ("Utilities/Bluetooth File Exchange", "BluetoothFileExchange", 30, 7.0, 2),
    ("Utilities/ColorSync Utility", "ColorSyncUtility", 30, 7.0, 2),
    ("Utilities/Console", "Console", 30, 7.0, 2),
    ("Utilities/Digital Color Meter", "DigitalColorMeter", 30, 7.0, 2),
    ("Utilities/Disk Utility", "DiskUtility", 30, 7.0, 2),
    ("Utilities/Grapher", "Grapher", 30, 7.0, 2),
    ("Utilities/Magnifier", "Magnifier", 30, 7.0, 2),
    ("Utilities/Migration Assistant", "MigrationAssistant", 30, 7.0, 2),
    ("Utilities/Print Center", "PrintCenter", 30, 7.0, 2),
    ("Utilities/Screen Sharing", "ScreenSharing", 30, 7.0, 2),
    ("Utilities/Screenshot", "Screenshot", 30, 7.0, 2),
    ("Utilities/Script Editor", "ScriptEditor", 30, 7.0, 2),
    ("Utilities/System Information", "SystemInformation", 30, 7.0, 2),
    ("Utilities/Terminal", "Terminal", 30, 7.0, 2),
    ("Utilities/VoiceOver Utility", "VoiceOverUtility", 30, 7.0, 2),
    # CoreServices applications and helpers
    ("CoreServices/Applications/About This Mac", "AboutThisMac", 30, 7.0, 2),
    ("CoreServices/Applications/Archive Utility", "ArchiveUtility", 30, 7.0, 2),
    ("CoreServices/Applications/DVD Player", "DVDPlayer", 30, 7.0, 2),
    ("CoreServices/Applications/Desk View", "DeskView", 30, 7.0, 2),
    ("CoreServices/Applications/Directory Utility", "DirectoryUtility", 30, 7.0, 2),
    ("CoreServices/Applications/Expansion Slot Utility", "ExpansionSlotUtility", 30, 7.0, 2),
    ("CoreServices/Applications/Feedback Assistant", "FeedbackAssistant", 30, 7.0, 2),
    ("CoreServices/Applications/Folder Actions Setup", "FolderActionsSetup", 30, 7.0, 2),
    ("CoreServices/Applications/Keychain Access", "KeychainAccess", 30, 7.0, 2),
    ("CoreServices/Applications/Ticket Viewer", "TicketViewer", 30, 7.0, 2),
    ("CoreServices/Applications/Wireless Diagnostics", "WirelessDiagnostics", 30, 7.0, 2),
    ("CoreServices/Applications/iOS App Installer", "IOSAppInstaller", 30, 7.0, 2),
    ("CoreServices/Automator Application Stub", "AutomatorStub", 30, 7.0, 2),
    ("CoreServices/Batteries", "Batteries", 30, 7.0, 2),
    ("CoreServices/Control Center", "ControlCenter", 30, 7.0, 2),
    ("CoreServices/Dock", "Dock", 30, 7.0, 2),
    ("CoreServices/Erase Assistant", "EraseAssistant", 30, 7.0, 2),
    ("CoreServices/Installer", "Installer", 30, 7.0, 2),
    ("CoreServices/Pro Display Calibrator", "ProDisplayCalibrator", 30, 7.0, 2),
    ("CoreServices/Setup Assistant", "SetupAssistant", 30, 7.0, 2),
    ("CoreServices/Spotlight", "Spotlight", 30, 7.0, 2),
    ("CoreServices/WidgetKit Simulator", "WidgetKitSimulator", 30, 7.0, 2),
]


def trace_mask(mask, ox=0.0, oy=0.0, scale=1.0, turd=4, opttol=0.45):
    """Trace a boolean mask into our compact curve form with Potrace."""
    # potracer traces the inverted bitmap as foreground
    bitmap = potrace.Bitmap(~mask, blacklevel=0.5)
    try:
        plist = bitmap.trace(turdsize=turd, alphamax=1.0, opticurve=True,
                             opttolerance=opttol)
    except ValueError:
        # potracer's curve optimizer can hit a domain error on nearly
        # degenerate contours; trace without curve optimization instead.
        plist = bitmap.trace(turdsize=turd, alphamax=1.0, opticurve=False,
                             opttolerance=opttol)
    curves = []
    for curve in plist:
        segs = []
        sp = curve.start_point
        start = ((ox + sp.x) / scale, (oy + sp.y) / scale)
        for seg in curve.segments:
            if seg.is_corner:
                segs.append(("L",
                             ((ox + seg.c.x) / scale, (oy + seg.c.y) / scale),
                             ((ox + seg.end_point.x) / scale,
                              (oy + seg.end_point.y) / scale)))
            else:
                segs.append(("C",
                             ((ox + seg.c1.x) / scale, (oy + seg.c1.y) / scale),
                             ((ox + seg.c2.x) / scale, (oy + seg.c2.y) / scale),
                             ((ox + seg.end_point.x) / scale,
                              (oy + seg.end_point.y) / scale)))
        curves.append({"start": start, "segs": segs})
    return curves


def _basis(t, nstops):
    """Piecewise-linear interpolation basis for nstops gradient stops."""
    t = np.clip(t, 0.0, 1.0)
    knots = np.linspace(0, 1, nstops)
    idx = np.clip(np.searchsorted(knots, t, side="right") - 1, 0, nstops - 2)
    w = (t - knots[idx]) / (knots[idx + 1] - knots[idx])
    b = np.zeros((len(t), nstops), np.float64)
    b[np.arange(len(t)), idx] = 1.0 - w
    b[np.arange(len(t)), idx + 1] = w
    return b


def _fit_stops(cols, t, nstops=5):
    """Least-squares fit of colour stops along a 1D gradient coordinate."""
    b = _basis(t, nstops)
    a = b.T @ b + np.eye(nstops) * 1e-6
    coef = np.linalg.solve(a, b.T @ cols)
    res = float(np.sqrt(((cols - b @ coef) ** 2).mean()))
    knots = np.linspace(0, 1, nstops)
    stops = [[float(k), [float(v) for v in np.clip(coef[j], 0, 255)]]
             for j, k in enumerate(knots)]
    return stops, res


def fit_gradient(cols, xs, ys, width, height, min_var=2.5):
    """Fit flat / multi-stop linear / multi-stop radial fill to pixel colours."""
    n = len(xs)
    if n == 0:
        return {"kind": "flat", "rgb": [0, 0, 0]}, 0.0
    mean = cols.mean(axis=0)
    flat_res = float(np.sqrt(((cols - mean) ** 2).mean()))
    best = ({"kind": "flat", "rgb": [float(v) for v in mean]}, flat_res)
    if n < 80 or flat_res < min_var:
        return best

    step = max(1, n // 4000)  # subsample for speed during merging
    sx = xs[::step].astype(np.float64)
    sy = ys[::step].astype(np.float64)
    sc = cols[::step].astype(np.float64)
    x = sx / float(width)
    y = sy / float(height)

    # A linear colour plane gives the main gradient direction.
    a = np.stack([np.ones(len(sx)), x, y], axis=1)
    coef, _, _, _ = np.linalg.lstsq(a, sc, rcond=None)
    grad = coef[1:3].T
    dvec = grad.T @ np.array([0.3, 0.59, 0.11])
    gn = float(np.linalg.norm(dvec))
    candidates = []
    if gn > 1e-9:
        candidates.append(dvec / gn)
    else:
        candidates = [np.array([0.0, 1.0]), np.array([1.0, 0.0]),
                      np.array([0.707, 0.707]), np.array([0.707, -0.707])]

    for d in candidates:
        proj = x * d[0] + y * d[1]
        pmin, pmax = float(proj.min()), float(proj.max())
        if pmax - pmin < 0.02:
            continue
        t = (proj - pmin) / (pmax - pmin)
        stops, res = _fit_stops(sc, t, 5)
        if res < best[1] * 0.92:
            best = ({"kind": "linear",
                     "p0": [float(d[0] * pmin), float(d[1] * pmin)],
                     "p1": [float(d[0] * pmax), float(d[1] * pmax)],
                     "stops": stops}, res)

    if best[1] > 4.0 and len(sx) >= 200:
        cands = [(0, 0), (1, 0), (0, 1), (1, 1), (0.5, 0.5),
                 (0, 0.5), (1, 0.5), (0.5, 0), (0.5, 1),
                 (0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)]
        if gn > 1e-9:
            proj = x * dvec[0] / gn + y * dvec[1] / gn
            imin, imax = int(np.argmin(proj)), int(np.argmax(proj))
            cands += [(x[imin], y[imin]), (x[imax], y[imax])]
        for cx, cy in cands:
            r = np.hypot(x - cx, y - cy)
            rmin, rmax = float(r.min()), float(r.max())
            if rmax - rmin < 0.05:
                continue
            t = (r - rmin) / (rmax - rmin)
            stops, res = _fit_stops(sc, t, 6)
            if res < best[1] * 0.9:
                best = ({"kind": "radial", "c": [float(cx), float(cy)],
                         "r0": rmin, "r1": rmax, "stops": stops}, res)
                if best[1] < 2.5:
                    break
    return best


def compact_fill(fill):
    """Serialise fill in the runtime JSON format (see build-app-icons.py)."""
    if fill["kind"] == "flat":
        return [1] + [int(round(v)) for v in fill["rgb"]]
    if fill["kind"] == "linear":
        out = [3] + [round(v, 4) for v in fill["p0"] + fill["p1"]]
    else:
        out = ([4] + [round(v, 4) for v in fill["c"]]
               + [round(fill["r0"], 4), round(fill["r1"], 4)])
    for t, col in fill["stops"]:
        out += [round(t, 3)] + [int(round(v)) for v in col]
    return out


def compact_curves(curves):
    """Serialise cubic/line contours as flat numeric arrays."""
    out = []
    for cv in curves:
        c = [round(cv["start"][0], 1), round(cv["start"][1], 1)]
        for s in cv["segs"]:
            if s[0] == "L":
                c += [0, round(s[1][0], 1), round(s[1][1], 1),
                      round(s[2][0], 1), round(s[2][1], 1)]
            else:
                c += [1, round(s[1][0], 1), round(s[1][1], 1),
                      round(s[2][0], 1), round(s[2][1], 1),
                      round(s[3][0], 1), round(s[3][1], 1)]
        out.append(c)
    return out


def vectorize_reference(path, k, merge_thresh, trace_scale,
                        seed=1, min_area=120, blur_sigma=None):
    """Vectorise one 1024x1024 reference PNG into alpha + layered gradients."""
    if blur_sigma is None:
        blur_sigma = 0.5 * trace_scale
    im = Image.open(path).convert("RGBA")
    arr = np.asarray(im)
    ys, xs = np.where(arr[:, :, 3] > 10)
    x0, x1, y0, y1 = xs.min(), xs.max() + 1, ys.min(), ys.max() + 1
    # Normalise the reference tile into our 1024 canvas (tile 96..928).
    crop = im.crop((x0, y0, x1, y1)).resize((832, 832), Image.LANCZOS)
    ref = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
    ref.paste(crop, (96, 96))
    arr = np.asarray(ref)
    rgb = arr[:, :, :3].astype(np.float32)
    alpha = arr[:, :, 3]
    rgb_sm = np.asarray(Image.fromarray(rgb.astype(np.uint8))
                        .filter(ImageFilter.GaussianBlur(0.7))).astype(np.float32)
    inside = alpha > 128
    width = height = 1024

    rng = np.random.default_rng(seed)
    pts = rgb_sm[inside]
    idx = rng.choice(len(pts), min(60000, len(pts)), replace=False)
    cent, _ = kmeans2(pts[idx], k, minit="++", seed=seed, iter=40)
    flat = rgb_sm.reshape(-1, 3)
    labels = np.empty(width * height, np.int32)
    for i in range(0, width * height, 50000):
        d = ((flat[i:i + 50000, None, :] - cent[None, :, :]) ** 2).sum(axis=2)
        labels[i:i + 50000] = d.argmin(axis=1)
    labels = labels.reshape((height, width))

    comp_map = np.zeros((height, width), np.int32)
    comps = []
    next_id = 1
    for j in range(k):
        m = (labels == j) & inside
        if m.sum() < min_area:
            continue
        lab, n = label(m)
        sl = find_objects(lab)
        for ci in range(1, n + 1):
            ysl, xsl = sl[ci - 1]
            sub = lab[ysl, xsl] == ci
            area = int(sub.sum())
            if area < min_area:
                continue
            cid = next_id
            next_id += 1
            comp_map[ysl.start:ysl.stop, xsl.start:xsl.stop][sub] = cid
            comps.append({"id": cid, "area": area,
                          "sl": (ysl.start, ysl.stop, xsl.start, xsl.stop),
                          "cols": None, "xs": None, "ys": None,
                          "fill": None, "res": None, "alive": True,
                          "curves": None})

    # Assign tiny/unassigned islands inside the icon to the nearest region so
    # the vector partition has no holes (which would show as gaps).
    missing = inside & (comp_map == 0)
    if missing.any():
        inds = distance_transform_edt(comp_map == 0, return_distances=False,
                                      return_indices=True)
        filled = comp_map[inds[0], inds[1]]
        comp_map[missing] = filled[missing]

    for c in comps:
        y0, y1, x0, x1 = c["sl"]
        m = comp_map[y0:y1, x0:x1] == c["id"]
        yy, xx = np.where(m)
        if len(xx) == 0:
            c["alive"] = False
            continue
        c["area"] = int(len(xx))
        c["cols"] = rgb[yy + y0, xx + x0]
        c["xs"] = xx + x0
        c["ys"] = yy + y0
        c["sum"] = c["cols"].sum(axis=0).astype(np.float64)
        fill, res = fit_gradient(c["cols"], c["xs"], c["ys"], width, height)
        c["fill"] = fill
        c["res"] = res
    comps = [c for c in comps if c["alive"]]

    adj = {c["id"]: set() for c in comps}
    for axis in (0, 1):
        if axis == 0:
            a1, a2 = comp_map[:-1, :], comp_map[1:, :]
        else:
            a1, a2 = comp_map[:, :-1], comp_map[:, 1:]
        m = (a1 != a2) & (a1 > 0) & (a2 > 0)
        pairs = np.unique(np.stack([a1[m], a2[m]], axis=1), axis=0)
        for u, v in pairs:
            if int(u) in adj and int(v) in adj:
                adj[int(u)].add(int(v))
                adj[int(v)].add(int(u))
    byid = {c["id"]: c for c in comps}
    heap = []

    def edge_score(a, b):
        ma = a["sum"] / max(a["area"], 1)
        mb = b["sum"] / max(b["area"], 1)
        return float(np.linalg.norm(ma - mb))

    def push_pair(u, v):
        a, b = byid.get(u), byid.get(v)
        if not a or not b or not a["alive"] or not b["alive"]:
            return
        heapq.heappush(heap, (edge_score(a, b), u, v))

    for u in adj:
        for v in adj[u]:
            if u < v:
                push_pair(u, v)

    while heap:
        _, u, v = heapq.heappop(heap)
        a, b = byid.get(u), byid.get(v)
        if not a or not b or not a["alive"] or not b["alive"]:
            continue
        if v not in adj[u]:
            continue
        na, nb = len(a["xs"]), len(b["xs"])
        sa, sb = max(1, na // 1500), max(1, nb // 1500)
        cols = np.concatenate([a["cols"][::sa], b["cols"][::sb]], axis=0)
        xs2 = np.concatenate([a["xs"][::sa], b["xs"][::sb]])
        ys2 = np.concatenate([a["ys"][::sa], b["ys"][::sb]])
        fill, res = fit_gradient(cols, xs2, ys2, width, height)
        if res <= merge_thresh and res <= max(a["res"], b["res"]) * 1.35 + 2.0:
            keep, drop = (a, b) if u < v else (b, a)
            kid, did = keep["id"], drop["id"]
            keep["cols"] = np.concatenate([a["cols"], b["cols"]], axis=0)
            keep["xs"] = np.concatenate([a["xs"], b["xs"]])
            keep["ys"] = np.concatenate([a["ys"], b["ys"]])
            keep["area"] += drop["area"]
            keep["sum"] += drop["sum"]
            keep["fill"] = fill
            keep["res"] = res
            dy0, dy1, dx0, dx1 = drop["sl"]
            sub = comp_map[dy0:dy1, dx0:dx1] == did
            comp_map[dy0:dy1, dx0:dx1][sub] = kid
            ky0, ky1, kx0, kx1 = keep["sl"]
            keep["sl"] = (min(ky0, dy0), max(ky1, dy1),
                          min(kx0, dx0), max(kx1, dx1))
            drop["alive"] = False
            for w in adj[did]:
                adj[w].discard(did)
                if w != kid and byid.get(w) and byid[w]["alive"]:
                    adj[kid].add(w)
                    adj[w].add(kid)
                    push_pair(kid, w)

    alive = [c for c in comps if c["alive"] and c["area"] >= min_area]
    alive.sort(key=lambda c: -c["area"])
    layers = []
    for c in alive:
        ys2, xs2 = np.where(comp_map == c["id"])
        if len(xs2) == 0:
            continue
        y0, y1 = ys2.min(), ys2.max() + 1
        x0, x1 = xs2.min(), xs2.max() + 1
        sub = comp_map[y0:y1, x0:x1] == c["id"]
        pad = 4
        base = np.zeros((sub.shape[0] + 2 * pad, sub.shape[1] + 2 * pad),
                        np.uint8)
        base[pad:pad + sub.shape[0], pad:pad + sub.shape[1]] = sub.astype(np.uint8) * 255
        if trace_scale > 1:
            up = np.asarray(Image.fromarray(base).resize(
                (base.shape[1] * trace_scale, base.shape[0] * trace_scale),
                Image.BILINEAR)).astype(np.float32) / 255.0
            if blur_sigma > 0:
                up = gaussian_filter(up, sigma=blur_sigma)
            canvas = up > 0.5
            ox = (x0 - pad) * trace_scale
            oy = (y0 - pad) * trace_scale
        else:
            canvas = base > 127
            ox, oy = x0 - pad, y0 - pad
        curves = trace_mask(canvas, ox, oy, scale=trace_scale,
                            turd=max(2, 2 * trace_scale), opttol=0.45)
        if not curves:
            continue
        fill, _ = fit_gradient(c["cols"], c["xs"], c["ys"], width, height)
        layers.append((fill, curves))

    # Smooth silhouette for the tile clip.
    base = (alpha > 128).astype(np.uint8) * 255
    up = np.asarray(Image.fromarray(base).resize((2048, 2048), Image.BILINEAR)
                    ).astype(np.float32) / 255.0
    amask = gaussian_filter(up, 1.0) > 0.5
    alpha_curves = trace_mask(amask, 0, 0, scale=2, turd=8, opttol=0.45)
    return {
        "alpha": compact_curves(alpha_curves),
        "layers": [[compact_fill(fill), compact_curves(cv)]
                   for fill, cv in layers],
    }


def format_json(data):
    """Readable JSON: one curve per line, compact numeric arrays."""
    def compact(x):
        return json.dumps(x, separators=(",", ":"))

    lines = ["{"]
    names = list(data.keys())
    for i, name in enumerate(names):
        entry = data[name]
        lines.append(f"  {json.dumps(name)}: {{")
        lines.append('    "alpha": [')
        for k, c in enumerate(entry["alpha"]):
            lines.append("      " + compact(c)
                         + ("," if k < len(entry["alpha"]) - 1 else ""))
        lines.append("    ],")
        lines.append('    "layers": [')
        for k, (fill, curves) in enumerate(entry["layers"]):
            lines.append("      [")
            lines.append("        " + compact(fill) + ",")
            lines.append("        [")
            for m, c in enumerate(curves):
                lines.append("          " + compact(c)
                             + ("," if m < len(curves) - 1 else ""))
            lines.append("        ]")
            lines.append("      ]" + ("," if k < len(entry["layers"]) - 1 else ""))
        lines.append("    ]")
        lines.append("  }" + ("," if i < len(names) - 1 else ""))
    lines.append("}")
    return "\n".join(lines) + "\n"


def main():
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--refs", type=Path, required=True,
                        help="directory containing <reference name>.png tiles")
    parser.add_argument("--out", type=Path,
                        default=here / "lib" / "app-icon-vectors.json")
    parser.add_argument("--only", nargs="*", default=None,
                        help="reference names to trace (default: all)")
    args = parser.parse_args()

    existing = {}
    if args.out.exists():
        try:
            existing = json.loads(args.out.read_text())
        except Exception:
            existing = {}
    for ref_name, key, k, thresh, scale in ICON_SPECS:
        if args.only and ref_name not in args.only:
            continue
        src = args.refs / f"{ref_name}.png"
        if not src.exists():
            print(f"skip {ref_name}: missing {src}")
            continue
        t0 = time.time()
        entry = vectorize_reference(src, k=k, merge_thresh=thresh,
                                    trace_scale=scale)
        existing[key] = entry
        print(f"traced {ref_name} -> {key}: {len(entry['layers'])} layers "
              f"in {time.time() - t0:.1f}s")
    args.out.write_text(format_json(existing))
    print(f"wrote {args.out}")


if __name__ == "__main__":
    main()
