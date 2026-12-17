#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Move QEMU's absolute tablet pointer to a screen point and click."""
import json
import math
import socket
import sys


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
    if len(sys.argv) != 6:
        raise SystemExit(
            "usage: qmp-send-pointer.py QMP-PORT X Y SCREEN-WIDTH SCREEN-HEIGHT")
    port, x, y, width, height = map(int, sys.argv[1:])
    if width <= 1 or height <= 1:
        raise SystemExit("screen dimensions must be greater than one pixel")
    x = max(0, min(width - 1, x))
    y = max(0, min(height - 1, y))

    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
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
            execute(sock, replies, "input-send-event", {"events": [
                {"type": "abs", "data": {
                    "axis": "x", "value": math.ceil(x * 32767 / (width - 1))}},
                {"type": "abs", "data": {
                    "axis": "y", "value": math.ceil(y * 32767 / (height - 1))}},
            ]})
            # Each QMP command ends a distinct tablet report.
            for down in (True, False):
                execute(sock, replies, "input-send-event", {"events": [
                    {"type": "btn", "data": {"down": down, "button": "left"}},
                ]})
    print(f"PASS: absolute pointer clicked at {x},{y}")


if __name__ == "__main__":
    main()
