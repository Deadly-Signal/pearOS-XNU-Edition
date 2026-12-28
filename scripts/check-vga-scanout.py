#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Assert real XNU text on a QEMU VGA scanout, not just non-black pixels.

Use the pinned kernel's 8x16 ISO font and recognize its monochrome glyphs in
a QMP screendump. A firmware splash or old test pattern cannot satisfy this.
"""
import argparse
import json
from pathlib import Path
import re
import socket
import sys
import time

FONT = Path(__file__).resolve().parents[1] / "xnu/osfmk/console/iso_font.c"
CELL_WIDTH = 8
CELL_HEIGHT = 16
THRESHOLD = bytes([0] * 128 + [1] * 128)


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


def qmp_check(port, path, block_drive):
    """Dump the scanout and optionally verify that QEMU serviced a disk flush."""
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        with sock.makefile("rb") as replies:
            if "QMP" not in json.loads(replies.readline()):
                sys.exit("missing QMP greeting")
            qmp_execute(sock, replies, "qmp_capabilities")
            qmp_execute(sock, replies, "screendump", {"filename": path})
            if block_drive is not None:
                for entry in qmp_execute(sock, replies, "query-blockstats"):
                    if entry.get("device") == block_drive:
                        stats = entry["stats"]
                        if (stats["flush_operations"] > 0
                                and stats["failed_flush_operations"] == 0):
                            print(f"PASS: QEMU completed {stats['flush_operations']} "
                                  "VirtIO disk cache flush(es)")
                            return
                        break
                sys.exit(f"FAIL: no successful cache flush for {block_drive}")


def parse_ppm(path):
    """Return (width, height, pixel bytes) for a binary PPM."""
    data = Path(path).read_bytes()
    fields, index = [], 0
    while len(fields) < 4:
        while index < len(data) and data[index:index + 1].isspace():
            index += 1
        if index >= len(data):
            raise ValueError("truncated PPM header")
        if data[index:index + 1] == b"#":
            end = data.find(b"\n", index)
            if end == -1:
                raise ValueError("unterminated PPM comment")
            index = end + 1
            continue
        end = index
        while end < len(data) and not data[end:end + 1].isspace():
            end += 1
        fields.append(data[index:end])
        index = end
    magic, width, height, maximum = fields
    width, height = int(width), int(height)
    pixels = data[index + 1:]
    if (magic != b"P6" or maximum != b"255" or width <= 0 or height <= 0
            or len(pixels) != width * height * 3):
        raise ValueError("invalid VGA PPM geometry or pixel payload")
    return width, height, pixels


def load_font(path):
    """Read the font actually compiled into the pinned XNU kernel."""
    source = Path(path).read_text(encoding="utf-8")
    body = source.split("iso_font[256 * 16] = {", 1)[1].split("};", 1)[0]
    raw = bytes(int(v, 16) for v in re.findall(r"0x([0-9a-fA-F]{2})\b", body))
    if len(raw) != 256 * CELL_HEIGHT:
        raise ValueError("unexpected XNU ISO font size")
    return [raw[i:i + CELL_HEIGHT] for i in range(0, len(raw), CELL_HEIGHT)]


def glyph_rows(width, height, pixels):
    """Read 8x16 cells using the LSB-first bit order of vc_render_char."""
    # XNU's normal text is monochrome. Check both polarities below.
    binary = pixels[::3].translate(THRESHOLD)
    rows = []
    for y in range(0, height - CELL_HEIGHT + 1, CELL_HEIGHT):
        cells = []
        for x in range(0, width - CELL_WIDTH + 1, CELL_WIDTH):
            cells.append(bytes(
                sum(binary[(y + dy) * width + x + dx] << dx
                    for dx in range(CELL_WIDTH))
                for dy in range(CELL_HEIGHT)
            ))
        rows.append(cells)
    return rows


def contains_text(rows, font, text):
    expected = [font[ord(c)] for c in text]
    inverse = [bytes(value ^ 255 for value in glyph) for glyph in expected]
    for row in rows:
        for x in range(len(row) - len(expected) + 1):
            if row[x:x + len(expected)] in (expected, inverse):
                return True
    return False


def pixel(pixels, width, x, y):
    offset = (y * width + x) * 3
    return tuple(pixels[offset:offset + 3])


def color_matches(actual, expected, tolerance=4):
    return all(abs(channel - target) <= tolerance
               for channel, target in zip(actual, expected))


def desktop_color_count(width, height, pixels):
    """Count wallpaper colors sampled away from the clock and Dock."""
    return len({bytes(pixels[i:i + 3]) for i in range(48 * width * 3,
                (height - 96) * width * 3, 39)})


def desktop_marker_visible(width, height, pixels):
    """Check the framebuffer client's green present marker in the capture."""
    return color_matches(pixel(pixels, width, width - 12, height - 12),
                         (0, 255, 0))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("qmp_port", type=int)
    parser.add_argument("screenshot")
    parser.add_argument("block_drive", nargs="?")
    parser.add_argument("--expect-text", action="append", default=[],
                        help="text that must appear (repeat for multiple)")
    parser.add_argument("--expect-any", action="append", default=[],
                        help="at least one of these strings must appear")
    parser.add_argument("--font", type=Path, default=FONT)
    parser.add_argument("--desktop", action="store_true")
    parser.add_argument("--present-marker", action="store_true",
                        help="also require the client marker at bottom-right")
    parser.add_argument("--marker-timeout", type=float, default=15,
                        help="seconds to observe the transient present marker")
    args = parser.parse_args()
    if args.present_marker and not args.desktop:
        parser.error("--present-marker requires --desktop")
    if args.desktop:
        # The compositor now owns this scanout. Look for wallpaper away from
        # both the clock and Dock, where the text console has only two colors.
        deadline = time.monotonic() + args.marker_timeout if args.present_marker else 0
        while True:
            qmp_check(args.qmp_port, args.screenshot, args.block_drive)
            width, height, pixels = parse_ppm(args.screenshot)
            color_count = desktop_color_count(width, height, pixels)
            if color_count < 256:
                sys.exit(f"FAIL: VGA desktop missing ({color_count} colors)")
            marker = pixel(pixels, width, width - 12, height - 12)
            if not args.present_marker or desktop_marker_visible(width, height, pixels):
                break
            # Presentation writes directly to the scanout. The compositor can
            # redraw a tile (for example the pointer or Dock) immediately after
            # a present, so keep sampling while the client repeats its update.
            if time.monotonic() >= deadline:
                sys.exit(f"FAIL: VGA framebuffer-client marker not visible: {marker}")
            time.sleep(0.01)
        if args.present_marker:
            print(f"PASS: VGA desktop {width}x{height}, {color_count} colors, "
                  "presented client marker visible")
        else:
            print(f"PASS: VGA desktop {width}x{height}, {color_count} colors")
        return
    wanted = args.expect_text + args.expect_any
    if not wanted or any(not text or not text.isascii() for text in wanted):
        parser.error("supply non-empty ASCII --expect-text or --expect-any")
    font = load_font(args.font)

    # The serial byte may reach the host before the video mirror paints it.
    deadline = time.monotonic() + 5
    while True:
        qmp_check(args.qmp_port, args.screenshot, args.block_drive)
        width, height, pixels = parse_ppm(args.screenshot)
        rows = glyph_rows(width, height, pixels)
        found = {text for text in wanted if contains_text(rows, font, text)}
        if all(text in found for text in args.expect_text) and (
                not args.expect_any or any(text in found for text in args.expect_any)):
            print(f"PASS: VGA text at {width}x{height}: {', '.join(sorted(found))}")
            return
        if time.monotonic() >= deadline:
            sys.exit(f"FAIL: VGA scanout missing expected text; found {sorted(found)!r}")
        time.sleep(0.1)


if __name__ == "__main__":
    main()
