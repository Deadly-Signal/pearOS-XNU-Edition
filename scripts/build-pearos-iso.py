#!/usr/bin/env python3
"""Package pearBoot as a UEFI-bootable ISO with an El Torito FAT ESP.

pearBoot embeds the kernel, booter kexts and root filesystem, so the ISO only
needs the EFI application at the standard removable-media path. xorriso writes
the EFI El Torito entry; the FAT image also makes the same EFI tree available
as a normal EFI System Partition to firmware that scans ISO partitions.
"""

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


def require_tool(name: str) -> str:
    tool = shutil.which(name)
    if not tool:
        raise SystemExit(f"build-pearos-iso.py: required tool not found: {name}")
    return tool


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "-o", "--output", type=Path,
        default=ROOT / "build/pearos-x86_64.iso",
        help="ISO destination (default: build/pearos-x86_64.iso)",
    )
    parser.add_argument(
        "--efi", type=Path,
        default=ROOT / "build/pearboot/pearboot.efi",
        help="pearBoot EFI application (default: build/pearboot/pearboot.efi)",
    )
    args = parser.parse_args()
    efi = args.efi.resolve()
    output = args.output.resolve()

    # pearBoot embeds the kernel and root RAM disk at link time. A newer
    # ramdisk or kernel means the EFI binary would boot a stale userland, so
    # rebuild it automatically before assembling the ISO.
    rootfs = ROOT / "build/kexts/ramdisk.ext4"
    kernel = ROOT / "build/xnu/obj/DEVELOPMENT_X86_64/kernel.development"
    if efi.is_file() and any(
        embedded.is_file() and embedded.stat().st_mtime > efi.stat().st_mtime
        for embedded in (rootfs, kernel)
    ):
        stale = [
            str(embedded)
            for embedded in (rootfs, kernel)
            if embedded.is_file()
            and embedded.stat().st_mtime > efi.stat().st_mtime
        ]
        print(
            "build-pearos-iso.py: pearBoot is older than "
            + ", ".join(stale)
            + "; rebuilding it so the ISO embeds the latest userland",
            file=sys.stderr,
        )
        subprocess.run(
            [str(ROOT / "scripts/build-pearboot.sh"), "--output", str(efi)],
            check=True,
        )

    if not efi.is_file():
        raise SystemExit(
            f"build-pearos-iso.py: EFI loader missing: {efi}\n"
            "Build it first with scripts/build-pearboot.sh."
        )
    mformat = require_tool("mformat")
    mmd = require_tool("mmd")
    mcopy = require_tool("mcopy")
    xorriso = require_tool("xorriso")

    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="pearos-iso-") as temp:
        work = Path(temp)
        esp = work / "esp.img"
        esp.touch()
        # Size the ESP from the loader rather than assuming a fixed kernel or
        # ramdisk size. Leave room for metadata and future EFI-side files.
        mib = 1024 * 1024
        esp_size = max(64 * mib, efi.stat().st_size + max(32 * mib, efi.stat().st_size // 8))
        esp_size = ((esp_size + mib - 1) // mib) * mib
        with esp.open("r+b") as image:
            image.truncate(esp_size)

        subprocess.run([mformat, "-i", str(esp), "-F", "::"], check=True)
        subprocess.run([mmd, "-i", str(esp), "::/EFI"], check=True)
        subprocess.run([mmd, "-i", str(esp), "::/EFI/BOOT"], check=True)
        subprocess.run(
            [mcopy, "-i", str(esp), str(efi), "::/EFI/BOOT/BOOTX64.EFI"],
            check=True,
        )
        # Keep a visible copy in the ISO filesystem as well as inside the ESP.
        # This supports removable-media tools that extract EFI/BOOT directly
        # instead of parsing the El Torito EFI boot image.
        iso_efi = work / "EFI" / "BOOT"
        iso_efi.mkdir(parents=True)
        shutil.copy2(efi, iso_efi / "BOOTX64.EFI")

        # mkisofs' -e marks this boot image as EFI (platform ID 0xEF); the
        # no-emulation entry is required by UEFI El Torito firmware.
        subprocess.run(
            [
                xorriso, "-as", "mkisofs",
                "-iso-level", "3",
                "-R", "-J",
                "-V", "PEAROS_X86_64",
                "-o", str(output),
                "-e", "esp.img",
                "-no-emul-boot",
                str(work),
            ],
            check=True,
        )

    print(f"pearOS UEFI ISO: {output}")


if __name__ == "__main__":
    main()
