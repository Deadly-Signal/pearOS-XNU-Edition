#!/usr/bin/env bash
#
# Boot pearBoot with the VirtIO GPU as the only display adapter and assert the
# pixels the published `PearFramebuffer` service presents.
#
# The main Darwin test keeps `-vga std` and verifies the primary GOP text
# console; its VirtIO GPU remains secondary. This script reuses the same EFI
# image with `-vga none`, making VirtIO the primary display and exercising its
# own console rendering and host presentation.
#
# Usage:
#   scripts/test-virtio-gpu-qemu.sh [--timeout SECONDS] [--smp COUNT]
#
# Environment:
#   PEARBOOT_EFI              loader to boot (default: build/pearboot/pearboot.efi)
#   PEARBOOT_GPU_LOG          serial log (default: $TMPDIR/pearboot-gpu.$$.log)
#   GPU_QMP_PORT              QMP TCP port (default: a free ephemeral port)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
TIMEOUT=200
SMP=2
LOG=${PEARBOOT_GPU_LOG:-${TMPDIR:-/tmp}/pearboot-gpu.$$.log}
if [ -z "${GPU_QMP_PORT:-}" ]; then
    GPU_QMP_PORT=$(python3 - <<'PY'
import socket
with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    print(probe.getsockname()[1])
PY
)
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        --smp) SMP=$2; shift 2 ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "test-virtio-gpu-qemu.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$EFI" ]; then
    echo "test-virtio-gpu-qemu.sh: $EFI missing; run scripts/build-pearboot.sh" >&2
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
    echo "test-virtio-gpu-qemu.sh: no OVMF firmware found; set OVMF_CODE" >&2
    exit 1
fi
if [ -z "${OVMF_VARS:-}" ]; then
    case "$OVMF_CODE" in
        *_4M.fd) OVMF_VARS=${OVMF_CODE%_CODE_4M.fd}_VARS_4M.fd ;;
        *) OVMF_VARS=${OVMF_CODE%CODE.fd}VARS.fd ;;
    esac
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearboot-gpu.XXXXXX")
mkdir -p "$WORK/esp/EFI/BOOT"
cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
cp "$OVMF_VARS" "$WORK/vars.fd"
SCREENSHOT=$WORK/screen.ppm
: >"$LOG"

echo "==> VirtIO GPU display test: $EFI"
echo "==> log: $LOG"

# VirtIO GPU is the only display adapter, so QEMU's screendump is its scanout.
qemu-system-x86_64 \
    -M q35 -m 2G -cpu Haswell -smp "$SMP" \
    -device virtio-gpu-pci,disable-legacy=on -vga none \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    -drive format=raw,file=fat:rw:"$WORK/esp" \
    -display none \
    -qmp "tcp:127.0.0.1:$GPU_QMP_PORT,server=on,wait=off" \
    -serial "file:$LOG" \
    -no-reboot -no-shutdown \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!
cleanup() {
    kill "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
}
trap 'cleanup; rm -rf "$WORK"' EXIT

# Wait for the display client to finish painting before asking for a dump.
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "PearFBTest: framebuffer service verified" "$LOG" 2>/dev/null; then
        break
    fi
    if grep -q "panic(cpu" "$LOG" 2>/dev/null; then
        echo "FAIL: kernel panicked before the display service came up" >&2
        tail -40 "$LOG" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "PearFBTest: framebuffer service verified" "$LOG"; then
    echo "FAIL: the display service never painted a verified scanout" >&2
    tail -40 "$LOG" >&2
    exit 1
fi
if ! grep -q "PearVirtIOGpu: mode change active 1024x768" "$LOG"; then
    echo "FAIL: the display service did not switch to 1024x768" >&2
    tail -40 "$LOG" >&2
    exit 1
fi

python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" "$GPU_QMP_PORT" "$SCREENSHOT" \
    | tee "$WORK/first-check.txt"
first_lit=$(sed -n 's/.*shows \([0-9]*\) text pixels.*/\1/p' "$WORK/first-check.txt")
if [ -z "$first_lit" ]; then
    echo "FAIL: could not read the text pixel count" >&2
    exit 1
fi

# The shell writes through the BSD console tty, which the same mirror renders.
# Wait for its prompt, then require noticeably more text on the scanout.
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "bash-" "$LOG" 2>/dev/null; then
        break
    fi
    if grep -q "panic(cpu" "$LOG" 2>/dev/null; then
        echo "FAIL: kernel panicked before the shell reached the console" >&2
        tail -40 "$LOG" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "bash-" "$LOG"; then
    echo "FAIL: the shell never reached the console" >&2
    tail -40 "$LOG" >&2
    exit 1
fi
sleep 1
python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
    --min-lit $((first_lit + 300)) "$GPU_QMP_PORT" "$WORK/shell.ppm"

# Drive the actual Mach-O client through Bash after the kernel console is
# visible. This exercises service discovery, selectors, a userspace map,
# mode changes, present, and the guest's visible scanout.
python3 "$ROOT/scripts/qmp-send-command.py" "$GPU_QMP_PORT" \
    /usr/libexec/pearos/pear-framebuffer-test
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "PearFBClientTest: PASS open/query/map/mode/present" "$LOG"; then
        break
    fi
    if grep -q "PearFBClientTest: FAIL" "$LOG"; then
        echo "FAIL: the userspace framebuffer client rejected its IOUserClient path" >&2
        tail -40 "$LOG" >&2
        exit 1
    fi
    if grep -q "panic(cpu" "$LOG"; then
        echo "FAIL: XNU panicked during the userspace framebuffer-client test" >&2
        tail -40 "$LOG" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "PearFBClientTest: PASS open/query/map/mode/present" "$LOG"; then
    echo "FAIL: userspace did not complete the framebuffer-client regression" >&2
    tail -40 "$LOG" >&2
    exit 1
fi
python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --pearfb-marker \
    "$GPU_QMP_PORT" "$WORK/pearfb-client.ppm"
echo "PASS: userspace PearFramebuffer IOUserClient mapped and presented visible pixels"
