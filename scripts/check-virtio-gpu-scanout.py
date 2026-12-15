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


def main():
    minimum = MIN_LIT
    pearfb_marker = False
    args = sys.argv[1:]
    if "--min-lit" in args:
        index = args.index("--min-lit")
        minimum = int(args[index + 1])
        del args[index:index + 2]
    if "--pearfb-marker" in args:
        pearfb_marker = True
        args.remove("--pearfb-marker")
    if len(args) != 2:
        sys.exit("usage: check-virtio-gpu-scanout.py [--min-lit N] "
                 "[--pearfb-marker] QMP-PORT SCREENSHOT")
    port, path = int(args[0]), args[1]
    qmp_dump(port, path)
    width, height, pixels = parse_ppm(path)

    # The marker proves the text plane is refreshed with a known solid shape.
    for x, y in ((1, height - 1), (MARKER - 2, height - MARKER + 1)):
        actual = pixel(pixels, width, x, y)
        if actual != (255, 255, 255):
            sys.exit(f"console marker at {x},{y}: expected white, got {actual}")

    lit = 0
    for y in range(0, min(height, 256)):
        for x in range(width):
            if any(channel > 128 for channel in pixel(pixels, width, x, y)):
                lit += 1
    if lit < minimum:
        sys.exit(f"expected console text on the scanout, found {lit} lit pixels")
    if pearfb_marker:
        marker = pixel(pixels, width, width - 12, height - 12)
        if marker != (0, 255, 0):
            sys.exit("userspace marker at bottom-right: expected green, "
                     f"got {marker}")
    print(f"PASS: VirtIO GPU console {width}x{height} shows {lit} text pixels "
          "and its refresh marker" +
          (" plus the userspace marker" if pearfb_marker else ""))


if __name__ == "__main__":
    main()
