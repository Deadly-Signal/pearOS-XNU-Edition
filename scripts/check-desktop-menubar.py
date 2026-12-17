#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Check the menu and clock in a desktop QMP screendump."""
import runpy
import sys
from pathlib import Path


def main():
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} desktop-qemu.ppm")
    scanout = runpy.run_path(str(Path(__file__).with_name("check-virtio-gpu-scanout.py")))
    width, _, pixels = scanout["parse_ppm"](sys.argv[1])

    def ink(x, y):
        # Both light and dark glyphs have sharp edges against the wallpaper.
        # Reject flat fills by measuring local contrast, not just brightness.
        p = scanout["pixel"](pixels, width, x, y)
        if max(p) - min(p) > 55:
            return False
        return any(abs(sum(p) - sum(scanout["pixel"](pixels, width, x, y + dy))) > 180
                   for dy in (-3, 3))

    # Count occupied columns independently so a single bright blob cannot
    # stand in for the logo, application title, several menus and the clock.
    missing = []
    for name, start, end, minimum in (
        ("pear", 10, 44, 6),
        ("application", 44, 110, 14),
        ("menus", 110, width // 2, 45),
        ("clock", width - 160, width - 16, 32),
    ):
        columns = sum(any(ink(x, y) for y in range(4, 26)) for x in range(start, end))
        print(f"menubar: {name} x={start}..{end - 1} ink columns={columns} need={minimum}")
        if columns < minimum:
            missing.append(name)
    if missing:
        sys.exit(f"FAIL: {sys.argv[1]} missing menu bar ink: {', '.join(missing)}")
    print("PASS: visible SkyLight application menu and TopBar clock")


if __name__ == "__main__":
    main()
