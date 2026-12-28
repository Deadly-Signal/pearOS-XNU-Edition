#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Move QEMU's absolute tablet pointer to a screen point and click."""
import json
import math
import sys
import time

import qmp_connection


def execute(sock, replies, command, arguments=None):
    request = {"execute": command}
    if arguments is not None:
        request["arguments"] = arguments
    sock.sendall(json.dumps(request).encode() + b"\n")
    for line in replies:
        response = json.loads(line)
        if "error" in response:
            raise RuntimeError(response["error"]["desc"])
        if "return" in response:
            return response["return"]
    raise RuntimeError(f"QMP disconnected during {command}")


def main():
    if len(sys.argv) not in (6, 8):
        raise SystemExit(
            "usage: qmp-send-pointer.py QMP-ENDPOINT X Y SCREEN-WIDTH SCREEN-HEIGHT [END-X END-Y]")
    endpoint = sys.argv[1]
    x, y, width, height = map(int, sys.argv[2:6])
    if width <= 1 or height <= 1:
        raise SystemExit("screen dimensions must be greater than one pixel")
    x = max(0, min(width - 1, x))
    y = max(0, min(height - 1, y))

    with qmp_connection.connect(endpoint) as sock:
        with sock.makefile("rb") as replies:
            if "QMP" not in json.loads(replies.readline()):
                raise RuntimeError("QMP greeting missing")
            execute(sock, replies, "qmp_capabilities")
            mice = execute(sock, replies, "query-mice")
            tablet = next((mouse for mouse in mice if mouse.get("absolute")), None)
            if tablet is None:
                raise RuntimeError("QEMU did not expose an absolute tablet")
            execute(sock, replies, "human-monitor-command", {
                "command-line": f"mouse_set {tablet['index']}"})
            # WindowServer truncates scaled coordinates to pixels. Round up
            # so an exact target never falls into the preceding pixel.
            def move(px, py):
                execute(sock, replies, "input-send-event", {"events": [
                    {"type": "abs", "data": {
                        "axis": "x", "value": math.ceil(px * 32767 / (width - 1))}},
                    {"type": "abs", "data": {
                        "axis": "y", "value": math.ceil(py * 32767 / (height - 1))}},
                ]})
            move(x, y)
            # Each QMP command ends a distinct tablet report.
            for down in (True, False):
                execute(sock, replies, "input-send-event", {"events": [
                    {"type": "btn", "data": {"down": down, "button": "left"}},
                ]})
                if down and len(sys.argv) == 8:
                    # Hold across multiple reports so AppKit can request the grab.
                    end_x, end_y = map(int, sys.argv[6:])
                    for step in range(1, 9):
                        time.sleep(0.15)
                        move(x + (end_x - x) * step // 8, y + (end_y - y) * step // 8)
    print(f"PASS: absolute pointer clicked at {x},{y}")


if __name__ == "__main__":
    main()
