#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify the pearOS VGA driver's painted scanout through QEMU QMP.

The VGA kext paints a white marker at (64,64) and three solid bands. This tool
asks QEMU for a `screendump` and checks those exact pixels, so a regression in
the driver's mode programming or framebuffer writes fails the boot test loudly
instead of only showing up on a screen nobody looks at.
"""
import os
import socket
import sys
import time

EXPECTED = (1280, 800)
# Sampled away from the marker block so each band is unambiguous.
CHECKS = {
    (80, 80): (255, 255, 255),   # white marker
    (10, 10): (32, 32, 32),      # top band 0x00202020
    (640, 400): (64, 128, 64),   # middle band 0x00408040
    (640, 700): (32, 64, 128),   # bottom band 0x00204080
}


def qmp_screendump(port, path):
    """Ask QEMU's QMP monitor for a PPM scanout dump at `path`."""
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    sock = socket.create_connection(("127.0.0.1", port), timeout=10)
    sock.settimeout(5)
    time.sleep(0.5)
    try:
        sock.recv(65536)  # greeting
    except OSError:
        pass
    sock.sendall(b'{"execute":"qmp_capabilities"}\n')
    time.sleep(0.5)
    try:
        sock.recv(65536)
    except OSError:
        pass
    request = '{"execute":"screendump","arguments":{"filename":"%s"}}\n' % path
    sock.sendall(request.encode())
    time.sleep(3)
    try:
        sock.recv(65536)
    except OSError:
        pass
    sock.close()


def parse_ppm(path):
    """Return (width, height, pixel bytes) for a binary PPM."""
    data = open(path, "rb").read()
    fields, index = [], 0
    while len(fields) < 4:
        while data[index:index + 1].isspace():
            index += 1
        if data[index:index + 1] == b"#":
            while data[index:index + 1] not in (b"\n", b""):
                index += 1
            continue
        end = index
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[index:end])
        index = end
    index += 1
    magic, width, height, _ = fields
    if magic != b"P6":
        sys.exit("VGA screendump is not a binary PPM: %r" % magic)
    return int(width), int(height), data[index:]


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: check-vga-scanout.py QMP-PORT SCREENSHOT")
    port = int(sys.argv[1])
    path = sys.argv[2]
    qmp_screendump(port, path)
    width, height, pixels = parse_ppm(path)
    if (width, height) != EXPECTED:
        sys.exit("VGA scanout is %dx%d, expected %dx%d" %
                 (width, height, EXPECTED[0], EXPECTED[1]))

    for (x, y), expected in CHECKS.items():
        offset = (y * width + x) * 3
        actual = tuple(pixels[offset:offset + 3])
        if actual != expected:
            sys.exit("VGA pixel (%d,%d) is %s, expected %s" %
                     (x, y, actual, expected))
    print("PASS: VGA scanout %dx%d matches the driver's painted pattern" %
          (width, height))


if __name__ == "__main__":
    main()
