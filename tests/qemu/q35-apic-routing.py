#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify that writable ICH9 device routing actually moves an APIC interrupt."""

import pathlib
import socket
import subprocess
import tempfile


def exercise(stream):
    def request(command, expected="OK", interrupts=()):
        stream.write(command + "\n")
        stream.flush()
        events = []
        while True:
            response = stream.readline().strip()
            if not response.startswith("IRQ "):
                break
            events.append(response)
        if response != expected or tuple(events) != interrupts:
            raise RuntimeError(f"{command}: response={response!r}, IRQ events={events}")

    def config_write(address, value, width="l"):
        request(f"outl 0xcf8 {address:#x}")
        request(f"out{width} 0xcfc {value:#x}")

    def assert_delivery(bar, gsi):
        request(f"writel {bar + 0x60:#x} 1", interrupts=(f"IRQ raise {gsi}",))
        request(f"writel {bar + 0x64:#x} 1", interrupts=(f"IRQ lower {gsi}",))

    request("irq_intercept_in ioapic")
    # Enable the LPC Root Complex Register Block and map the two EDU BARs.
    config_write(0x8000f8f0, 0xfed1c001)  # 00:1f.0 RCBA
    devices = (
        (0x8000e800, 0xf0000000, 0xfed1f144, 17),  # 00:1d.0, D29IR
        (0x8000e000, 0xf0100000, 0xfed1f146, 18),  # 00:1c.0, D28IR
    )
    for config, bar, register, _ in devices:
        config_write(config + 0x10, bar)
        config_write(config + 0x04, 2, width="w")  # memory decode, no DMA
        request(f"readw {register:#x}", "OK 0x0000000000003210")
        assert_delivery(bar, 16)

    # Each register uses one nibble per pin. Change only INTA while both
    # sources are deasserted, then verify the whole batch before restoring it.
    for _, _, register, gsi in devices:
        request(f"writew {register:#x} {0x3210 | (gsi - 16):#x}")
    for _, bar, register, gsi in devices:
        request(f"readw {register:#x}", f"OK {0x3210 | (gsi - 16):#018x}")
        assert_delivery(bar, gsi)

    for _, _, register, _ in reversed(devices):
        request(f"writew {register:#x} 0x3210")
    for _, bar, register, _ in devices:
        request(f"readw {register:#x}", "OK 0x0000000000003210")
        assert_delivery(bar, 16)


def main():
    # QEMU connects back to the listener. Keep the CPU halted: only qtest
    # drives configuration, the chipset and the test PCI function.
    with tempfile.TemporaryDirectory() as directory, socket.socket(socket.AF_UNIX) as listener:
        endpoint = pathlib.Path(directory) / "qtest"
        listener.bind(str(endpoint))
        listener.listen()
        listener.settimeout(10)
        with subprocess.Popen([
            "qemu-system-x86_64", "-machine", "q35", "-S", "-display", "none",
            "-monitor", "none", "-serial", "none",
            "-device", "edu,addr=1d", "-device", "edu,addr=1c",
            "-qtest", f"unix:{endpoint}", "-qtest-log", "none",
        ]) as qemu:
            try:
                connection, _ = listener.accept()
                with connection, connection.makefile("rw", encoding="ascii") as stream:
                    connection.settimeout(10)
                    exercise(stream)
            finally:
                qemu.terminate()
    print("PASS: Q35 D29IR/D28IR moved two EDU inputs from GSI 16 to 17/18 and back")


if __name__ == "__main__":
    main()
