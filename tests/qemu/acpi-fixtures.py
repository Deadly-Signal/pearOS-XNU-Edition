#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Emit small self-checking ACPI tables for the forced-AML QEMU test.

The extra OEM definition block and SSDT exercise the actual firmware XSDT
catalog rather than a mocked handler. A failed assertion executes Fatal,
which invalidates resource discovery and fails the --root-source aml test.
"""
import pathlib
import struct
import sys


def package(opcode, body):
    if len(body) < 63:
        length = bytes([len(body) + 1])
    else:
        n = len(body) + 2
        assert n < 4096
        length = bytes([0x40 | (n & 15), n >> 4])
    return opcode + length + body


def sdt(signature, table_id, aml):
    header = struct.pack("<4sIBB6s8sI4sI", signature, 36 + len(aml), 2, 0,
                         b"PEAR  ", table_id.ljust(8, b" "), 1, b"PEAR", 1)
    result = bytearray(header + aml)
    result[9] = (-sum(result)) & 0xff
    return result


def require(predicate):
    # If (LNot(predicate)) { Fatal(1, 1, Zero) }
    return package(b"\xa0", b"\x92" + predicate + b"\x5b\x32\x01\x01\x00\x00\x00\x00")


def main():
    work = pathlib.Path(sys.argv[1])
    oem = sdt(b"OEM1", b"PEARLOAD", b"\x08ZPVA\x0a\x2a")
    aml = b"\x5b\x88ZPRG\x0dOEM1\x00\x0dPEAR\x00\x0dPEARLOAD\x00"
    aml += package(b"\x5b\x81", b"ZPRG\x01\x00\x40\x12ZPBY\x08")
    aml += require(b"\x93ZPBY\x0a\x08")
    aml += require(b"\x5b\x1f\x0dOEM1\x00\x0dPEAR\x00\x0dPEARLOAD\x00\x0d\x00\x0d\x00\x00")
    aml += require(b"\x93ZPVA\x0a\x2a")
    embedded = sdt(b"SSDT", b"PEARBUF", b"\x08ZPVB\x0a\x37")
    aml += b"\x08ZPTB" + package(b"\x11", bytes([0x0a, len(embedded)]) + embedded)
    aml += b"\x08ZPST\x00"
    aml += require(b"\x5b\x20ZPTBZPST")
    aml += require(b"\x93ZPVB\x0a\x37")
    (work / "pear-oem.aml").write_bytes(oem)
    (work / "pear-ssdt.aml").write_bytes(sdt(b"SSDT", b"PEARTEST", aml))


if __name__ == "__main__":
    main()
