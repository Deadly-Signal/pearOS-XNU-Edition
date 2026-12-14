#!/usr/bin/env bash
#
# Boot pearBoot with RAMFB as the only display adapter and assert the pixels the
# RAMFB kext published through fw_cfg.
#
# The main Darwin test asserts the QEMU standard VGA scanout, so both displays
# cannot be sampled from one console. This script reuses the same EFI image and
# peripheral set but drops `-vga std`, which makes the RAMFB scanout the one QEMU
# renders.
#
# Usage:
#   scripts/test-ramfb-qemu.sh [--timeout SECONDS] [--smp COUNT]
#
# Environment:
#   PEARBOOT_EFI         loader to boot (default: build/pearboot/pearboot.efi)
#   PEARBOOT_RAMFB_LOG   serial log (default: /tmp/pearboot-ramfb.log)
#   RAMFB_QMP_PORT       QMP TCP port (default: 5598)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
TIMEOUT=200
SMP=2
LOG=${PEARBOOT_RAMFB_LOG:-/tmp/pearboot-ramfb.log}
QMP_PORT=${RAMFB_QMP_PORT:-5598}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        --smp) SMP=$2; shift 2 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "test-ramfb-qemu.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$EFI" ]; then
    echo "test-ramfb-qemu.sh: $EFI missing; run scripts/build-pearboot.sh" >&2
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
    echo "test-ramfb-qemu.sh: no OVMF firmware found; set OVMF_CODE" >&2
    exit 1
fi
if [ -z "${OVMF_VARS:-}" ]; then
    case "$OVMF_CODE" in
        *_4M.fd) OVMF_VARS=${OVMF_CODE%_CODE_4M.fd}_VARS_4M.fd ;;
        *) OVMF_VARS=${OVMF_CODE%CODE.fd}VARS.fd ;;
    esac
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearboot-ramfb.XXXXXX")
mkdir -p "$WORK/esp/EFI/BOOT"
cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
cp "$OVMF_VARS" "$WORK/vars.fd"
SERIAL=$WORK/serial.log
SCREENSHOT=$WORK/screen.ppm
: >"$SERIAL"

echo "==> RAMFB test: $EFI"
echo "==> log: $SERIAL"

# RAMFB is the only display adapter, so QEMU's screendump is its scanout.
qemu-system-x86_64 \
    -M q35 -m 2G -cpu Haswell -smp "$SMP" \
    -device ramfb -vga none \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    -drive format=raw,file=fat:rw:"$WORK/esp" \
    -display none \
    -qmp "tcp:127.0.0.1:$QMP_PORT,server=on,wait=off" \
    -serial "file:$SERIAL" \
    -no-reboot -no-shutdown \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
cleanup() {
    kill "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
}
trap 'cleanup; rm -rf "$WORK"' EXIT

# Wait for the kext to publish the scanout before asking for a dump.
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "PearRamfb: RAMFB active" "$SERIAL" 2>/dev/null; then
        break
    fi
    if grep -q "panic(cpu" "$SERIAL" 2>/dev/null; then
        echo "FAIL: kernel panicked before RAMFB activated" >&2
        tail -40 "$SERIAL" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "PearRamfb: RAMFB active 1280x800" "$SERIAL"; then
    echo "FAIL: RAMFB did not activate" >&2
    tail -40 "$SERIAL" >&2
    exit 1
fi

python3 "$ROOT/scripts/check-ramfb-scanout.py" "$QMP_PORT" "$SCREENSHOT"

echo "PASS: RAMFB scanout matches the driver's published pattern"
