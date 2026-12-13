#!/usr/bin/env bash
#
# Boot pearBoot with the real Darwin userland (dyld + libSystem + pearOS's
# launchd) and drive the interactive bash that launchd starts.
#
# Unlike scripts/test-shell-qemu.sh (the static bootstrap pearinit/pearsh
# fallback), this exercises the real stack: XNU execs /sbin/launchd, dyld maps
# libSystem, launchd becomes the bootstrap server, and launchd spawns /bin/bash
# with the console as its standard descriptors.
#
# It asserts on real output, not on timing:
#   1. launchd reaches its bootstrap loop;
#   2. launchd starts /bin/bash and bash prints an interactive prompt;
#   3. input works: echo, pwd and cd change what the next pwd prints;
#   4. an external program runs: `/bin/bash -c ...` forks and execs bash again;
#   5. the shell survives a failing command and launchd keeps serving;
#   6. with --toybox, the toybox applets work (`ls`, `sed`, `grep`, `uname`),
#      which is what proves a staged from-source artifact carries the toolbox.
#
# Usage:
#   scripts/test-darwin-shell-qemu.sh [--timeout SECONDS] [--smp COUNT]
#                                    [--toybox]
#
# Environment:
#   PEARBOOT_EFI   loader to boot (default: build/pearboot/pearboot.efi)
#   PEARBOOT_DARWIN_LOG  serial log (default: /tmp/pearboot-darwin-shell.log)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
TIMEOUT=200
SMP=2
TOYBOX=0
LOG=${PEARBOOT_DARWIN_LOG:-/tmp/pearboot-darwin-shell.log}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        --smp) SMP=$2; shift 2 ;;
        --toybox) TOYBOX=1; shift ;;
        -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
        *) echo "test-darwin-shell-qemu.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$EFI" ]; then
    echo "test-darwin-shell-qemu.sh: $EFI missing; run scripts/build-pearboot.sh" >&2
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
    echo "test-darwin-shell-qemu.sh: no OVMF firmware found; set OVMF_CODE" >&2
    exit 1
fi
if [ -z "${OVMF_VARS:-}" ]; then
    case "$OVMF_CODE" in
        *_4M.fd) OVMF_VARS=${OVMF_CODE%_CODE_4M.fd}_VARS_4M.fd ;;
        *) OVMF_VARS=${OVMF_CODE%CODE.fd}VARS.fd ;;
    esac
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearboot-darwin.XXXXXX")
mkdir -p "$WORK/esp/EFI/BOOT"
cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
cp "$OVMF_VARS" "$WORK/vars.fd"
SOCKET=$WORK/serial.sock

echo "==> Darwin shell test: $EFI"
echo "==> OVMF: $OVMF_CODE"
echo "==> qemu: q35, 2G, -cpu Haswell, -smp $SMP"
echo "==> log: $LOG"
: >"$LOG"

qemu-system-x86_64 \
    -M q35 -m 2G -cpu Haswell -smp "$SMP" \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    -drive format=raw,file=fat:rw:"$WORK/esp" \
    -display none -monitor none \
    -serial "unix:$SOCKET,server=on,wait=off" \
    -no-reboot -no-shutdown \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
cleanup() {
    kill "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
}
trap 'cleanup; rm -rf "$WORK"' EXIT

for _ in $(seq 1 100); do
    [ -S "$SOCKET" ] && break
    sleep 0.1
done
if [ ! -S "$SOCKET" ]; then
    echo "test-darwin-shell-qemu.sh: QEMU did not create the serial socket" >&2
    cat "$WORK/qemu.out" >&2
    exit 1
fi

export SOCKET LOG
export PEARBOOT_DARWIN_TIMEOUT=$TIMEOUT
export PEARBOOT_DARWIN_TOYBOX=$TOYBOX

expect -f - <<'EXPECT'
set timeout $env(PEARBOOT_DARWIN_TIMEOUT)
# The serial line turns LF into CRLF, and the console echoes CR; strip both so
# patterns are written the way the program prints them.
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

# The bash prompt is "bash-5.3#" as root with no PS1. Match the version
# generically so a PureDarwin update does not break the test.
set prompt {bash-[0-9.]+# }

# 1. launchd must be the PID 1 that serves the bootstrap port.
wait_for {launchd: serving the bootstrap port} \
    "launchd never reached its bootstrap loop (kernel did not exec it?)"
wait_for {launchd: started /bin/bash} "launchd did not spawn the shell"

# 2. The real shell runs: bash prints an interactive prompt.
wait_for $prompt "bash never printed a prompt"

# 3. Input reaches the shell and the builtins work.
send "echo pear os\r"
wait_for {pear os} "echo produced no output"
wait_for $prompt "no prompt after echo"

# Match the whole line, not just the text: expect's `^` anchors the whole
# buffer, not each line, and the serial console echoes CR several times, so
# accept any run of CR/LF around the path instead of one exact sequence.
send "pwd\r"
wait_for {[\r\n]+/[\r\n]+} "pwd did not print the root directory"
wait_for $prompt "no prompt after pwd"

send "cd /usr\r"
wait_for $prompt "cd /usr did not return to the prompt"
send "pwd\r"
wait_for {[\r\n]+/usr[\r\n]+} "pwd after cd printed the wrong directory"
wait_for $prompt "no prompt after pwd in /usr"
send "cd /\r"
wait_for $prompt "cd / did not return to the root"

# 4. A failing command must not take the shell down.
send "nosuchcommand\r"
wait_for {command not found} "a missing command was not reported"
wait_for $prompt "the shell died after a missing command"

# 5. An external program: bash forks and execs another bash.
send "/bin/bash -c 'echo child shell'\r"
wait_for {child shell} "the external bash produced no output"
wait_for $prompt "the external bash did not return to the prompt"

# 6. The toybox applet set, when the image was staged from an artifact that
# carries it. Each check uses a real applet, not just `toybox --help`.
if {$env(PEARBOOT_DARWIN_TOYBOX) == 1} {
    send "ls /bin\r"
    # `ls` prints columns, so match the name anywhere on the output line; the
    # echoed command is only "ls /bin", which cannot contain it.
    wait_for {toybox} "ls did not list toybox in /bin"
    wait_for $prompt "no prompt after ls"

    send "echo pear-os | sed s/pear/PEAR/\r"
    wait_for {PEAR-os} "sed did not transform its input"
    wait_for $prompt "no prompt after sed"

    # Read from a pipe, not from an /etc file, so the check depends only on the
    # applet and not on what the root image happens to contain.
    send "printf 'x\\ny\\n' | grep -c y\r"
    wait_for {[\r\n]+1[\r\n]+} "grep did not count the piped line"
    wait_for $prompt "no prompt after grep"

    # XNU reports "Darwin" from uname; the echo of the command itself does not
    # contain that word.
    send "uname -s\r"
    wait_for {Darwin} "uname -s did not print Darwin"
    wait_for $prompt "no prompt after uname"
}

puts "PASS: launchd -> dyld/libSystem -> bash -> input -> builtins -> exec"
exit 0
EXPECT
