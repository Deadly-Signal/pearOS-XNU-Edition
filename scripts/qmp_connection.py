#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Connect QMP clients to a TCP port or a private Unix-domain socket."""

import socket


def connect(endpoint):
    """Accept legacy numeric TCP ports and Unix socket paths."""
    if endpoint.isdecimal():
        return socket.create_connection(("127.0.0.1", int(endpoint)), timeout=10)
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(10)
    try:
        sock.connect(endpoint)
    except BaseException:
        sock.close()
        raise
    return sock
