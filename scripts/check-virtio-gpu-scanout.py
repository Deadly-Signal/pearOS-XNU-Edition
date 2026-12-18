#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Check the VirtIO GPU text console served by the pearOS display service.

The kernel video console renders kernel log and shell text into the scanout the
VirtIO GPU driver attached, and the driver refreshes the host with
TRANSFER_TO_HOST_2D + RESOURCE_FLUSH. This tool asks QEMU for a screendump and
verifies that the 1024x768 scanout carries text and the console's solid marker,
so a broken attach or present fails the boot test instead of only appearing on
a screen nobody watches.
"""
import json
import socket
import sys
import time

EXPECTED = (1024, 768)
MARKER = 16  # solid white square the console paints in the bottom-left corner
# Text must be visible: the boot log and the console banner fill the top rows.
MIN_LIT = 200


def qmp_execute(sock, replies, command, arguments=None):
    request = {"execute": command}
    if arguments is not None:
        request["arguments"] = arguments
    sock.sendall(json.dumps(request).encode() + b"\n")
    # QMP interleaves asynchronous events with replies.
    for line in replies:
        response = json.loads(line)
        if "error" in response:
            sys.exit(f"QMP {command}: {response['error']['desc']}")
        if "return" in response:
            return response["return"]
    sys.exit(f"QMP disconnected during {command}")


def qmp_dump(port, path):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        with sock.makefile("rb") as replies:
            if "QMP" not in json.loads(replies.readline()):
                sys.exit("missing QMP greeting")
            qmp_execute(sock, replies, "qmp_capabilities")
            qmp_execute(sock, replies, "screendump", {"filename": path})


def parse_ppm(path):
    with open(path, "rb") as image:
        magic = image.readline().split()
        if magic != [b"P6"]:
            sys.exit(f"scanout is not a binary PPM: {magic!r}")
        line = image.readline()
        while line.startswith(b"#"):
            line = image.readline()
        width, height = (int(value) for value in line.split())
        if int(image.readline()) != 255:
            sys.exit("expected 8-bit PPM samples")
        if (width, height) != EXPECTED:
            sys.exit(f"expected {EXPECTED[0]}x{EXPECTED[1]}, got {width}x{height}")
        pixels = image.read()
        if len(pixels) != width * height * 3:
            sys.exit("truncated PPM pixel data")
        return width, height, pixels


def pixel(pixels, width, x, y):
    offset = (y * width + x) * 3
    return tuple(pixels[offset:offset + 3])


def color_matches(actual, expected, tolerance=4):
    return all(abs(channel - target) <= tolerance
               for channel, target in zip(actual, expected))


def desktop_wallpaper_colors(width, height, pixels):
    """Count sampled wallpaper colors away from the Dock and top-edge UI."""
    colors = set()
    left, right = width // 12, width - width // 12
    top, bottom = 48, height - 96
    for y in range(top, max(top, bottom), 4):
        for x in range(left, right, 4):
            colors.add(pixel(pixels, width, x, y))
    return len(colors)


def terminal_text(width, height, pixels, dx=0, dy=0):
    # The second line of `echo hhhhhhhh` starts at column zero. In the
    # default 6x12 mono cells each h has a single ascender above two stems.
    # Look near the top left of the 1024x768 fixture's Terminal content.
    for y in range(330 + dy, min(height - 8, 345 + dy)):
        for x in range(78 + dx, min(width - 48, 88 + dx)):
            def ink(row):
                return sum(min(pixel(pixels, width, col, y + row)) > 85
                           for col in range(x, x + 48))
            if 6 <= ink(0) <= 11 and ink(6) >= 14 and ink(5) >= 14 and ink(-1) < 4:
                return True
    return False


def main():
    minimum = MIN_LIT
    pearfb_marker = False
    window_swatch = False
    appkit_state = None
    appkit_layer = False
    desktop_wallpaper = False
    desktop_icons = None
    args = sys.argv[1:]
    terminal = "--terminal-text" in args
    offset = (0, 0)
    if "--terminal-offset" in args:
        index = args.index("--terminal-offset")
        offset = tuple(map(int, args[index + 1:index + 3]))
        del args[index:index + 3]
    if terminal:
        args.remove("--terminal-text")
    if "--min-lit" in args:
        index = args.index("--min-lit")
        minimum = int(args[index + 1])
        del args[index:index + 2]
    if "--pearfb-marker" in args:
        pearfb_marker = True
        args.remove("--pearfb-marker")
    if "--window-swatch" in args:
        window_swatch = True
        args.remove("--window-swatch")
    if "--appkit-green" in args:
        appkit_state = "green"
        args.remove("--appkit-green")
    if "--appkit-blue" in args:
        appkit_state = "blue"
        args.remove("--appkit-blue")
    if "--appkit-layer" in args:
        appkit_layer = True
        args.remove("--appkit-layer")
    if "--desktop-wallpaper" in args:
        desktop_wallpaper = True
        args.remove("--desktop-wallpaper")
    if "--desktop-icons" in args:
        index = args.index("--desktop-icons")
        if len(args) < index + 6:
            sys.exit("--desktop-icons requires Finder and Terminal centers plus icon size")
        desktop_icons = tuple(int(value) for value in args[index + 1:index + 6])
        del args[index:index + 6]
    if len(args) != 2:
        sys.exit("usage: check-virtio-gpu-scanout.py [--min-lit N] "
                 "[--pearfb-marker] [--window-swatch] "
                 "[--appkit-green|--appkit-blue] [--appkit-layer] "
                      "[--desktop-wallpaper] [--terminal-text] [--desktop-icons FX FY TX TY SIZE] "
                      "QMP-PORT SCREENSHOT")
    port, path = int(args[0]), args[1]
    deadline = time.monotonic() + (60 if terminal else 15 if desktop_wallpaper or appkit_state else 0)
    while True:
        qmp_dump(port, path)
        width, height, pixels = parse_ppm(path)
        sampled_colors = (desktop_wallpaper_colors(width, height, pixels)
                          if desktop_wallpaper else 0)
        # Icon callbacks precede the queued backing redraw and GPU present.
        ready = not desktop_wallpaper or sampled_colors >= 256
        if terminal:
            ready = ready and terminal_text(width, height, pixels, *offset)
        if appkit_state:
            # Window ordering and compositor scanout complete asynchronously.
            expected = (31, 184, 61) if appkit_state == "green" else (31, 82, 219)
            ready = any(color_matches(pixel(pixels, width, x, y), expected, 2)
                        for y in range(80, height - 80, 8)
                        for x in range(80, width - 80, 8))
        if desktop_icons:
            fx, fy, tx, ty, size = desktop_icons
            half = size // 2

            def samples(cx, cy):
                for y in range(max(0, cy - half), min(height, cy + half)):
                    for x in range(max(0, cx - half), min(width, cx + half)):
                        yield pixel(pixels, width, x, y)

            finder_blue = sum(b > 130 and g > 55 and b > r * 1.25
                              for r, g, b in samples(fx, fy))
            terminal_green = sum(g > 145 and r < 110 and b < 170
                                 for r, g, b in samples(tx, ty))
            ready = ready and finder_blue >= 64 and terminal_green >= 8
        if ready:
            break
        if time.monotonic() >= deadline:
            break
        time.sleep(0.1)

    if terminal:
        if not ready:
            sys.exit(f"FAIL: missing upright Terminal output in {path}")
        print("PASS: upright Terminal shell output visible below the command")
    lit = 0
    for y in range(0, min(height, 256)):
        for x in range(width):
            if any(channel > 128 for channel in pixel(pixels, width, x, y)):
                lit += 1
    # A live compositor intentionally replaces the kernel text plane. In that
    # phase the exact WindowServer client pixel is the assertion; the console
    # markers were already checked before the first client scene was drawn.
    if not window_swatch and not desktop_wallpaper and not appkit_state:
        for x, y in ((1, height - 1), (MARKER - 2, height - MARKER + 1)):
            actual = pixel(pixels, width, x, y)
            if actual != (255, 255, 255):
                sys.exit(f"console marker at {x},{y}: expected white, got {actual}")
        if lit < minimum:
            sys.exit(f"expected console text on the scanout, found {lit} lit pixels")
    if pearfb_marker and not window_swatch:
        marker = pixel(pixels, width, width - 12, height - 12)
        if marker != (0, 255, 0):
            sys.exit("userspace marker at bottom-right: expected green, "
                     f"got {marker}")
    if window_swatch:
        swatch = pixel(pixels, width, 336, 220)
        if swatch != (224, 64, 32):
            sys.exit("WindowServer swatch at 336,220: expected (224, 64, 32), "
                     f"got {swatch}")
    if appkit_state:
        # Search the visible content area instead of assuming a compositor
        # origin or titlebar offset; window placement is intentionally policy-
        # controlled by WindowServer.
        expected = (31, 184, 61) if appkit_state == "green" else (31, 82, 219)
        color_pixels = 0
        for y in range(80, height - 80):
            for x in range(80, width - 80):
                r, g, b = pixel(pixels, width, x, y)
                if (abs(r - expected[0]) <= 2 and
                        abs(g - expected[1]) <= 2 and
                        abs(b - expected[2]) <= 2):
                    color_pixels += 1
        if color_pixels < 1000:
            sys.exit(f"AppKit {appkit_state} view color: expected at least "
                     f"1000 pixels near {expected}, found {color_pixels}")
        print(f"PASS: AppKit {appkit_state} view rendered {color_pixels} pixels")
        if appkit_layer:
            # The inset is painted by CALayer.renderInContext:, not the view's
            # CoreGraphics fill; verify the QuartzCore path independently.
            layer_color = (242, 46, 20) if appkit_state == "green" else (255, 199, 20)
            layer_pixels = 0
            for y in range(80, height - 80):
                for x in range(80, width - 80):
                    r, g, b = pixel(pixels, width, x, y)
                    if (abs(r - layer_color[0]) <= 2 and
                            abs(g - layer_color[1]) <= 2 and
                            abs(b - layer_color[2]) <= 2):
                        layer_pixels += 1
            if layer_pixels < 1000:
                sys.exit(f"QuartzCore inset color: expected at least 1000 "
                         f"pixels near {layer_color}, found {layer_pixels}")
            print(f"PASS: QuartzCore layer rendered {layer_pixels} pixels")
    if desktop_wallpaper:
        if sampled_colors < 256:
            sys.exit("bundled wallpaper did not become visible behind the desktop "
                     f"(only {sampled_colors} sampled colors)")
        # The kernel console's white refresh marker must disappear once
        # WindowServer owns scanout; otherwise its text plane covers the
        # wallpaper even though the wallpaper colors are present underneath.
        for x, y in ((1, height - 1), (MARKER - 2, height - MARKER + 1)):
            actual = pixel(pixels, width, x, y)
            if actual == (255, 255, 255):
                sys.exit(f"kernel console marker remains over the desktop at "
                         f"{x},{y}")
        print(f"PASS: upstream Dock wallpaper is visible ({sampled_colors} sampled colors)")
    if desktop_icons:
        if finder_blue < 64:
            sys.exit(f"Finder Dock icon artwork is not visible ({finder_blue} blue pixels)")
        if terminal_green < 8:
            sys.exit(f"Terminal Dock icon artwork is not visible ({terminal_green} green pixels)")
        print(f"PASS: Dock Finder/Terminal artwork visible "
              f"({finder_blue} Finder-blue, {terminal_green} Terminal-green pixels)")
    if window_swatch:
        print(f"PASS: VirtIO GPU scanout {width}x{height} shows the "
              "WindowServer client swatch")
    elif not desktop_wallpaper and not appkit_state:
        print(f"PASS: VirtIO GPU console {width}x{height} shows {lit} text pixels "
              "and its refresh marker" +
              (" plus the userspace marker" if pearfb_marker else ""))


if __name__ == "__main__":
    main()
