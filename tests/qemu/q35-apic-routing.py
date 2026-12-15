#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify that writable ICH9 device routing actually moves an APIC interrupt."""

import argparse
import os
import pathlib
import socket
import struct
import subprocess
import tempfile


def read_firmware_tables(stream):
    # fw_cfg DMA copies the ACPI blob into unused guest RAM while CPUs are
    # stopped. The numeric fields on this interface are big-endian.
    def command(text):
        stream.write(text + "\n")
        stream.flush()
        reply = stream.readline().strip()
        if not (reply == "OK" or reply.startswith("OK ")):
            raise RuntimeError(f"{text}: {reply}")
        return reply[3:]

    def read_file(selector, size):
        control = (selector << 16) | 8 | 2  # select and read
        descriptor = struct.pack(">IIQ", control, size, 0x110000)
        command(f"write 0x100000 16 0x{descriptor.hex()}")
        command("outl 0x514 0")
        command("outl 0x518 0x1000")  # big-endian encoding of 0x00100000
        if int(command("readl 0x100000"), 16) != 0:
            raise RuntimeError(f"fw_cfg DMA failed for selector {selector:#x}")
        return b"".join(bytes.fromhex(command(f"read {0x110000 + offset:#x} {min(size - offset, 4096)}")[2:])
                        for offset in range(0, size, 4096))

    count, = struct.unpack(">I", read_file(0x19, 4))
    if not 0 < count <= 256:
        raise RuntimeError(f"invalid fw_cfg file count: {count}")
    directory = read_file(0x19, 4 + count * 64)
    for size, selector, _, name in struct.iter_unpack(">IHH56s", directory[4:]):
        if name.rstrip(b"\0") != b"etc/acpi/tables":
            continue
        if not 36 <= size <= 1024 * 1024:
            raise RuntimeError(f"invalid fw_cfg ACPI blob size: {size}")
        tables = read_file(selector, size)
        def slice_table(offset, signature):
            length, = struct.unpack_from("<I", tables, offset + 4)
            if offset < 0 or tables[offset:offset + 4] != signature or not 36 <= length <= size - offset:
                raise RuntimeError(f"invalid Q35 {signature!r} table")
            return tables[offset:offset + length]

        return (slice_table(tables.index(b"DSDT"), b"DSDT"),
                slice_table(tables.index(b"APICLINK") - 16, b"SSDT"))
    raise RuntimeError("fw_cfg did not expose etc/acpi/tables")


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
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aml", action="store_true", help="also exercise the compiled SSDT in pearOS AML")
    args = parser.parse_args()
    # QEMU connects back to the listener. Keep the CPU halted: only qtest
    # drives configuration, the chipset and the test PCI function.
    with tempfile.TemporaryDirectory() as directory, socket.socket(socket.AF_UNIX) as listener:
        work = pathlib.Path(directory)
        source = pathlib.Path(__file__).resolve()
        fixture = work / "q35-apic-links"
        dsdt = work / "q35-dsdt.aml"
        ssdt = work / "q35-ssdt.aml"
        extra = []
        if args.aml:
            subprocess.run(["iasl", "-p", fixture, source.with_name("q35-apic-links.asl")], check=True)
            extra = ["-acpitable", f"file={fixture.with_suffix('.aml')}"]
        endpoint = pathlib.Path(directory) / "qtest"
        listener.bind(str(endpoint))
        listener.listen()
        listener.settimeout(10)
        with subprocess.Popen([
            "qemu-system-x86_64", "-machine", "q35", "-S", "-display", "none",
            "-monitor", "none", "-serial", "none",
            "-device", "edu,addr=1d", "-device", "edu,addr=1c",
            "-qtest", f"unix:{endpoint}", "-qtest-log", "none",
            *extra,
        ]) as qemu:
            try:
                connection, _ = listener.accept()
                with connection, connection.makefile("rw", encoding="ascii") as stream:
                    connection.settimeout(10)
                    if args.aml:
                        base, fixture_table = read_firmware_tables(stream)
                        dsdt.write_bytes(base)
                        ssdt.write_bytes(fixture_table)
                    exercise(stream)
                    if args.aml:
                        # Rust owns qtest while evaluating the actual AML.
                        # Socket timeouts are set separately in the child.
                        connection.setblocking(True)
                        fd = connection.fileno()
                        subprocess.run([
                            "cargo", "+nightly", "test", "--locked",
                            "--manifest-path", source.parents[2] / "src/pearboot/Cargo.toml",
                            "--target", "x86_64-unknown-linux-gnu", "--features", "aml",
                            "q35_apic_link_batch", "--", "--ignored", "--nocapture",
                        ], env={**os.environ, "PEAR_QTEST_FD": str(fd), "PEAR_Q35_DSDT": str(dsdt),
                                "PEAR_Q35_SSDT": str(ssdt)},
                           pass_fds=(fd,), check=True, timeout=180)
            finally:
                qemu.terminate()
    print("PASS: Q35 D29IR/D28IR moved two EDU inputs from GSI 16 to 17/18 and back")


if __name__ == "__main__":
    main()
