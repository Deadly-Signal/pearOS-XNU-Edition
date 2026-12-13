#!/usr/bin/env bash
#
# Boot pearBoot under QEMU/OVMF and capture the serial log.
#
# The loader embeds the kernel at build time, so this needs only
# build/pearboot/pearboot.efi (scripts/build-pearboot.sh) and an OVMF build.
#
# Usage:
#   scripts/run-pearboot-qemu.sh [--timeout SECONDS] [--log FILE]
#                                [--expect PATTERN] [--cpu MODEL]
#                                [--smp COUNT]
#                                [--no-panic-exit] [--panic-marker REGEX]
#                                [--fail-marker REGEX] [--no-fail-exit]
#
# Environment:
#   PEARBOOT_EFI           loader to boot (default: build/pearboot/pearboot.efi)
#   OVMF_CODE              OVMF code image (default: first existing 4M/2M build)
#   OVMF_VARS              OVMF variable store (default: matching VARS image)
#   PEARBOOT_PANIC_MARKERS extended regex of "the run is over" markers
#   PEARBOOT_FAIL_MARKERS  extended regex of "the boot failed" markers
#
# The run stops as soon as the serial log matches a panic marker instead of
# waiting for the full timeout, because a panicked kernel is never going to
# print anything more. A failure marker means the boot is over too: a kext that
# fails to load will not come back, and the kernel waits for a root device
# forever once it prints "Still waiting for root device". Exit status:
#   0  the requested --expect pattern matched (or none was requested)
#   1  --expect was not found, or QEMU failed to start
#   3  the kernel panicked (marker matched)
#   4  the boot failed (failure marker matched)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
TIMEOUT=30
CPU=Haswell
SMP=1
LOG=
EXPECT=
PANIC_EXIT=1
FAIL_EXIT=1
# Markers that mean the kernel stopped for good. "panic(cpu" is the first line
# of an XNU panic; "MACH Reboot" and the uptime banner follow it. OVMF output
# never contains these.
PANIC_MARKERS=${PEARBOOT_PANIC_MARKERS:-'panic\(cpu |MACH Reboot|Debugger called|System uptime in nanoseconds'}
# Markers that mean the boot ended in a failure rather than a panic. A kext that
# fails to load will never come back, and after "Still waiting for root device"
# the kernel just spins on the 60 s ROOTDEVICETIMEOUT loop, so waiting for the
# full timeout adds nothing.
FAIL_MARKERS=${PEARBOOT_FAIL_MARKERS:-'Can.t load kext |Not entitled to link kext|Still waiting for root device'}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        --log) LOG=$2; shift 2 ;;
        --expect) EXPECT=$2; shift 2 ;;
        --cpu) CPU=$2; shift 2 ;;
        --smp) SMP=$2; shift 2 ;;
        --no-panic-exit) PANIC_EXIT=0; shift ;;
        --fail-marker) FAIL_MARKERS=$2; shift 2 ;;
        --no-fail-exit) FAIL_EXIT=0; shift ;;
        --panic-marker) PANIC_MARKERS=$2; shift 2 ;;
        -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
        *) echo "run-pearboot-qemu.sh: unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$EFI" ]; then
    echo "run-pearboot-qemu.sh: $EFI missing; run scripts/build-pearboot.sh" >&2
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
    echo "run-pearboot-qemu.sh: no OVMF firmware found; set OVMF_CODE" >&2
    exit 1
fi
if [ -z "${OVMF_VARS:-}" ]; then
    case "$OVMF_CODE" in
        *_4M.fd) OVMF_VARS=${OVMF_CODE%_CODE_4M.fd}_VARS_4M.fd ;;
        *) OVMF_VARS=${OVMF_CODE%CODE.fd}VARS.fd ;;
    esac
fi
if [ ! -f "$OVMF_VARS" ]; then
    echo "run-pearboot-qemu.sh: OVMF variable store $OVMF_VARS missing" >&2
    exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearboot-qemu.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

LOG=${LOG:-$WORK/serial.log}
mkdir -p "$WORK/esp/EFI/BOOT"
cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
cp "$OVMF_VARS" "$WORK/vars.fd"

echo "==> pearBoot: $EFI"
echo "==> OVMF: $OVMF_CODE"
echo "==> serial: $LOG"
echo "==> qemu: q35, 2G, -cpu $CPU, -smp $SMP"

# The log is truncated up front so a stale file can never trigger the panic
# detector (or --expect) from a previous run.
: >"$LOG"

qemu-system-x86_64 \
    -M q35 -m 2G -cpu "$CPU" -smp "$SMP" \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    -drive format=raw,file=fat:rw:"$WORK/esp" \
    -display none -serial file:"$LOG" -no-reboot -no-shutdown \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!

# Watch the serial log instead of blocking on QEMU. Two ways out:
#   - a panic marker appears: the kernel will not continue, stop early;
#   - the deadline passes: a booted kernel simply sits idle, stop as before.
PANICKED=0
FAILED=0
TIMED_OUT=0
DEADLINE=$((SECONDS + TIMEOUT))
while kill -0 "$QPID" 2>/dev/null; do
    if [ "$PANIC_EXIT" = 1 ] && grep -Eq -- "$PANIC_MARKERS" "$LOG" 2>/dev/null; then
        PANICKED=1
        kill "$QPID" 2>/dev/null || true
        break
    fi
    if [ "$FAIL_EXIT" = 1 ] && grep -Eq -- "$FAIL_MARKERS" "$LOG" 2>/dev/null; then
        FAILED=1
        kill "$QPID" 2>/dev/null || true
        break
    fi
    if [ "$SECONDS" -ge "$DEADLINE" ]; then
        TIMED_OUT=1
        kill "$QPID" 2>/dev/null || true
        break
    fi
    sleep 0.5
done

RC=0
wait "$QPID" 2>/dev/null || RC=$?

# OVMF paints the text console with ANSI escapes; strip them for readability.
tr -d '\r' <"$LOG" | sed $'s/\033\[[0-9;]*[A-Za-z]//g' | tail -n 40

if [ "$PANICKED" = 1 ]; then
    echo
    echo "==> panic detected, stopped early (no need to wait for the timeout)"
    # Print the panic line and the fault line, the two most useful lines.
    tr -d '\r' <"$LOG" | sed $'s/\033\[[0-9;]*[A-Za-z]//g' \
        | grep -E 'panic\(cpu |Fault CR2' | head -n 4 || true
    exit 3
fi

# Any non-zero status other than a signal death (we kill QEMU) is a real
# failure to start, e.g. a bad drive specification.
if [ "$RC" -ne 0 ] && [ "$RC" -ne 143 ] && [ "$RC" -ne 124 ]; then
    echo "run-pearboot-qemu.sh: qemu exited with status $RC" >&2
    cat "$WORK/qemu.out" >&2
    exit 1
fi

if [ "$FAILED" = 1 ]; then
    echo
    echo "==> boot failure detected, stopped early"
    tr -d '\r' <"$LOG" | sed $'s/\033\[[0-9;]*[A-Za-z]//g' \
        | grep -E -- "$FAIL_MARKERS" | head -n 6 || true
    exit 4
fi

if [ "$TIMED_OUT" = 0 ] && [ "$RC" -eq 0 ]; then
    echo "==> qemu exited on its own"
fi

if [ -n "$EXPECT" ]; then
    if grep -q -- "$EXPECT" "$LOG"; then
        echo "==> matched: $EXPECT"
    else
        echo "run-pearboot-qemu.sh: expected '$EXPECT' not in $LOG" >&2
        exit 1
    fi
fi
