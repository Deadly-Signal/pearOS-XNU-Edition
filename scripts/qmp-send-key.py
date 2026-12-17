#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Send one named PC key through QEMU QMP."""
import json
import socket
import sys


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: qmp-send-key.py QMP-PORT QCODE")
    port, key = int(sys.argv[1]), sys.argv[2]
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        with sock.makefile("rb") as stream:
            if "QMP" not in json.loads(stream.readline()):
                raise RuntimeError("QMP greeting missing")
            sock.sendall(b'{"execute":"qmp_capabilities"}\n')
            for line in stream:
                if "return" in json.loads(line):
                    break
            request = {"execute": "send-key", "arguments": {
                "keys": [{"type": "qcode", "data": key}], "hold-time": 40}}
            sock.sendall(json.dumps(request).encode() + b"\n")
            for line in stream:
                response = json.loads(line)
                if "error" in response:
                    raise RuntimeError(response["error"]["desc"])
                if "return" in response:
                    break


if __name__ == "__main__":
    main()
