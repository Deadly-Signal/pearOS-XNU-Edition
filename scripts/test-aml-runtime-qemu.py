#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise q35's ACPI PCI insertion GPE twice, then check fixed SCI delivery."""
import argparse
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile

# Reuse the serial marker reader and event-aware QMP client without running
# the keyboard test's CLI.
scripts = Path(__file__).resolve().parent
support = runpy.run_path(str(scripts / "test-ps2-keyboard-qemu.py"))
connect = support["connect"]
VM = support["VM"]


def exercise(vm):
    vm.execute("cont")
    vm.wait(rb"PearAML: runtime ready")
    vm.wait(rb"PearACPI: fixed SCI ready")
    # Bridge 05.0 is S28. Its _E01 -> PCNT -> DVNT path uses slot << 3
    # for the child NameSeg. Distinct targets prove a second edge was handled.
    for slot, target in ((1, b"S08"), (2, b"S10")):
        if slot == 2:
            # The same resident VM must still dispatch after BSD init.
            vm.wait(rb"bash-[0-9]")
            print("PASS: Darwin shell reached between insertions", flush=True)
        start = len(vm.data)
        vm.execute("device_add", {"driver": "pci-testdev", "id": f"probe{slot}",
                                  "bus": "hp", "addr": str(slot)})
        # Notify may be queued separately from method completion.
        vm.wait(rb"PearAML: GPE 0x0*1 complete", start)
        vm.wait(rb"PearAML: Notify [^\r\n]*\b" + target +
                rb"_?\b[^\r\n]*value=(?:0x)?0*1\b", start)
        print(f"PASS: GPE 1 and {target.decode()} Device Check", flush=True)
    start = len(vm.data)
    vm.execute("system_powerdown")
    vm.wait(rb"PearACPI: fixed SCI power-button event", start)
    print("PASS: fixed SCI after PCI hotplug")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--efi", type=Path, default=Path(os.environ.get(
        "PEARBOOT_EFI", scripts.parent / "build/pearboot/pearboot.efi")))
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--log", type=Path, default=Path(tempfile.gettempdir())
                        / "pearboot-aml-runtime.log")
    args = parser.parse_args()
    code = os.environ.get("OVMF_CODE") or next(
        (p for p in support["FIRMWARE"] if Path(p).is_file()), "")
    variables = Path(os.environ.get("OVMF_VARS") or code.replace("CODE", "VARS"))
    if not args.efi.is_file() or not Path(code).is_file() or not variables.is_file():
        parser.error("PEARBOOT_EFI, OVMF_CODE and OVMF_VARS must point to files")

    with tempfile.TemporaryDirectory(prefix="pear-aml-") as directory:
        work = Path(directory)
        boot = work / "esp/EFI/BOOT"
        boot.mkdir(parents=True)
        shutil.copyfile(args.efi, boot / "BOOTX64.EFI")
        shutil.copyfile(variables, work / "vars.fd")
        serial, qmp = work / "serial", work / "qmp"
        command = [
            "qemu-system-x86_64", "-M", "q35", "-cpu", "Haswell",
            "-m", "2G", "-smp", "2", "-nic", "none", "-vga", "std",
            # A conventional bridge avoids native PCIe slot interrupts.
            "-global", "ICH9-LPC.acpi-pci-hotplug-with-bridge-support=on",
            "-device", "pci-bridge,id=hp,chassis_nr=1,addr=5",
            "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={code}",
            "-drive", f"if=pflash,format=raw,unit=1,file={work / 'vars.fd'}",
            "-drive", f"format=raw,file=fat:rw:{work / 'esp'}",
            "-display", "none", "-monitor", "none", "-S", "-no-reboot",
            "-serial", f"unix:{serial},server=on,wait=off",
            "-qmp", f"unix:{qmp},server=on,wait=off",
        ]
        with args.log.open("wb") as log, (work / "qemu.log").open("wb") as stderr:
            process = subprocess.Popen(command, stdout=stderr, stderr=subprocess.STDOUT)
            try:
                with connect(serial, process) as uart, connect(qmp, process) as monitor:
                    exercise(VM(process, uart, monitor, log, args.timeout))
            except (RuntimeError, OSError, ValueError) as error:
                print(f"FAIL: {error}; serial log: {args.log}")
                print((work / "qemu.log").read_text(errors="replace")[-2000:])
                return 1
            finally:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
