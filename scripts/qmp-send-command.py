#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Type a shell command into QEMU through its QMP keyboard."""
import json
import socket
import sys


def reply(sock, stream, command, arguments=None):
    request = {"execute": command}
    if arguments is not None:
        request["arguments"] = arguments
    sock.sendall(json.dumps(request).encode() + b"\n")
    for line in stream:
        response = json.loads(line)
        if "error" in response:
            raise RuntimeError(response["error"]["desc"])
        if "return" in response:
            return response["return"]
    raise RuntimeError("QMP disconnected before replying")


def qcodes(character):
    if character == "&":
        # QMP sends a chord as simultaneous key values, not a combined name.
        return ("shift", "7")
    if character == "_":
        return ("shift", "minus")
    if character == "=":
        return ("equal",)
    if character == "/":
        return ("slash",)
    if character == "-":
        return ("minus",)
    if character == " ":
        return ("spc",)
    if character == "\n":
        return ("ret",)
    if character.isascii() and character.isupper():
        return ("shift", character.lower())
    if character.isascii() and (character.islower() or character.isdigit()):
        return (character,)
    raise ValueError(f"unsupported QMP key character: {character!r}")


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: qmp-send-command.py QMP-PORT COMMAND")
    port = int(sys.argv[1])
    command = sys.argv[2] + "\n"
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        with sock.makefile("rb") as stream:
            greeting = json.loads(stream.readline())
            if "QMP" not in greeting:
                raise RuntimeError("QMP greeting missing")
            reply(sock, stream, "qmp_capabilities")
            for character in command:
                reply(sock, stream, "send-key", {
                    "keys": [
                        {"type": "qcode", "data": code}
                        for code in qcodes(character)
                    ],
                    "hold-time": 25,
                })


if __name__ == "__main__":
    main()
