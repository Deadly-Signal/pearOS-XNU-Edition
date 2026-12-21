#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Check the menu and clock in a desktop QMP screendump."""
import runpy
import sys
from pathlib import Path


def main():
    args = sys.argv[1:]
    print_cells = False
    if "--print-cells" in args:
        args.remove("--print-cells")
        print_cells = True
    if len(args) != 1:
        sys.exit(f"usage: {sys.argv[0]} [--print-cells] desktop-qemu.ppm")
    scanout = runpy.run_path(str(Path(__file__).with_name("check-virtio-gpu-scanout.py")))
    width, _, pixels = scanout["parse_ppm"](args[0])

    def ink(x, y):
        # Both light and dark glyphs have sharp edges against the wallpaper.
        # Reject flat fills by measuring local contrast, not just brightness.
        p = scanout["pixel"](pixels, width, x, y)
        if max(p) - min(p) > 55:
            return False
        return any(abs(sum(p) - sum(scanout["pixel"](pixels, width, x, y + dy))) > 180
                   for dy in (-3, 3))

    if print_cells:
        # Report the contiguous ink runs of the menu bar as title cell centres
        # so tests can click File/Edit without hardcoding their positions.
        occupied = [any(ink(x, y) for y in range(4, 26)) for x in range(width)]
        runs = []
        start = None
        last = None
        for x, used in enumerate(occupied):
            if used:
                if start is None:
                    start = x
                last = x
            elif start is not None and x - last > 6:
                runs.append((start, last))
                start = None
        if start is not None:
            runs.append((start, last))
        for index, (begin, end) in enumerate(runs):
            print(f"cell {index} {(begin + end) // 2} 15 {begin} {end}")
        return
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
