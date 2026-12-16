#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise q35 PCI insert, driver matching, eject and slot reuse through AML."""
import argparse
import os
from pathlib import Path
import runpy
import re
import shutil
import subprocess
import tempfile

# Reuse the serial marker reader and event-aware QMP client without running
# the keyboard test's CLI.
scripts = Path(__file__).resolve().parent
support = runpy.run_path(str(scripts / "test-ps2-keyboard-qemu.py"))
connect = support["connect"]
VM = support["VM"]


def exercise(vm, vtd=False):
    vm.execute("cont")
    if vtd:
        # Confirm pearBoot accepted and copied the DMAR topology before
        # waiting for XNU to activate it; this separates handoff failures from
        # kernel activation failures in the CI serial tail.
        vm.wait(rb"pearboot: validated VT-d interrupt-remapping handoff bytes")
        print("PASS: pearBoot validated and handed off VT-d topology", flush=True)
        vm.wait(rb"PearVTd: interrupt remapping enabled")
        print("PASS: VT-d remapping enabled", flush=True)
    vm.wait(rb"PearAML: runtime ready")
    vm.wait(rb"PearACPI: fixed SCI ready")
    # Bridge 05.0 is S28. Its _E01 -> PCNT -> DVNT path uses slot << 3
    # for the child NameSeg. Distinct targets prove a second edge was handled.
    first_bar = None
    for slot, target in ((1, b"S08"), (2, b"S10"), (1, b"S08")):
        if slot == 2:
            # The same resident VM must still dispatch after BSD init. A CI
            # run without the upstream PureDarwin userland boots the static
            # bootstrap shell instead, so accept either shell prompt.
            vm.wait(rb"(?:bash-[0-9]|pearOS bootstrap shell \(pearsh\))")
            ready = vm.data.find(b"pearOS: ext4 root filesystem ready")
            root = vm.data.find(b"BSD root: md0")
            if ready < 0 or root < ready:
                raise RuntimeError("BSD selected the RAM disk before ext4 readiness")
            if re.search(rb"cannot mount root|mount\(\d+\) failed|failed loading /sbin/launchd|panic\(cpu", vm.data):
                raise RuntimeError("root mount or PID 1 failed during early hotplug")
            print("PASS: ext4 registered before first root mount; shell reached between insertions", flush=True)
        start = len(vm.data)
        vm.execute("device_add", {"driver": "pci-testdev", "id": f"probe{slot}",
                                  "bus": "hp", "addr": str(slot)})
        vm.wait(rb"PearAML: GPE 0x0*1 complete", start)
        vm.wait(rb"PearAML: Notify [^\r\n]*\b" + target +
                rb"_?\b[^\r\n]*value=(?:0x)?0*1\b", start)
        inserted = re.search(rb"inserted 01:0%d\.0 BAR0=0x([0-9a-f]+)" % slot, vm.data[start:])
        if not inserted or b"PearPCITest: attached" not in vm.data[start:]:
            raise RuntimeError("Device Check did not bind and verify the MMIO driver")
        bar = int(inserted.group(1), 16)
        if not bar or (first_bar is not None and first_bar != bar):
            raise RuntimeError("the released bridge aperture was not reused")
        first_bar = bar
        print(f"PASS: GPE 1 and {target.decode()} Device Check, driver attached BAR0={bar:#x}", flush=True)
        start = len(vm.data)
        vm.execute("device_del", {"id": f"probe{slot}"})
        vm.wait(rb"PearAML: GPE 0x0*1 complete", start)
        end = vm.data[start:]
        markers = [target + b"_ value=3", b"PearPCITest: stopped",
                   b"quiesced 01:0%d.0 DMA and interrupts disabled" % slot,
                   b"removed 01:0%d.0, BAR claims released" % slot]
        offset = 0
        for marker in markers:
            position = end.find(marker, offset)
            if position < 0:
                raise RuntimeError(f"missing or out-of-order eject marker {marker!r}")
            offset = position + len(marker)
        devices = vm.execute("qom-list", {"path": "/machine/peripheral"})
        if any(device["name"] == f"probe{slot}" for device in devices):
            raise RuntimeError("QEMU retained the ejected endpoint")
        print(f"PASS: {target.decode()} stopped, quiesced and absent from QEMU", flush=True)
    start = len(vm.data)
    vm.execute("system_powerdown")
    vm.wait(rb"PearACPI: fixed SCI power-button event", start)
    print("PASS: fixed SCI after PCI hotplug")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--efi", type=Path, default=Path(os.environ.get(
        "PEARBOOT_EFI", scripts.parent / "build/pearboot/pearboot.efi")))
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--vtd", action="store_true", help="require interrupt-only Intel VT-d")
    parser.add_argument("--log", type=Path, default=Path(tempfile.gettempdir())
                        / "pearboot-aml-runtime.log")
    args = parser.parse_args()
    if args.vtd and not (Path("/dev/kvm").is_char_device() and
                         os.access("/dev/kvm", os.R_OK | os.W_OK)):
        parser.error("--vtd requires an accessible /dev/kvm; QEMU EIM requires "
                     "KVM with kernel-irqchip=split")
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
            "qemu-system-x86_64",
            *(["-accel", "kvm,kernel-irqchip=split"] if args.vtd else []),
            "-M", "q35",
            # QEMU only exposes EIM-backed VT-d interrupt remapping when the
            # guest CPU advertises x2APIC as well as using split irqchip.
            # KVM may expose the AMD host vendor even when QEMU requests its
            # Intel Haswell model. XNU rejects that vendor, so make the model's
            # advertised vendor explicit for the Intel-only VT-d regression.
            "-cpu", "Haswell,+x2apic,vendor=GenuineIntel" if args.vtd else "Haswell",
            "-m", "2G", "-smp", "2", "-nic", "none", "-vga", "std",
            # A conventional bridge avoids native PCIe slot interrupts.
            "-global", "ICH9-LPC.acpi-pci-hotplug-with-bridge-support=on",
            "-device", "pci-bridge,id=hp,chassis_nr=1,addr=5,mem-reserve=2M,io-reserve=4K",
            "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={code}",
            "-drive", f"if=pflash,format=raw,unit=1,file={work / 'vars.fd'}",
            "-drive", f"format=raw,file=fat:rw:{work / 'esp'}",
            "-display", "none", "-monitor", "none", "-S", "-no-reboot",
            "-serial", f"unix:{serial},server=on,wait=off",
            "-qmp", f"unix:{qmp},server=on,wait=off",
        ]
        if args.vtd:
            command.extend(["-device", "intel-iommu,intremap=on,dma-translation=off,eim=on"])
        with args.log.open("wb") as log, (work / "qemu.log").open("wb") as stderr:
            process = subprocess.Popen(command, stdout=stderr, stderr=subprocess.STDOUT)
            try:
                with connect(serial, process) as uart, connect(qmp, process) as monitor:
                    exercise(VM(process, uart, monitor, log, args.timeout), args.vtd)
            except (RuntimeError, OSError, ValueError) as error:
                print(f"FAIL: {error}; serial log: {args.log}", flush=True)
                if args.log.is_file():
                    lines = args.log.read_text(errors="replace").splitlines()
                    print("--- guest serial tail ---", flush=True)
                    print("\n".join(lines[-120:]), flush=True)
                    print("--- end guest serial tail ---", flush=True)
                print("--- QEMU diagnostic tail ---", flush=True)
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
