#!/usr/bin/env python3
"""Boot pearBoot in QEMU and log the serial console.

This is the test driver for a *real* Darwin userland: it boots the image and
waits for a marker (launchd's banner, a shell prompt, or a panic), logging every
serial byte to a file. It is deliberately dumb about what runs: the image
decides whether that is pearsh, launchd, bash or zsh.

Usage:
  scripts/boot-serial-test.py [--expect REGEX] [--timeout SECS] [--log PATH]
                              [--send LINE]...

Exit: 0 if --expect matched, 1 otherwise.
"""
import argparse
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
EFI = os.environ.get("PEARBOOT_EFI", os.path.join(ROOT, "build/pearboot/pearboot.efi"))


def find_ovmf():
    for code in ("/usr/share/OVMF/OVMF_CODE_4M.fd", "/usr/share/OVMF/OVMF_CODE.fd",
                 "/usr/share/edk2/ovmf/OVMF_CODE.fd", "/usr/share/qemu/OVMF_CODE.fd"):
        if os.path.exists(code):
            return code
    raise SystemExit("no OVMF firmware found; set OVMF_CODE")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--expect", default=r"launchd:| # |login:|panic",
                    help="regex to wait for (default: any userspace marker)")
    ap.add_argument("--fail", action="append", default=[],
                    help="regex that means the boot failed; stops at once (repeatable)")
    ap.add_argument("--timeout", type=float, default=240.0)
    ap.add_argument("--log", default="/tmp/pearboot-shell.log")
    ap.add_argument("--send", action="append", default=[],
                    help="line to send after the marker matches (repeatable)")
    args = ap.parse_args()

    # A kernel panic is always the end of a boot: stop as soon as it appears
    # instead of waiting out the whole timeout.
    fail_res = [re.compile(p.encode()) for p in
                (args.fail or [r"panic\(|initproc failed to start|"
                               r"MACH Reboot|Library not loaded|Symbol not found"])]

    # Temp dirs go outside the repository; /tmp may be a small tmpfs, so prefer
    # $TMPDIR when the caller set one.
    work = tempfile.mkdtemp(prefix="pearboot-boot.")
    esp = os.path.join(work, "esp", "EFI", "BOOT")
    os.makedirs(esp)
    shutil.copy(EFI, os.path.join(esp, "BOOTX64.EFI"))
    code = os.environ.get("OVMF_CODE", find_ovmf())
    if "_4M.fd" in code:
        vars_ = code.replace("_CODE_4M.fd", "_VARS_4M.fd")
    else:
        vars_ = code.replace("CODE.fd", "VARS.fd")
    shutil.copy(vars_, os.path.join(work, "vars.fd"))
    sock_path = os.path.join(work, "serial.sock")

    qemu = subprocess.Popen([
        "qemu-system-x86_64", "-M", "q35", "-m", "2G", "-cpu", "Haswell",
        "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={code}",
        "-drive", f"if=pflash,format=raw,unit=1,file={work}/vars.fd",
        "-drive", f"format=raw,file=fat:rw:{work}/esp",
        "-display", "none", "-monitor", "none",
        "-serial", f"unix:{sock_path},server=on,wait=off",
        "-no-reboot", "-no-shutdown",
    ], stdout=open(os.path.join(work, "qemu.out"), "wb"), stderr=subprocess.STDOUT)

    log = bytearray()
    try:
        for _ in range(400):
            if os.path.exists(sock_path):
                break
            time.sleep(0.05)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sock_path)
        s.setblocking(False)

        def pump(duration):
            end = time.time() + duration
            while time.time() < end:
                try:
                    chunk = s.recv(65536)
                    if not chunk:
                        return
                except BlockingIOError:
                    time.sleep(0.01)
                    continue
                log.extend(chunk)

        rx = re.compile(args.expect.encode())
        end = time.time() + args.timeout
        matched = False
        failed = False
        while time.time() < end:
            pump(0.2)
            text = bytes(log)
            if rx.search(text):
                matched = True
                break
            if any(f.search(text) for f in fail_res):
                failed = True
                break
        # A little more, so the response to a command is captured.
        pump(float(os.environ.get("PEARBOOT_AFTER", "2.0")))

        if matched and not failed:
            for line in args.send:
                log.clear()
                s.sendall((line + "\r").encode())
                pump(2.5)

        with open(args.log, "wb") as f:
            f.write(bytes(log))
        sys.stdout.buffer.write(bytes(log))
        sys.stdout.buffer.flush()
        print(f"\n--- serial log: {args.log} ({len(log)} bytes) ---")
        return 0 if (matched and not failed) else 1
    finally:
        qemu.kill()
        qemu.wait()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
