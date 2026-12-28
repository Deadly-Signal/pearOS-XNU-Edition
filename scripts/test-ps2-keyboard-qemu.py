#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Boot the real Darwin shell and drive the PC keyboard through QEMU QMP.

No commands under test are sent over serial: serial captures their results.
One separate UART command proves serial and keyboard can coexist. Requires a
pearBoot EFI image containing the staged Darwin userland.
"""
import argparse
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
PROMPT = rb"bash-[^\r\n]*# "
FIRMWARE = (
    "/usr/share/OVMF/OVMF_CODE_4M.fd",
    "/usr/share/OVMF/OVMF_CODE.fd",
    "/usr/share/edk2/ovmf/OVMF_CODE.fd",
    "/usr/share/qemu/OVMF_CODE.fd",
)
PLAIN = dict(zip("0123456789", "0123456789"))
PLAIN.update({
    " ": "spc", "\n": "ret", "-": "minus", "=": "equal",
    "[": "bracket_left", "]": "bracket_right", ";": "semicolon",
    "'": "apostrophe", chr(96): "grave_accent", "\\": "backslash",
    ",": "comma", ".": "dot", "/": "slash",
})
SHIFTED = dict(zip("!@#$%^&*()", "1234567890"))
SHIFTED.update({"_": "-", "+": "=", "{": "[", "}": "]", ":": ";",
                '"': "'", "~": chr(96), "|": "\\", "<": ",", ">": ".", "?": "/"})


class VM:
    def __init__(self, process, serial, qmp, log, timeout):
        self.process = process
        self.serial = serial
        self.qmp = qmp
        self.replies = qmp.makefile("rb")
        self.log = log
        self.timeout = timeout
        self.data = bytearray()
        if "QMP" not in json.loads(self.replies.readline()):
            raise RuntimeError("missing QMP greeting")
        self.execute("qmp_capabilities")

    def execute(self, command, arguments=None):
        request = {"execute": command}
        if arguments is not None:
            request["arguments"] = arguments
        self.qmp.sendall(json.dumps(request).encode() + b"\n")
        for line in self.replies:
            message = json.loads(line)
            if "error" in message:
                raise RuntimeError(f"QMP {command}: {message['error']}")
            if "return" in message:
                return message["return"]
        raise RuntimeError(f"QMP disconnected during {command}")

    def wait(self, pattern, start=0, timeout=None):
        deadline = time.monotonic() + (
            self.timeout if timeout is None else timeout)
        while time.monotonic() < deadline:
            match = re.search(pattern, self.data[start:])
            if match:
                return start + match.end()
            if b"panic(cpu " in self.data:
                raise RuntimeError("XNU panicked")
            if self.process.poll() is not None:
                raise RuntimeError("QEMU exited")
            if select.select([self.serial], [], [], 0.25)[0]:
                chunk = self.serial.recv(65536)
                if not chunk:
                    raise RuntimeError("serial connection closed")
                self.data.extend(chunk)
                self.log.write(chunk)
                self.log.flush()
        raise RuntimeError(f"timed out waiting for {pattern!r}")

    def key(self, *keys):
        # QMP generates actual PC make/break events, not tty characters.
        self.execute("send-key", {"keys": [
            {"type": "qcode", "data": key} for key in keys
        ], "hold-time": 40})
        time.sleep(0.075)

    def type(self, text):
        for ch in text:
            start = len(self.data)
            if ch in SHIFTED:
                base = SHIFTED[ch]
                self.key("shift", PLAIN.get(base, base))
            elif "A" <= ch <= "Z":
                self.key("shift", ch.lower())
            elif "a" <= ch <= "z":
                self.key(ch)
            else:
                self.key(PLAIN[ch])
            # Do not send the next key until this one has reached the guest
            # and been echoed. Fixed host-side delays lose input when TCG or
            # the scheduler briefly stalls the guest between keys.
            echo = rb"\r*\n" if ch == "\n" else re.escape(ch.encode())
            try:
                self.wait(echo, start, timeout=min(self.timeout, 30))
            except RuntimeError as error:
                raise RuntimeError(f"no terminal echo for key {ch!r}: {error}") \
                    from error

    def result(self, marker, start):
        # Match a complete output line, not the command's echoed text.
        # Darwin's console can produce CR-CR-LF; readline also emits a
        # bare CR after disabling bracketed paste before command output.
        end = self.wait(rb"[\r\n]" + re.escape(marker) + rb"\r*\n", start)
        end = self.wait(PROMPT, end)
        print(f"PASS: {marker.decode()}", flush=True)
        return end


def connect(path, process):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        client = socket.socket(socket.AF_UNIX)
        try:
            client.connect(str(path))
            client.settimeout(10)
            return client
        except OSError:
            client.close()
            if process.poll() is not None:
                break
            time.sleep(0.1)
    raise RuntimeError(f"QEMU socket unavailable: {path.name}")


def test(vm, require_irq=False, fixed_sci=False):
    vm.execute("cont")
    vm.wait(rb"pearOS: PS/2 console keyboard ready")
    if require_irq and b"pearOS: PS/2 IRQ1 routed" not in vm.data:
        raise RuntimeError("keyboard silently fell back to polling")
    vm.wait(rb"pear-console-session: controlling tty ready")
    pos = vm.wait(PROMPT)
    print("PASS: PS/2 initialized and Darwin shell is ready", flush=True)

    vm.type("printf '%s%s\\n' PEAR_KBD_ OK\n")
    pos = vm.result(b"PEAR_KBD_OK", pos)
    if require_irq and b"pearOS: PS/2 IRQ1 input delivered" not in vm.data:
        raise RuntimeError("no keyboard IRQ delivered")
    if fixed_sci:
        if b"PearACPI: fixed SCI ready" not in vm.data:
            raise RuntimeError("fixed SCI service did not attach")
        for count in range(2):
            before = len(vm.data)
            vm.execute("system_powerdown")
            vm.wait(rb"PearACPI: fixed SCI power-button event", before)
        print("PASS: two fixed SCI power-button events acknowledged", flush=True)

    vm.type("echo EDIT_OX")
    vm.key("backspace")
    vm.type("K\n")
    pos = vm.result(b"EDIT_OK", pos)

    vm.type("printf '%s%s\\n' ARROW_ OXK")
    vm.key("left")
    vm.key("backspace")
    vm.key("ret")
    pos = vm.result(b"ARROW_OK", pos)

    # The staged inputrc maps PC navigation sequences on TERM=vt100.
    vm.type("printf '%s%s\\n' DELETE_ OKX")
    vm.key("left")
    vm.key("delete")
    vm.key("ret")
    pos = vm.result(b"DELETE_OK", pos)

    vm.type("echo ignored")
    vm.key("ctrl", "u")
    vm.type("echo CTRL_U_OK\n")
    pos = vm.result(b"CTRL_U_OK", pos)

    vm.type("echo should-not-execute")
    vm.key("ctrl", "c")
    pos = vm.wait(PROMPT, pos)
    vm.type("echo CTRL_C_OK\n")
    pos = vm.result(b"CTRL_C_OK", pos)

    vm.type("echo ")
    vm.key("caps_lock")
    vm.type("caps")
    vm.key("caps_lock")
    vm.type("_OK\n")
    pos = vm.result(b"CAPS_OK", pos)

    vm.type("echo HISTORY_OK\n")
    pos = vm.result(b"HISTORY_OK", pos)
    vm.key("up")
    vm.key("ret")
    pos = vm.result(b"HISTORY_OK", pos)

    vm.serial.sendall(b"printf '%s%s\\n' SERIAL_ STILL_OK\r")
    vm.result(b"SERIAL_STILL_OK", pos)
    print("PASS: without a desktop owner, keyboard and UART reach the BSD console", flush=True)

    vm.execute("input-send-event", {"events": [
        {"type": "btn", "data": {"down": True, "button": "left"}},
        {"type": "rel", "data": {"axis": "x", "value": 12}},
        {"type": "rel", "data": {"axis": "y", "value": -7}},
        {"type": "btn", "data": {"down": False, "button": "left"}},
    ]})
    vm.wait(rb"pearOS: PS/2 HID mouse event delivered")
    print("PASS: PS/2 mouse packets reach the shared HID event path", flush=True)


def test_virtio_input(vm):
    vm.execute("cont")
    vm.wait(rb"PearVirtIOInput: event queue ready")
    vm.wait(rb"pear-console-session: controlling tty ready")
    pos = vm.wait(PROMPT)
    print("PASS: VirtIO input queues and Darwin shell are ready", flush=True)
    # A non-character modifier proves the device before command echo begins.
    vm.key("shift")
    vm.wait(rb"PearVirtIOInput: first input event delivered")
    vm.type("echo VIRTIOKEYOK\n")
    pos = vm.result(b"VIRTIOKEYOK", pos)
    vm.execute("input-send-event", {"events": [
        {"type": "btn", "data": {"down": True, "button": "left"}},
        {"type": "rel", "data": {"axis": "x", "value": 12}},
        {"type": "rel", "data": {"axis": "y", "value": -7}},
        {"type": "btn", "data": {"down": False, "button": "left"}},
    ]})
    vm.wait(rb"PearVirtIOInput: first pointer event delivered")
    tablets = [device for device in vm.execute("query-mice")
               if device.get("absolute")]
    if not tablets:
        raise RuntimeError("QEMU did not expose an absolute pointer device")
    vm.execute("human-monitor-command", {
        "command-line": f"mouse_set {tablets[0]['index']}"})
    if not any(device.get("index") == tablets[0]["index"] and
               device.get("current") for device in vm.execute("query-mice")):
        raise RuntimeError("QEMU could not select the absolute pointer device")
    vm.execute("input-send-event", {"events": [
        {"type": "abs", "data": {"axis": "x", "value": 20000}},
        {"type": "abs", "data": {"axis": "y", "value": 12000}},
    ]})
    vm.wait(rb"PearVirtIOInput: absolute pointer event delivered")
    print("PASS: VirtIO keyboard and pointer events reach the shared HID path",
          flush=True)

def test_serial_only(vm):
    vm.execute("cont")
    pos = vm.wait(PROMPT)
    if b"pearOS: PS/2 console keyboard ready" in vm.data:
        raise RuntimeError("keyboard attached without an i8042 controller")
    vm.serial.sendall(b"printf '%s%s\\n' NO_I8042_ OK\r")
    vm.result(b"NO_I8042_OK", pos)
    print("PASS: absent i8042 leaves serial console functional", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=Path(os.environ.get(
        "PEAROS_ISO", ROOT / "build/pearos-x86_64.iso")))
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--require-irq", action="store_true",
                        help="require real IRQ1 input instead of polling fallback")
    parser.add_argument("--fixed-sci", action="store_true",
                        help="test QMP power-button events with the fixed-sci image")
    parser.add_argument("--serial-only", action="store_true",
                        help="boot without i8042 and verify UART fallback")
    parser.add_argument("--virtio-input", action="store_true",
                        help="boot without i8042 and test VirtIO keyboard/pointer")
    parser.add_argument("--log", type=Path, default=Path(os.environ.get(
        "PEARBOOT_KEYBOARD_LOG", "/tmp/pearboot-keyboard.log")))
    args = parser.parse_args()
    code = os.environ.get("OVMF_CODE") or next(
        (path for path in FIRMWARE if Path(path).is_file()), None)
    if not code or not args.iso.is_file():
        parser.error("OVMF and a bootable pearOS ISO are required")
    vars_path = Path(os.environ.get("OVMF_VARS") or code.replace(
        "OVMF_CODE", "OVMF_VARS"))
    if not vars_path.is_file():
        parser.error("OVMF_VARS is required")
    with tempfile.TemporaryDirectory(prefix="pear-keyboard-") as workdir:
        work = Path(workdir)
        shutil.copyfile(vars_path, work / "vars.fd")
        qmp, serial = work / "qmp.sock", work / "serial.sock"
        with (work / "qemu.log").open("wb") as qlog, args.log.open("wb") as log:
            process = subprocess.Popen([
                "qemu-system-x86_64", "-M",
                "q35,i8042=off" if args.serial_only or args.virtio_input else "q35",
                "-cpu", "Haswell",
                # No scanout: WindowServer cannot take keyboard ownership.
                "-m", "2G", "-smp", "2", "-vga", "none", "-nic", "none",
                *(["-device", "virtio-keyboard-pci,id=virtio_keyboard",
                   "-device", "virtio-mouse-pci,id=virtio_mouse",
                   "-device", "virtio-tablet-pci,id=virtio_tablet"]
                  if args.virtio_input else []),
                "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={code}",
                "-drive", f"if=pflash,format=raw,unit=1,file={work / 'vars.fd'}",
                "-cdrom", str(args.iso),
                "-display", "none", "-monitor", "none", "-S",
                "-qmp", f"unix:{qmp},server=on,wait=off",
                "-serial", f"unix:{serial},server=on,wait=off",
                "-no-reboot", "-no-shutdown",
            ], stdout=qlog, stderr=subprocess.STDOUT)
            try:
                with connect(serial, process) as uart, connect(qmp, process) as monitor:
                    vm = VM(process, uart, monitor, log, args.timeout)
                    if args.virtio_input:
                        test_virtio_input(vm)
                    elif args.serial_only:
                        test_serial_only(vm)
                    else:
                        test(vm, args.require_irq, args.fixed_sci)
            except (OSError, RuntimeError, ValueError) as error:
                print(f"FAIL: {error}; serial log: {args.log}", flush=True)
                if args.log.is_file():
                    print(args.log.read_text(errors="replace")[-2000:])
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
