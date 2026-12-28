#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build separate PNG resources for the Darwin ImageIO/Onyx2D loader."""

import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile


GLYPHS = "8e8ed5dfbbf61cfafb51f2a5c491bbf12e6891e6"
ISO = "6c15c18932dd6722ee88fe0b2a90afc5db8897c3"


def fetch(cache, name, url, digest):
    path = cache / name
    if not path.exists() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        data = subprocess.check_output(["curl", "-fsSL", "--retry", "3", url])
        if hashlib.sha256(data).hexdigest() != digest:
            raise RuntimeError(f"checksum mismatch for {url}")
        path.write_bytes(data)
    return path


_VECTORS = None


def _load_vectors():
    global _VECTORS
    if _VECTORS is None:
        path = Path(__file__).resolve().parent / "lib" / "app-icon-vectors.json"
        _VECTORS = json.loads(path.read_text())
    return _VECTORS


def _vector_icon(name, size):
    """Render a vector-recreated icon (geometry + gradients, 1024-unit grid)."""
    import cairo

    entry = _load_vectors()[name]

    def path(c, curves):
        c.new_path()
        for cv in curves:
            c.move_to(cv[0], cv[1])
            i = 2
            while i < len(cv):
                if cv[i] == 0:
                    c.line_to(cv[i + 1], cv[i + 2])
                    c.line_to(cv[i + 3], cv[i + 4])
                    i += 5
                else:
                    c.curve_to(cv[i + 1], cv[i + 2], cv[i + 3], cv[i + 4],
                               cv[i + 5], cv[i + 6])
                    i += 7
            c.close_path()

    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
    c = cairo.Context(surf)
    c.scale(size / 1024.0, size / 1024.0)
    path(c, entry["alpha"])
    c.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
    c.save()
    c.clip()
    for fill, curves in entry["layers"]:
        kind = fill[0]
        if kind == 1:
            c.set_source_rgb(fill[1] / 255, fill[2] / 255, fill[3] / 255)
        elif kind == 3:
            g = cairo.LinearGradient(fill[1] * 1024, fill[2] * 1024,
                                     fill[3] * 1024, fill[4] * 1024)
            stops = fill[5:]
            for i in range(0, len(stops), 4):
                g.add_color_stop_rgb(stops[i], *(v / 255 for v in stops[i + 1:i + 4]))
            c.set_source(g)
        else:
            cx, cy = fill[1] * 1024, fill[2] * 1024
            g = cairo.RadialGradient(cx, cy, fill[3] * 1024,
                                     cx, cy, fill[4] * 1024)
            stops = fill[5:]
            for i in range(0, len(stops), 4):
                g.add_color_stop_rgb(stops[i], *(v / 255 for v in stops[i + 1:i + 4]))
            c.set_source(g)
        path(c, curves)
        c.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
        c.fill_preserve()
        c.set_line_width(2.0)
        c.stroke()
    c.restore()
    out = io.BytesIO()
    surf.write_to_png(out)
    return out.getvalue()


def finder(icons, size):
    """Finder icon recreated as scale-independent vector artwork."""
    return _vector_icon("Finder", size)


def center_artwork(png):
    """Center visible artwork in its transparent canvas without resizing it."""
    import cairo

    source = cairo.ImageSurface.create_from_png(io.BytesIO(png))
    width, height, stride = source.get_width(), source.get_height(), source.get_stride()
    pixels = source.get_data()
    alpha = 3 if sys.byteorder == "little" else 0
    points = [(x, y) for y in range(height) for x in range(width)
              if pixels[y * stride + x * 4 + alpha] >= 16]
    if not points:
        return png
    left = min(x for x, _ in points)
    right = max(x for x, _ in points) + 1
    top = min(y for _, y in points)
    bottom = max(y for _, y in points) + 1
    dx = round((width - left - right) / 2)
    dy = round((height - top - bottom) / 2)
    centered = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
    context = cairo.Context(centered)
    context.set_source_surface(source, dx, dy)
    context.paint()
    result = io.BytesIO()
    centered.write_to_png(result)
    return result.getvalue()


def finder_icns(icons):
    """Multi-size Finder icon: the same artwork at every ICNS element size."""
    import struct

    elements = [("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic11", 32),
                ("ic12", 64), ("ic07", 128), ("ic13", 256), ("ic08", 256),
                ("ic14", 512), ("ic09", 512)]
    cache = {}
    body = b""
    for tag, size in elements:
        if size not in cache:
            cache[size] = finder(icons, size)
        data = cache[size]
        body += tag.encode() + struct.pack(">I", 8 + len(data)) + data
    return b"icns" + struct.pack(">I", 8 + len(body)) + body


def build(out):
    cache = out / ".obj/desktop-icons"
    cache.mkdir(parents=True, exist_ok=True)
    archive = fetch(cache, "glyphs.tar.gz",
                    f"https://codeload.github.com/pearOS-bsd/glyphs/tar.gz/{GLYPHS}",
                    "8ad83702bee2f32d1c0d60701776c9a4fc5e82377dd5d430fa87d70adfbd0fa4")
    iso = f"https://raw.githubusercontent.com/pearOS-bsd/iso/{ISO}"
    terminal = fetch(cache, "Terminal.icns", f"{iso}/icons/Terminal.icns",
                     "ac1e7462a8eb7ec492ff5aced41b57524ca7377a816cd1a675dac37e975a38fd")
    license_file = fetch(cache, "iso-LICENSE", f"{iso}/LICENSE",
                         "ef3ca2dee0729b48ee312afe26ab2c3a323698e303961f333aaaf34e940f0495")

    with tempfile.TemporaryDirectory() as work:
        subprocess.run(["tar", "-xzf", archive, "-C", work], check=True)
        src = Path(work) / f"glyphs-{GLYPHS}"
        sys.path.insert(0, str(src))
        from artwork import icons, icns

        # The ISO's Terminal.icns contains PNG representations. Select the
        # same 128px size as the rendered assets without re-encoding it.
        resources = {
            "Terminal": {"AppIcon": icns.read_icns(terminal.read_bytes())["ic07"]},
            "Finder": {"AppIcon": finder(icons, 512),
                       "AppIcon.icns": finder_icns(icons)},
            "Dock": {
                "TrashIcon": center_artwork(icons.trash(128).png()),
                "DownloadsFolder": icons.folder(128, "arrow.down.circle").png(),
                "GenericFolderIcon": icons.folder(128).png(),
            },
        }
        for app, images in resources.items():
            dest = out / f"{app}.app/Contents/Resources"
            dest.mkdir(parents=True, exist_ok=True)
            for name, data in images.items():
                suffix = ".icns" if name.endswith(".icns") else ".png"
                (dest / f"{name.removesuffix('.icns')}{suffix}").write_bytes(data)
            if app == "Terminal":
                (dest / "iso-LICENSE").write_bytes(license_file.read_bytes())
            elif app == "Finder":
                (dest / "AppIcon-NOTICE").write_text(
                    "Finder artwork: pearOS XNU Edition (MIT) vector recreation\n"
                    "Geometry: scripts/lib/app-icon-vectors.json\n\n"
                    + (Path(__file__).resolve().parents[1] / "LICENSE").read_text())
            else:
                (dest / "glyphs-LICENSE").write_bytes((src / "LICENSE").read_bytes())
                (dest / "glyphs-NOTICE").write_text(
                    (src / "NOTICE").read_text()
                    + f"\nArtwork source: https://github.com/pearOS-bsd/glyphs/tree/{GLYPHS}\n")


if __name__ == "__main__":
    build(Path(sys.argv[1]))
