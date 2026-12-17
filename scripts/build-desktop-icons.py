#!/usr/bin/env python3
"""Build separate PNG resources for the Darwin ImageIO/Onyx2D loader."""

import hashlib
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


def finder(icons, size):
    """Original MIT-licensed split-face artwork on the glyphs 1024-unit grid."""
    import cairo

    canvas = icons.Canvas(size)
    c = canvas.c

    def tile(ctx):
        icons.squircle(ctx, 96, 96, 832, 832)

    canvas.shadow(tile)
    tile(c)
    c.clip()
    c.set_source(icons.vgrad(96, 928, (67, 202, 255), (0, 105, 243)))
    c.paint()

    # The light half's silhouette forms the forehead, nose and chin.
    c.move_to(592, 80)
    c.curve_to(506, 202, 446, 382, 432, 522)
    c.curve_to(430, 540, 438, 548, 456, 548)
    c.line_to(560, 548)
    c.curve_to(553, 678, 571, 834, 610, 944)
    c.line_to(944, 944)
    c.line_to(944, 80)
    c.close_path()
    c.set_source(icons.vgrad(96, 928, (255, 255, 255), (218, 238, 255)))
    c.fill()

    # A single smile spans both profiles, even at small Dock sizes.
    c.set_source_rgb(0.035, 0.07, 0.14)
    c.set_line_cap(cairo.LINE_CAP_ROUND)
    c.set_line_width(40)
    for x in (312, 712):
        c.move_to(x, 312)
        c.line_to(x, 392)
    c.stroke()
    c.set_line_width(34)
    c.move_to(260, 652)
    c.curve_to(390, 773, 634, 773, 764, 652)
    c.stroke()
    return canvas.png()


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
            "Finder": {"AppIcon": finder(icons, 128)},
            "Dock": {
                "TrashIcon": icons.trash(128).png(),
                "DownloadsFolder": icons.folder(128, "arrow.down.circle").png(),
                "GenericFolderIcon": icons.folder(128).png(),
            },
        }
        for app, images in resources.items():
            dest = out / f"{app}.app/Contents/Resources"
            dest.mkdir(parents=True, exist_ok=True)
            for name, data in images.items():
                (dest / f"{name}.png").write_bytes(data)
            if app == "Terminal":
                (dest / "iso-LICENSE").write_bytes(license_file.read_bytes())
            elif app == "Finder":
                (dest / "AppIcon-NOTICE").write_text(
                    "Finder artwork: pearOS XNU Edition (MIT)\n"
                    "Source: scripts/build-desktop-icons.py, finder()\n\n"
                    + (Path(__file__).resolve().parents[1] / "LICENSE").read_text())
            else:
                (dest / "glyphs-LICENSE").write_bytes((src / "LICENSE").read_bytes())
                (dest / "glyphs-NOTICE").write_text(
                    (src / "NOTICE").read_text()
                    + f"\nArtwork source: https://github.com/pearOS-bsd/glyphs/tree/{GLYPHS}\n")


if __name__ == "__main__":
    build(Path(sys.argv[1]))
