#!/usr/bin/env bash
#
# Boot the freestanding arm64 payload on QEMU and check the serial marker.
#
# Usage: run-smoke.sh <hello.elf>
#
# Exit codes: 0 success, 77 skipped (QEMU missing), 1 failure.

set -u

ELF=${1:-}
MARKER="pearOS QEMU smoke OK"
TIMEOUT=${QEMU_TIMEOUT:-15}

if [ -z "$ELF" ] || [ ! -f "$ELF" ]; then
    echo "run-smoke.sh: usage: run-smoke.sh <hello.elf>" >&2
    exit 1
fi

if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
    echo "run-smoke.sh: qemu-system-aarch64 not found; skipping" >&2
    exit 77
fi

out=$(mktemp "${TMPDIR:-/tmp}/pearos-qemu.XXXXXX")
trap 'rm -f "$out"' EXIT

# The payload loops forever on purpose, so poll the serial output and stop
# QEMU as soon as the marker appears. A missing poweroff is expected.
qemu-system-aarch64 \
    -M virt \
    -cpu cortex-a53 \
    -m 128M \
    -display none \
    -monitor none \
    -serial stdio \
    -kernel "$ELF" \
    >"$out" 2>&1 &
qemu_pid=$!

found=0
deadline=$((TIMEOUT * 10))
while [ "$deadline" -gt 0 ]; do
    if grep -q "$MARKER" "$out"; then
        found=1
        break
    fi
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
        break
    fi
    sleep 0.1
    deadline=$((deadline - 1))
done

kill "$qemu_pid" 2>/dev/null || true
wait "$qemu_pid" 2>/dev/null || true

if [ "$found" -eq 1 ]; then
    echo "QEMU smoke test passed: $MARKER"
    exit 0
fi

echo "QEMU smoke test failed; serial output follows:" >&2
sed 's/^/  | /' "$out" >&2
exit 1
