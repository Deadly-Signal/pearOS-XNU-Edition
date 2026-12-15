#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Set a QEMU netdev link state through QMP and wait for the reply."""
import json
import socket
import sys

if len(sys.argv) != 4 or sys.argv[3] not in ("up", "down"):
    sys.exit("usage: qmp-set-link.py PORT NETDEV up|down")
port, name, state = int(sys.argv[1]), sys.argv[2], sys.argv[3] == "up"


def command(sock, replies, payload):
    sock.sendall(json.dumps(payload).encode() + b"\n")
    while True:
        line = replies.readline()
        if not line:
            sys.exit("QMP disconnected")
        response = json.loads(line)
        if "error" in response:
            sys.exit(f"QMP error: {response['error']['desc']}")
        if "return" in response:
            return response["return"]


with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
    with sock.makefile("rb") as replies:
        if "QMP" not in json.loads(replies.readline()):
            sys.exit("missing QMP greeting")
        command(sock, replies, {"execute": "qmp_capabilities"})
        command(sock, replies, {
            "execute": "set_link",
            "arguments": {"name": name, "up": state},
        })
print(f"PASS: QEMU set {name} link {sys.argv[3]}")
