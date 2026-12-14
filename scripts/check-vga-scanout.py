#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify the pearOS VGA driver's painted scanout through QEMU QMP.

The VGA kext paints a white marker at (64,64) and three solid bands. This tool
asks QEMU for a `screendump` and checks those exact pixels, so a regression in
the driver's mode programming or framebuffer writes fails the boot test loudly
instead of only showing up on a screen nobody looks at.
"""
import json
import socket
import sys

EXPECTED = (1280, 800)
# Sampled away from the marker block so each band is unambiguous.
CHECKS = {
    (80, 80): (255, 255, 255),   # white marker
    (10, 10): (32, 32, 32),      # top band 0x00202020
    (640, 400): (64, 128, 64),   # middle band 0x00408040
    (640, 700): (32, 64, 128),   # bottom band 0x00204080
}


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
    if len(sys.argv) not in (3, 4):
        sys.exit("usage: check-vga-scanout.py QMP-PORT SCREENSHOT [BLOCK-DRIVE]")
    port = int(sys.argv[1])
    path = sys.argv[2]
    qmp_check(port, path, sys.argv[3] if len(sys.argv) == 4 else None)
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
