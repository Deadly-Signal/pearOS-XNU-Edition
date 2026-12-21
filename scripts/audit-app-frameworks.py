#!/usr/bin/env python3
"""Report manifest framework providers without interpreting app shell code."""

import argparse
import pathlib
import re
import shlex
import subprocess
import sys


def manifest_frameworks(path):
    """Read literal FRAMEWORKS assignments; dynamic assignments are unknown."""
    for line in path.read_text().splitlines():
        match = re.fullmatch(r'\s*FRAMEWORKS=(.*)', line)
        if not match:
            continue
        try:
            values = shlex.split(match.group(1), comments=True)
        except ValueError:
            return None
        if len(values) != 1 or any(c in values[0] for c in "$`\\"):
            return None
        return values[0].split()
    return None


def is_macho(path):
    try:
        result = subprocess.run(["file", "-Lb", str(path)], capture_output=True,
                                text=True, check=True)
    except (OSError, subprocess.CalledProcessError):
        return False
    return result.stdout.startswith("Mach-O 64-bit x86_64 dynamically linked shared library")


def provider(name, roots):
    for root in roots:
        bundle = root / "System/Library/Frameworks" / (name + ".framework")
        for binary in (bundle / name, bundle / "Versions/A" / name):
            if binary.is_file() and is_macho(binary):
                return binary
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apps", type=pathlib.Path, required=True)
    parser.add_argument("--root", type=pathlib.Path, action="append", default=[])
    args = parser.parse_args()
    if not args.apps.is_dir():
        parser.error(f"apps directory does not exist: {args.apps}")
    print("# Manifest dependency audit: provider presence only; not runtime validation")
    print("# app | framework | state | provider")
    missing = unknown = checked = 0
    for manifest in sorted(args.apps.glob("*/bsd.manifest")):
        app = manifest.parent.name
        frameworks = manifest_frameworks(manifest)
        if frameworks is None:
            print(f"{app} | - | unknown-manifest | -")
            unknown += 1
            continue
        expanded = []
        for name in frameworks:
            expanded.extend(("AppKit", "Foundation") if name == "Cocoa" else (name,))
        for name in dict.fromkeys(expanded):
            found = provider(name, args.root)
            print(f"{app} | {name} | {'present' if found else 'missing'} | {found or '-'}")
            missing += found is None
            checked += 1
    print(f"# {checked} framework references; {missing} missing; {unknown} unknown manifests")
    print("# Nested EXTRAn bundles, libraries, symbols and runtime behavior are not checked.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
