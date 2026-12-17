#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Prepare the bundled wallpaper for quick, memory-bounded guest decoding."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import sys

try:
    from PIL import Image
except ImportError as error:
    raise SystemExit(
        "prepare-desktop-wallpaper.py: install python3-pil to stage the desktop"
    ) from error


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument(
        "--max-edge",
        type=int,
        default=1024,
        help="largest output dimension in pixels (default: %(default)s)",
    )
    args = parser.parse_args()
    if args.max_edge <= 0:
        parser.error("--max-edge must be positive")
    if not args.source.is_file():
        parser.error(f"wallpaper does not exist: {args.source}")

    args.destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.destination.with_name(args.destination.name + ".tmp")
    try:
        with Image.open(args.source) as source:
            source.load()
            image = source.convert("RGBA")
            original_size = image.size
            image.thumbnail(
                (args.max_edge, args.max_edge),
                Image.Resampling.LANCZOS,
            )
            image.save(temporary, format="PNG", optimize=True)
            output_size = image.size
        os.replace(temporary, args.destination)
    except Exception:
        temporary.unlink(missing_ok=True)
        raise

    print(
        "desktop wallpaper: "
        f"{original_size[0]}x{original_size[1]} -> "
        f"{output_size[0]}x{output_size[1]} ({args.destination})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
