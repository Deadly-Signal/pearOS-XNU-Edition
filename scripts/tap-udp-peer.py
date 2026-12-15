#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Echo the guest's UDP test datagrams over a Linux TAP interface."""
import socket
import sys

address = sys.argv[1] if len(sys.argv) > 1 else "10.0.2.2"
port = int(sys.argv[2]) if len(sys.argv) > 2 else 7777
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.bind((address, port))
    print(f"peer: TAP UDP listener {address}:{port}", flush=True)
    while True:
        data, peer = sock.recvfrom(65535)
        if data:
            print(f"peer: UDP echo {data[-1]}", flush=True)
            sock.sendto(data, peer)
