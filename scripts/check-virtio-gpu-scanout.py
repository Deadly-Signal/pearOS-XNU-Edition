#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Check the VirtIO GPU text console served by the pearOS display service.

The kernel video console renders kernel log and shell text into the scanout the
VirtIO GPU driver attached, and the driver refreshes the host with
TRANSFER_TO_HOST_2D + RESOURCE_FLUSH. This tool asks QEMU for a screendump and
verifies that the 1280x720 scanout carries text and the console's solid marker,
so a broken attach or present fails the boot test instead of only appearing on
a screen nobody watches.
"""
import json
import socket
import sys
import time

EXPECTED = (1280, 720)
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


def console_window_visible(width, height, pixels):
    """Recognize Console's rendered source sidebar and message canvas.

    Console can visibly order its window before its launch callback returns, so
    a log emitted after makeKeyAndOrderFront is not a reliable readiness signal.
    Match the selected source row and message stripes in light mode, or the
    sidebar and message backgrounds in dark mode.
    """
    if width < 1024 or height < 720:
        return False

    sidebar_rows = 0
    selected_source = 0
    for y in range(96, 590, 2):
        for x in range(145, min(340, width), 2):
            r, g, b = pixel(pixels, width, x, y)
            if 36 <= r <= 40 and abs(r - g) <= 1 and abs(r - b) <= 1:
                sidebar_rows += 1
            if color_matches((r, g, b), (1, 1, 128)):
                selected_source += 1

    message_canvas = 0
    light_stripes = 0
    white_stripes = 0
    for y in range(170, min(590, height), 2):
        for x in range(350, width, 2):
            r, g, b = pixel(pixels, width, x, y)
            if abs(r - 23) <= 2 and abs(g - 24) <= 2 and abs(b - 25) <= 2:
                message_canvas += 1
            if x < width - 160 and y < 540:
                if (r, g, b) == (245, 245, 245):
                    light_stripes += 1
                if (r, g, b) == (255, 255, 255):
                    white_stripes += 1

    return ((sidebar_rows >= 1500 and message_canvas >= 30000) or
            (selected_source >= 250 and light_stripes >= 15000 and white_stripes >= 15000))


def find_terminal_text(width, height, pixels, search=None):
    """Locate the second line (`hhhhhhhh`) of `echo hhhhhhhh` in Terminal.

    The actual glyph width depends on the resolved font, so group the bright
    columns of each text line and find eight narrow, evenly spaced glyphs on
    the dark Terminal canvas. The window can be placed anywhere by the
    compositor; scan the upper content region (above the Dock) and return the
    output line's top-left ink coordinate.

    search optionally restricts the scan to an (x0, y0, x1, y1) rectangle.
    """
    if search is not None:
        x0, y0, x1, y1 = search
        left, right = max(0, x0), min(width, x1)
        top, bottom = max(0, y0), min(height - 8, y1)
    else:
        left, right = 48, max(49, min(width - 48, width))
        top, bottom = 80, min(height - 8, 660)

    def canvas(x, y):
        # Terminal's dark canvas has a blue tint; the title bar is neutral
        # and carries the window title, which must not satisfy the check.
        r, g, b = pixel(pixels, width, x, y)
        return max(r, g, b) < 60 and b >= r + 5

    def surround(x, y):
        # Include the thin antialiased window border beside the first glyph.
        r, g, b = pixel(pixels, width, x, y)
        return max(r, g, b) < 100 and b >= r + 3

    rows = []
    for y in range(top, bottom):
        runs = []
        for x in range(left, right):
            if min(pixel(pixels, width, x, y)) <= 85:
                continue
            if not runs or x > runs[-1][1] + 1:
                runs.append([x, x])
            else:
                runs[-1][1] = x
        if any(end - start + 1 <= 12 and start > 0 and end + 1 < width and
               surround(start - 1, y) and surround(end + 1, y)
               for start, end in runs):
            rows.append(y)
    bands = []
    for y in rows:
        if not bands or y > bands[-1][-1] + 1:
            bands.append([y])
        else:
            bands[-1].append(y)
    for band in bands:
        if not 4 <= len(band) <= 20:
            continue
        columns = [
            x for x in range(left, right)
            if any(min(pixel(pixels, width, x, y)) > 85 for y in band)
        ]
        runs = []
        if columns:
            start = previous = columns[0]
            for x in columns[1:]:
                if x > previous + 1:
                    runs.append((start, previous))
                    start = x
                previous = x
            runs.append((start, previous))
        for index in range(max(0, len(runs) - 7)):
            glyphs = runs[index:index + 8]
            widths = [end - start + 1 for start, end in glyphs]
            pitches = [glyphs[k + 1][0] - glyphs[k][0] for k in range(7)]
            gaps = [glyphs[k + 1][0] - glyphs[k][1] - 1 for k in range(7)]
            if not (2 <= min(widths) and max(widths) <= 10 and
                    min(gaps) >= 2 and max(pitches) - min(pitches) <= 2):
                continue
            # Each repeated h spans the full line height; punctuation and
            # mixed prompt words have blank rows and must not match.
            signatures = [
                tuple(
                    sum(min(pixel(pixels, width, x, y)) > 85
                        for x in range(start, end + 1))
                    for y in band)
                for start, end in glyphs
            ]
            if any(min(signature) == 0 or
                   not 15 <= sum(signature) <= 50
                   for signature in signatures):
                continue
            background_y = min(height - 1, band[-1] + 4)
            if (canvas(glyphs[0][0], background_y) and
                    canvas(glyphs[-1][1], background_y)):
                return glyphs[0][0], band[0]
    return None


def terminal_text(width, height, pixels, dx=0, dy=0, exact=None):
    search = None
    if exact is not None:
        # Search only near the expected new position so the drag assertion
        # proves the text moved with the window rather than staying put.
        search = (exact[0] - 12, exact[1] - 12,
                  exact[0] + 100, exact[1] + 24)
    found = find_terminal_text(width, height, pixels, search=search)
    if found is None:
        return False
    if exact is not None:
        return abs(found[0] - exact[0]) <= 6 and abs(found[1] - exact[1]) <= 6
    return dx == 0 and dy == 0


def find_titlebar_bounds(width, height, pixels, text_pos):
    """Return (left, top, right, bottom) of the title bar above Terminal text."""
    text_x, text_y = text_pos

    def neutral(x, y):
        r, g, b = pixel(pixels, width, x, y)
        return (max(r, g, b) - min(r, g, b) <= 8 and
                (r >= 190 or 25 <= r <= 70))

    marked = []
    for y in range(max(0, text_y - 140), min(height, text_y - 1)):
        hits = sum(neutral(x, y)
                   for x in range(max(0, text_x), min(width, text_x + 600)))
        if hits >= 250:
            marked.append(y)
    bands = []
    for y in marked:
        if not bands or y > bands[-1][-1] + 1:
            bands.append([y])
        else:
            bands[-1].append(y)
    for band in reversed(bands):
        if len(band) < 8:
            continue
        top, bottom = band[0], band[-1]
        needed = max(4, (bottom - top + 1) // 2)
        columns = [
            x for x in range(width)
            if sum(neutral(x, y) for y in range(top, bottom + 1)) >= needed
        ]
        if not columns:
            continue
        left = columns[0]
        right = left
        for x in columns[1:]:
            if x - right > 40:
                break
            right = x
        right += 1
        if right - left < 200:
            continue
        return left, top, right, bottom
    return None


def find_titlebar_anchor(width, height, pixels, text_pos):
    """Find a draggable point on Terminal's light or dark title bar."""
    bounds = find_titlebar_bounds(width, height, pixels, text_pos)
    if bounds is None:
        return None
    left, top, right, bottom = bounds
    return min(right - 40, left + 140), (top + bottom) // 2


def icon_spec_present(width, height, pixels, spec):
    """Return True if the Dock tile at (cx, cy) shows the expected artwork.

    Every pinned app must render its bundled icon (not a flat placeholder or
    the grey tile fallback). KIND selects a colour signature observed on the
    real bundle artwork:
      blue     Finder's blue/light face
      green    Activity Monitor's green pulse trace
      orange   Calculator / TextEdit / Script Editor's amber page/digit art
      light    TextEdit / Script Editor's white page
      dark     Terminal's dark tile
      console  Console's blue-grey terminal chrome
      trash    Trash's blue/white artwork
    """
    _, cx, cy, size, kind = spec
    half = max(4, size // 2)
    counts = {"blue": 0, "green": 0, "orange": 0, "light": 0, "dark": 0}
    for y in range(max(0, cy - half), min(height, cy + half)):
        for x in range(max(0, cx - half), min(width, cx + half)):
            r, g, b = pixel(pixels, width, x, y)
            if b > 130 and g > 55 and b > r * 1.25:
                counts["blue"] += 1
            if g > 145 and r < 110 and b < 170:
                counts["green"] += 1
            if r > 170 and 70 < g < 195 and b < 120 and r > b + 70:
                counts["orange"] += 1
            if r > 190 and g > 190 and b > 190:
                counts["light"] += 1
            if max(r, g, b) < 90:
                counts["dark"] += 1
    return {
        "blue": counts["blue"] >= 64,
        "green": counts["green"] >= 8,
        "orange": counts["orange"] >= 30,
        "light": counts["light"] >= 64,
        "dark": counts["dark"] >= 400,
        "activity": counts["green"] >= 60,
        "console": counts["blue"] >= 40 and counts["light"] >= 40,
        "trash": counts["blue"] >= 80 and counts["light"] >= 80,
    }.get(kind, False)


def find_traffic_lights(width, height, pixels, text_pos):
    """Locate the coloured close/minimize/zoom buttons of the focused window.

    Returns (x, y) centres for red, yellow and green when each disc has
    enough strongly coloured pixels in the title-bar region above the prompt.
    """
    bounds = find_titlebar_bounds(width, height, pixels, text_pos)
    if bounds is None:
        return None
    left, y0, right, y1 = bounds
    x0, x1 = left, min(right, left + 180)
    buckets = {"red": [], "yellow": [], "green": []}
    for y in range(y0, min(height, y1 + 1)):
        for x in range(x0, x1):
            r, g, b = pixel(pixels, width, x, y)
            if r > 170 and g < 125 and b < 130 and r > g + 60:
                buckets["red"].append((x, y))
            elif r > 180 and g > 130 and b < 110 and r > b + 80:
                buckets["yellow"].append((x, y))
            elif g > 130 and r < 140 and b < 140 and g > r + 40 and g > b + 30:
                buckets["green"].append((x, y))
    result = {}
    for name, points in buckets.items():
        if len(points) < 20:
            return None
        result[name] = (
            round(sum(x for x, _ in points) / len(points)),
            round(sum(y for _, y in points) / len(points)))
    return result


def main():
    minimum = MIN_LIT
    pearfb_marker = False
    window_swatch = False
    appkit_state = None
    appkit_layer = False
    desktop_wallpaper = False
    console_window = False
    desktop_icons = None
    args = sys.argv[1:]
    calculator = "--calculator" in args
    if calculator:
        args.remove("--calculator")
    desktop_icon_specs = []
    while "--desktop-icon" in args:
        index = args.index("--desktop-icon")
        if len(args) < index + 5:
            sys.exit("--desktop-icon requires NAME X Y SIZE KIND")
        desktop_icon_specs.append((
            args[index + 1], int(args[index + 2]), int(args[index + 3]),
            int(args[index + 4]), args[index + 5]))
        del args[index:index + 6]
    terminal = "--terminal-text" in args
    terminal_at = None
    print_terminal_position = "--print-terminal-position" in args
    if print_terminal_position:
        args.remove("--print-terminal-position")
    if "--terminal-at" in args:
        index = args.index("--terminal-at")
        terminal_at = tuple(map(int, args[index + 1:index + 3]))
        del args[index:index + 3]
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
    if "--console-window" in args:
        console_window = True
        args.remove("--console-window")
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
                       "[--desktop-wallpaper] [--console-window] [--terminal-text] "
                       "[--desktop-icons FX FY TX TY SIZE] "
                       "QMP-PORT SCREENSHOT")
    port, path = int(args[0]), args[1]
    deadline = time.monotonic() + (
        60 if terminal else 15
        if desktop_wallpaper or appkit_state or console_window else 0)
    while True:
        qmp_dump(port, path)
        width, height, pixels = parse_ppm(path)
        sampled_colors = (desktop_wallpaper_colors(width, height, pixels)
                          if desktop_wallpaper else 0)
        # Icon callbacks precede the queued backing redraw and GPU present.
        ready = not desktop_wallpaper or sampled_colors >= 256
        if calculator:
            # Basic mode draws five orange operators on a 54-point grid.
            # Exclude the Dock icon and require ink in each separate row.
            orange = set()
            for y in range(32, height - 85, 3):
                for x in range(0, width, 3):
                    r, g, b = pixel(pixels, width, x, y)
                    if r > 225 and 105 < g < 180 and b < 45:
                        orange.add((x, y))
            ready = ready and sum(all((x, y + i * 54) in orange for i in range(5))
                                  for x, y in orange) >= 20
        if terminal:
            ready = ready and terminal_text(
                width, height, pixels, *offset, exact=terminal_at)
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
            # Terminal now uses its dark Tahoe-style tile with a white
            # prompt; check the tile mass rather than the retired green glyph.
            terminal_dark = sum(max(r, g, b) < 90
                                for r, g, b in samples(tx, ty))
            ready = ready and finder_blue >= 64 and terminal_dark >= 400
        if desktop_icon_specs:
            ready = ready and all(icon_spec_present(
                width, height, pixels, spec) for spec in desktop_icon_specs)
        console_ready = True
        if console_window:
            console_ready = console_window_visible(width, height, pixels)
            ready = ready and console_ready
        if ready:
            break
        if time.monotonic() >= deadline:
            break
        time.sleep(0.1)

    if calculator and not ready:
        sys.exit(f"FAIL: Calculator operator column did not render in {path}")
    if console_window and not console_ready:
        sys.exit(f"FAIL: Console source sidebar and message pane did not render in {path}")
    if terminal:
        if not ready:
            sys.exit(f"FAIL: missing upright Terminal output in {path}")
        found = find_terminal_text(width, height, pixels)
        if print_terminal_position and found:
            print(f"terminal: {found[0]} {found[1]}")
            anchor = find_titlebar_anchor(width, height, pixels, found)
            if anchor:
                print(f"titlebar: {anchor[0]} {anchor[1]}")
            lights = find_traffic_lights(width, height, pixels, found)
            if lights:
                print("traffic: %d %d %d %d %d %d" % (
                    lights["red"][0], lights["red"][1],
                    lights["yellow"][0], lights["yellow"][1],
                    lights["green"][0], lights["green"][1]))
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
    if console_window:
        print("PASS: Console source sidebar and message pane are visible in GPU scanout")
    if desktop_icons:
        if finder_blue < 64:
            sys.exit(f"Finder Dock icon artwork is not visible ({finder_blue} blue pixels)")
        if terminal_dark < 400:
            sys.exit(f"Terminal Dock icon artwork is not visible ({terminal_dark} dark pixels)")
        print(f"PASS: Dock Finder/Terminal artwork visible "
              f"({finder_blue} Finder-blue, {terminal_dark} Terminal-dark pixels)")
    if window_swatch:
        print(f"PASS: VirtIO GPU scanout {width}x{height} shows the "
              "WindowServer client swatch")
    elif not desktop_wallpaper and not appkit_state:
        print(f"PASS: VirtIO GPU console {width}x{height} shows {lit} text pixels "
              "and its refresh marker" +
              (" plus the userspace marker" if pearfb_marker else ""))


if __name__ == "__main__":
    main()
