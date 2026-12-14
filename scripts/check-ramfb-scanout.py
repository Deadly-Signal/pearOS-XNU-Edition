#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify the pearOS RAMFB driver's published scanout through QEMU QMP.

The RAMFB kext fills a 640x480 XRGB8888 buffer with a dark blue field, a green
band, and a white marker block, then hands that buffer to QEMU through fw_cfg.
A `screendump` therefore shows exactly those pixels, so a wrong fw_cfg
descriptor, a stale physical address or a write that QEMU rejected all fail here
instead of silently leaving a blank screen.
"""
import os
import socket
import sys
import time

EXPECTED = (1280, 800)
CHECKS = {
    (48, 48): (255, 255, 255),   # white marker inside 32..96
    (10, 10): (16, 32, 64),      # dark blue 0x00102040 as RGB
    (640, 500): (64, 128, 64),   # green band 0x00408040 as RGB
    (1270, 790): (16, 32, 64),   # last-row blue, proving the whole stride
}


def qmp_screendump(port, path):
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
        sys.exit("RAMFB screendump is not a binary PPM: %r" % magic)
    return int(width), int(height), data[index:]


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: check-ramfb-scanout.py QMP-PORT SCREENSHOT")
    qmp_screendump(int(sys.argv[1]), sys.argv[2])
    width, height, pixels = parse_ppm(sys.argv[2])
    if (width, height) != EXPECTED:
        sys.exit("RAMFB scanout is %dx%d, expected %dx%d" %
                 (width, height, EXPECTED[0], EXPECTED[1]))
    for (x, y), expected in CHECKS.items():
        offset = (y * width + x) * 3
        actual = tuple(pixels[offset:offset + 3])
        if actual != expected:
            sys.exit("RAMFB pixel (%d,%d) is %s, expected %s" %
                     (x, y, actual, expected))
    print("PASS: RAMFB scanout %dx%d matches the driver's published pattern" %
          (width, height))


if __name__ == "__main__":
    main()
