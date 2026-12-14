#!/usr/bin/env bash
#
# Boot pearBoot in QEMU and drive the pearOS bootstrap shell over the serial
# console.
#
# This complements scripts/run-pearboot-qemu.sh, which only captures a log. The
# shell test needs a two-way console: QEMU's serial port is connected to a Unix
# socket, and the test script sends commands and matches the replies with
# expect.
#
# It asserts on real output, not on timing:
#   1. the kernel mounts the root image and execs /sbin/launchd (pearinit);
#   2. pearinit execs /bin/sh (pearsh) and the prompt appears;
#   3. builtins work: pwd, echo, cd (absolute and relative), help;
#   4. failure paths report errno and leave the shell running: a missing
#      directory for cd, and a command that cannot be exec'd;
#   5. an external command works: /bin/sh started from the shell;
#   6. the external shell exits back to the outer shell, and when the outer
#      shell exits pearinit restarts it (PID 1 must never exit).
#
# Usage:
#   scripts/test-shell-qemu.sh [--timeout SECONDS]
#
# Environment:
#   PEARBOOT_EFI   loader to boot (default: build/pearboot/pearboot.efi)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
TIMEOUT=120
LOG=${PEARBOOT_SHELL_LOG:-/tmp/pearboot-shell.log}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "test-shell-qemu.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$EFI" ]; then
    echo "test-shell-qemu.sh: $EFI missing; run scripts/build-pearboot.sh" >&2
    exit 1
fi

find_ovmf() {
    for code in \
        /usr/share/OVMF/OVMF_CODE_4M.fd \
        /usr/share/OVMF/OVMF_CODE.fd \
        /usr/share/edk2/ovmf/OVMF_CODE.fd \
        /usr/share/qemu/OVMF_CODE.fd; do
        if [ -f "$code" ]; then
            echo "$code"
            return 0
        fi
    done
    return 1
}

OVMF_CODE=${OVMF_CODE:-$(find_ovmf || true)}
if [ -z "${OVMF_CODE:-}" ]; then
    echo "test-shell-qemu.sh: no OVMF firmware found; set OVMF_CODE" >&2
    exit 1
fi
if [ -z "${OVMF_VARS:-}" ]; then
    case "$OVMF_CODE" in
        *_4M.fd) OVMF_VARS=${OVMF_CODE%_CODE_4M.fd}_VARS_4M.fd ;;
        *) OVMF_VARS=${OVMF_CODE%CODE.fd}VARS.fd ;;
    esac
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearboot-shell.XXXXXX")
mkdir -p "$WORK/esp/EFI/BOOT"
cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
cp "$OVMF_VARS" "$WORK/vars.fd"
SOCKET=$WORK/serial.sock
VGA_QMP_PORT=$(python3 - <<'PY'
import socket
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
)
VGA_SCREENSHOT=$WORK/screen.ppm
export ROOT VGA_QMP_PORT VGA_SCREENSHOT

echo "==> shell test: $EFI"
echo "==> OVMF: $OVMF_CODE"
echo "==> log: $LOG"
: >"$LOG"

qemu-system-x86_64 \
    -M q35 -m 2G -cpu Haswell \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    -drive format=raw,file=fat:rw:"$WORK/esp" \
    -vga std -display none -monitor none \
    -qmp "tcp:127.0.0.1:$VGA_QMP_PORT,server=on,wait=off" \
    -serial "unix:$SOCKET,server=on,wait=off" \
    -no-reboot -no-shutdown \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
cleanup() {
    kill "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
}
trap 'cleanup; rm -rf "$WORK"' EXIT

# Wait for QEMU to create the listening socket.
for _ in $(seq 1 100); do
    [ -S "$SOCKET" ] && break
    sleep 0.1
done
if [ ! -S "$SOCKET" ]; then
    echo "test-shell-qemu.sh: QEMU did not create the serial socket" >&2
    cat "$WORK/qemu.out" >&2
    exit 1
fi

export SOCKET LOG
export PEARBOOT_SHELL_TIMEOUT=$TIMEOUT

expect -f - <<'EXPECT'
set timeout $env(PEARBOOT_SHELL_TIMEOUT)
# The serial line turns LF into CRLF, and the shell echoes CR; strip both so
# patterns can be written the way the program prints them.
log_user 0
log_file -a $env(LOG)
spawn nc -U $env(SOCKET)
fconfigure $spawn_id -translation binary -buffering none

proc fail {message} {
    puts stderr "FAIL: $message"
    exit 1
}

proc wait_for {pattern message} {
    expect {
        -re $pattern {}
        timeout { fail $message }
    }
}

# Check the standard VGA display before the bootstrap shell takes over.
wait_for {pearOS: GOP text console enabled} "XNU did not acquire the GOP console"
if {[catch {exec python3 "$env(ROOT)/scripts/check-vga-scanout.py" \
    $env(VGA_QMP_PORT) "$env(VGA_SCREENSHOT).boot.ppm" \
    --expect-any {pearOS: GOP text console enabled} \
    --expect-any {pearos-pci:} --expect-any {Darwin Kernel Version} \
    --expect-any {PearVGA:} >@ stdout 2>@ stderr} message]} {
    fail "kernel text missing from VGA scanout: $message"
}

# 1. The kernel reaches userspace: pearinit prints its banner.
wait_for {pearinit: PID 1 running on Darwin/XNU} \
    "pearinit never ran (kernel did not exec /sbin/launchd)"

# 2. pearinit execs /bin/sh and the shell prints its banner and prompt.
wait_for {pearOS bootstrap shell \(pearsh\)} \
    "pearsh never ran (init could not exec /bin/sh)"
wait_for {/ # } "shell prompt never appeared"

# 3. Builtins.
send "pwd\r"
wait_for {/ # } "no prompt after pwd"

send "echo pear os\r"
wait_for {pear os} "echo produced no output"
wait_for {/ # } "no prompt after echo"

send "cd /usr\r"
wait_for {/usr # } "cd /usr did not change the prompt"
send "pwd\r"
wait_for {/usr} "pwd after cd printed the wrong directory"
wait_for {/usr # } "no prompt after pwd in /usr"

send "help\r"
wait_for {pearOS bootstrap shell} "help produced no output"
wait_for {/usr # } "no prompt after help"

# Relative cd, and a failing cd that must report errno 2 and keep the prompt.
send "cd ..\r"
wait_for {/ # } "cd .. did not return to the root"
send "cd /nope\r"
wait_for {cd: cannot change directory: 2} "failed cd did not report ENOENT"
wait_for {/ # } "failed cd disturbed the prompt"

# An unknown command forks, fails to exec, and must not take the shell down.
send "nosuchcommand\r"
wait_for {pearsh: cannot exec: 2} "failed exec did not report ENOENT"
wait_for {/ # } "failed exec disturbed the prompt"

# 4. An external command: the shell forks and execs /bin/sh again.
send "cd /\r"
wait_for {/ # } "cd / did not return to the root"
send "/bin/sh\r"
wait_for {pearOS bootstrap shell \(pearsh\)} "external /bin/sh did not run"
wait_for {/ # } "no prompt from the external shell"
send "exit\r"
# The external shell is a child of pearsh, so this returns to the *outer*
# shell; pearinit only sees the exit when the outer shell itself exits.
wait_for {/ # } "external shell did not return to the outer shell"
send "exit\r"

# 5. pearinit restarts the shell after exit.
wait_for {pearinit: shell exited, raw status 0 \(signal 0\)} \
    "init did not report the shell exit"
wait_for {pearOS bootstrap shell \(pearsh\)} "init did not restart the shell"
wait_for {/ # } "restarted shell has no prompt"

# pearsh's real prompt and builtin output must also reach the VGA pixels.
send "help\r"
wait_for {pearOS bootstrap shell} "help produced no output"
wait_for {/ # } "no prompt after help"
if {[catch {exec python3 "$env(ROOT)/scripts/check-vga-scanout.py" \
    $env(VGA_QMP_PORT) $env(VGA_SCREENSHOT) \
    --expect-text {pearOS bootstrap shell} --expect-text {/ #} \
    >@ stdout 2>@ stderr} message]} {
    fail "bootstrap shell missing from VGA scanout: $message"
}
puts "PASS: kernel -> pearinit -> pearsh -> builtins -> exec -> restart"
exit 0
EXPECT
