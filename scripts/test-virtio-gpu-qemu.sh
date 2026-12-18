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
#   PEAROS_ISO                optional bootable ISO (preferred for CI regressions)
#   PEARBOOT_GPU_LOG          serial log (default: $TMPDIR/pearboot-gpu.$$.log)
#   GPU_QMP_PORT              QMP TCP port (default: a free ephemeral port)
#   PEAROS_QEMU_UUID          optional SMBIOS UUID; default tests blank firmware
#   PEAROS_APPKIT_QEMU_TEST   require and run the staged AppKit GUI regression
#   PEAROS_DESKTOP_QEMU_TEST  require Dock, Finder, wallpaper and Terminal input
#   PEAROS_DESKTOP_EXPECT_TOPBAR require and check the upstream menu bar (default: 1)
#   PEAROS_DESKTOP_SCREENSHOT preserve the final desktop screenshot (default: build/test-artifacts/desktop-qemu.ppm)
#   PEARBOOT_GPU_KEEP_WORK    retain QEMU screenshots and diagnostics (default: 0)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
DESKTOP_SCREENSHOT=${PEAROS_DESKTOP_SCREENSHOT:-$ROOT/build/test-artifacts/desktop-qemu.ppm}
DESKTOP_EXPECT_TOPBAR=${PEAROS_DESKTOP_EXPECT_TOPBAR:-1}
TIMEOUT=200
SMP=2
UUID_ARGS=()
if [ -n "${PEAROS_QEMU_UUID:-}" ]; then
    UUID_ARGS=(-uuid "$PEAROS_QEMU_UUID" -smbios "type=1,uuid=$PEAROS_QEMU_UUID")
fi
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

if [ -z "${PEAROS_ISO:-}" ] && [ ! -f "$EFI" ]; then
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
BOOT_MEDIA=(-drive "format=raw,file=fat:rw:$WORK/esp")
if [ -n "${PEAROS_ISO:-}" ]; then
    if [ ! -f "$PEAROS_ISO" ]; then
        echo "test-virtio-gpu-qemu.sh: ISO not found: $PEAROS_ISO" >&2
        exit 1
    fi
    BOOT_MEDIA=(-cdrom "$PEAROS_ISO")
else
    cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
fi
cp "$OVMF_VARS" "$WORK/vars.fd"
SCREENSHOT=$WORK/screen.ppm
: >"$LOG"

# Keep the UART independent from QMP keyboard events. Only the latter should
# reach focused applications after WindowServer takes keyboard ownership.
mkfifo "$WORK/uart"
exec {uart}<>"$WORK/uart"
serial_command() {
    printf '%s\r' "$1" >&"$uart"
}

echo "==> VirtIO GPU display test: ${PEAROS_ISO:-$EFI}"
echo "==> log: $LOG"
echo "==> QEMU guest-error log: $LOG.qemu-debug.log"

# VirtIO GPU is the only display adapter, so QEMU's screendump is its scanout.
qemu-system-x86_64 \
    -M q35 -m 2G -cpu Haswell -smp "$SMP" \
    "${UUID_ARGS[@]}" \
    -device virtio-gpu-pci,disable-legacy=on -device virtio-tablet-pci -vga none \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    "${BOOT_MEDIA[@]}" \
    -display none \
    -qmp "tcp:127.0.0.1:$GPU_QMP_PORT,server=on,wait=off" \
    -monitor none -serial stdio \
    -d guest_errors -D "$WORK/qemu-debug.log" \
    -no-reboot -no-shutdown \
    <&"$uart" >"$LOG" 2>"$WORK/qemu.out" &
QPID=$!
cleanup() {
    kill "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
    # Keep QEMU's guest/device errors beside the serial log for failed CI runs.
    if [ -s "$WORK/qemu-debug.log" ]; then
        cp "$WORK/qemu-debug.log" "$LOG.qemu-debug.log" || true
    fi
}
trap 'cleanup; if [ "${PEARBOOT_GPU_KEEP_WORK:-0}" = 1 ]; then echo "==> retained QEMU artifacts: $WORK"; else rm -rf "$WORK"; fi' EXIT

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
    if [ -s "$WORK/qemu-debug.log" ]; then
        echo "--- QEMU guest/device diagnostics ---" >&2
        tail -40 "$WORK/qemu-debug.log" >&2
    fi
    exit 1
fi
if ! grep -q "PearVirtIOGpu: mode change active 1024x768" "$LOG"; then
    echo "FAIL: the display service did not switch to 1024x768" >&2
    tail -40 "$LOG" >&2
    exit 1
fi

DESKTOP_WIDTH=
DESKTOP_HEIGHT=
if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        if grep -q "dock: window id" "$LOG" &&
            grep -q "dock: wallpaper loaded" "$LOG" &&
            grep -q "dock: tile path=/Applications/Terminal.app center=" "$LOG" &&
            grep -q "dock: icon /System/Library/CoreServices/Finder.app applied" "$LOG" &&
            grep -q "dock: icon /Applications/Terminal.app applied" "$LOG" &&
            grep -q "finder: desktop ready" "$LOG" &&
            grep -q "PearVirtIOGpu: compositor acquired scanout" "$LOG" &&
            grep -q "launchd: check_in2 com.apple.cfprefsd.daemon" "$LOG" &&
            grep -q "launchd: check_in2 com.apple.cfprefsd.agent" "$LOG" &&
            grep -q "cfprefsd: agent check-in notification finished, status 0" "$LOG" &&
            grep -q "PearPlatformExpert: published firmware platform UUID" "$LOG"; then
            if [ "$DESKTOP_EXPECT_TOPBAR" != 1 ] ||
                grep -q "topbar: status clock ordered" "$LOG"; then
                break
            fi
        fi
        if grep -q "PearPlatformExpert: firmware platform UUID unavailable" "$LOG"; then
            echo "FAIL: no platform UUID for by-host preferences" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        if grep -q "SMBIOS system UUID unavailable" "$LOG" &&
            ! grep -Eq "pearboot: (saved|restored) platform UUID (in|from) NVRAM" "$LOG"; then
            echo "FAIL: pearBoot did not retain a generated platform UUID in firmware NVRAM" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        if grep -Eq 'launchd: the job org\.pearos\.(Dock|Finder) exited|dyld:.*Symbol not found|unrecognized selector sent to instance' "$LOG"; then
            echo "FAIL: the upstream Dock/Finder desktop session failed to start" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        sleep 0.1
    done
    if ! grep -q "launchd: check_in2 com.apple.cfprefsd.daemon" "$LOG"; then
        echo "FAIL: cfprefsd did not check in its preferences service" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    if ! grep -q "launchd: check_in2 com.apple.cfprefsd.agent" "$LOG"; then
        echo "FAIL: the root CFPreferences agent did not check in; Dock/Finder preference reads can block" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    if ! grep -q "cfprefsd: agent check-in notification finished, status 0" "$LOG"; then
        echo "FAIL: cfprefsd could not notify agents after startup" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    if ! grep -q "dock: window id" "$LOG" ||
        ! grep -q "dock: wallpaper loaded" "$LOG" ||
        ! grep -q "dock: tile path=/Applications/Terminal.app center=" "$LOG" ||
        ! grep -q "PearVirtIOGpu: compositor acquired scanout" "$LOG" ||
        ! grep -q "finder: desktop ready" "$LOG"; then
        echo "FAIL: desktop jobs started but did not reach Dock wallpaper and Finder desktop-ready markers" >&2
        echo "      A serial shell prompt or launchd 'started' line is not desktop readiness." >&2
        echo "      Inspect the last Dock, Finder, WindowServer, and cfprefsd markers below." >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    if [ "$DESKTOP_EXPECT_TOPBAR" = 1 ] &&
        ! grep -q "topbar: status clock ordered" "$LOG"; then
        echo "FAIL: launchd did not bring up the menu bar" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    desktop_size=$(sed -n \
        's/.*PearVirtIOGpu: mode change active \([0-9][0-9]*\)x\([0-9][0-9]*\).*/\1 \2/p' \
        "$LOG" | tail -1)
    read -r DESKTOP_WIDTH DESKTOP_HEIGHT <<<"$desktop_size"
    if [ -z "$DESKTOP_WIDTH" ] || [ -z "$DESKTOP_HEIGHT" ]; then
        echo "FAIL: the Dock test could not determine the active display mode" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    if [ "$DESKTOP_WIDTH" -ne 1024 ] || [ "$DESKTOP_HEIGHT" -ne 768 ]; then
        echo "FAIL: expected a 1024x768 desktop, got ${DESKTOP_WIDTH}x${DESKTOP_HEIGHT}" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    desktop_icon_layout=$(python3 - "$LOG" <<'PY'
import re
import sys

lines = open(sys.argv[1], errors="replace").read().splitlines()
centres = {}
for line in lines:
    match = re.search(r"dock: tile path=(.*?) center=(\d+),(\d+)", line)
    if match:
        centres[match.group(1)] = (int(match.group(2)), int(match.group(3)))
size = None
for line in lines:
    match = re.search(r"dock: window id \d+, \d+ tiles, tilesize (\d+)", line)
    if match:
        size = int(match.group(1))
finder = centres.get("/System/Library/CoreServices/Finder.app")
terminal = centres.get("/Applications/Terminal.app")
if not finder or not terminal or not size:
    raise SystemExit("Dock did not report Finder/Terminal icon geometry")
print(*finder, *terminal, size)
PY
    )
    read -r finder_x finder_y terminal_x terminal_y icon_size <<<"$desktop_icon_layout"
    mkdir -p "$(dirname "$DESKTOP_SCREENSHOT")"
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
        --desktop-wallpaper --desktop-icons "$finder_x" "$finder_y" \
        "$terminal_x" "$terminal_y" "$icon_size" \
        "$GPU_QMP_PORT" "$(realpath -m "$DESKTOP_SCREENSHOT")"
    if [ "$DESKTOP_EXPECT_TOPBAR" = 1 ]; then
        python3 "$ROOT/scripts/check-desktop-menubar.py" "$DESKTOP_SCREENSHOT"
    fi
    echo "==> desktop screenshot: $DESKTOP_SCREENSHOT"
    echo "PASS: upstream Dock/Finder started and loaded the bundled wallpaper"
else
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" "$GPU_QMP_PORT" "$SCREENSHOT" \
        | tee "$WORK/first-check.txt"
fi
# The shell writes through the BSD console tty, which the same mirror renders.
# Its prompt is asserted on the serial console below; the scanout check only
# requires that the independently mirrored console remains visible. Bright
# pixel counts are not monotonic because boot-log lines scroll off-screen.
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
if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
    echo "PASS: Darwin shell reached its prompt under the desktop session"
else
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
        "$GPU_QMP_PORT" "$WORK/shell.ppm"
fi

# Drive the actual Mach-O client through Bash after the kernel console is
# visible. This exercises service discovery, selectors, a userspace map,
# mode changes, present, and the guest's visible scanout.
serial_command /usr/libexec/pearos/pear-framebuffer-test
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
if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
    echo "PASS: userspace PearFramebuffer IOUserClient mapped and presented while the desktop stayed visible"
else
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --pearfb-marker \
        "$GPU_QMP_PORT" "$WORK/pearfb-client.ppm"
    echo "PASS: userspace PearFramebuffer IOUserClient mapped and presented visible pixels"
fi

if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
    # Use the tile's real laid-out centre rather than assuming a Dock position.
    terminal_center=$(python3 - "$LOG" <<'PY'
import re
import sys

pattern = re.compile(
    r"dock: tile path=/Applications/Terminal\.app center=(\d+),(\d+)")
matches = [pattern.search(line) for line in open(sys.argv[1], errors="replace")]
matches = [match for match in matches if match]
if not matches:
    raise SystemExit("Dock did not report the Terminal tile centre")
print(*matches[-1].groups())
PY
    )
    read -r terminal_x terminal_y <<<"$terminal_center"
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$terminal_x" "$terminal_y" \
        "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        if grep -q "dock: mouse down .*tile /Applications/Terminal.app" "$LOG" &&
            grep -q "terminal: ready window=" "$LOG"; then
            break
        fi
        if grep -Eiq 'launchd: the job org\.pearos\.(Dock|Finder|Terminal) exited|unrecognized selector|dyld.*symbol not found|EXC_CORPSE_NOTIFY' "$LOG"; then
            echo "FAIL: Dock pointer input caused an application startup failure" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        sleep 0.1
    done
    if ! grep -q "dock: mouse down .*tile /Applications/Terminal.app" "$LOG" ||
        ! grep -q "dock: open tile /Applications/Terminal.app" "$LOG" ||
        ! grep -q "terminal: ready window=" "$LOG"; then
        python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
            "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-terminal-start-failure.ppm")" \
            >&2 || true
        echo "FAIL: a real Dock click did not launch the standalone Terminal app" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/qmp-send-command.py" "$GPU_QMP_PORT" \
        "echo hhhhhhhh"
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        if grep -q "terminal: PTY responded after keyboard input" "$LOG"; then
            break
        fi
        if grep -Eiq 'unrecognized selector|terminal: forkpty:|EXC_CORPSE_NOTIFY|panic\(cpu|job org\.pearos\.Terminal exited' "$LOG"; then
            tail -60 "$LOG" >&2
            exit 1
        fi
        sleep 0.1
    done
    # Preserve the window even when the PTY stops responding.
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper --terminal-text \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-terminal.ppm")"
    if ! grep -q "terminal: first key delivered to PTY" "$LOG" ||
        ! grep -q "terminal: PTY responded after keyboard input" "$LOG"; then
        echo "FAIL: standalone Terminal did not accept keyboard input through its PTY" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    if grep -q 'hhhhhhhh' "$LOG"; then
        echo "FAIL: Terminal keyboard input leaked to the serial console" >&2
        exit 1
    fi
    echo "PASS: Terminal accepted keyboard input without leaking it to the console"
    # The 1024x768 fixture places Terminal's title bar just above its text.
    # Verify the rendered text moved with the grab, not just the pointer.
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        320 304 "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT" 480 224
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper --terminal-text \
        --terminal-offset 160 -80 "$GPU_QMP_PORT" \
        "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-drag.ppm")"
fi

# WindowServer is a launchd job in Darwin userland images. Its client creates an
# opaque, known-color window and leaves it open for the scanout assertion below.
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "backend kms, listening on /tmp/wsd-0.sock" "$LOG" &&
        grep -q "WindowServer: connected to PearHID" "$LOG"; then
        break
    fi
    if grep -q "WindowServer:.*FAIL\\|WindowServer: cannot open KMS" "$LOG"; then
        echo "FAIL: the PearFramebuffer-backed WindowServer did not start" >&2
        tail -60 "$LOG" >&2
        exit 1
    fi
    if grep -q "panic(cpu" "$LOG"; then
        echo "FAIL: XNU panicked while starting WindowServer" >&2
        tail -60 "$LOG" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "backend kms, listening on /tmp/wsd-0.sock" "$LOG" ||
    ! grep -q "WindowServer: connected to PearHID" "$LOG"; then
    echo "FAIL: the launchd WindowServer/PearHID clients never became ready" >&2
    tail -60 "$LOG" >&2
    exit 1
fi
serial_command "/usr/libexec/pearos/windowserver-smoke &"
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "WindowServerSmokeTest: PASS SkyLight client API" "$LOG" &&
        grep -q "WindowServerSmokeTest: PASS visible swatch" "$LOG"; then
        break
    fi
    if grep -q "WindowServerSmokeTest: FAIL" "$LOG"; then
        echo "FAIL: the Darwin client could not create/present a WindowServer window" >&2
        tail -60 "$LOG" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "WindowServerSmokeTest: PASS SkyLight client API" "$LOG" ||
    ! grep -q "WindowServerSmokeTest: PASS visible swatch" "$LOG"; then
    echo "FAIL: the WindowServer client never reported a presented window" >&2
    tail -60 "$LOG" >&2
    exit 1
fi
sleep 1
python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --window-swatch \
    "$GPU_QMP_PORT" "$WORK/windowserver.ppm"
echo "PASS: WindowServer composed a Darwin client window onto PearFramebuffer"
python3 "$ROOT/scripts/qmp-send-command.py" "$GPU_QMP_PORT" x
for _ in $(seq 1 $((TIMEOUT * 10))); do
    if grep -q "WindowServerSmokeTest: PASS HID key input" "$LOG"; then
        break
    fi
    if grep -q "WindowServerSmokeTest: FAIL" "$LOG"; then
        echo "FAIL: the real QEMU key event did not reach the WindowServer client" >&2
        tail -60 "$LOG" >&2
        exit 1
    fi
    sleep 0.1
done
if ! grep -q "WindowServerSmokeTest: PASS HID key input" "$LOG"; then
    echo "FAIL: the real QEMU key event did not reach the WindowServer client" >&2
    tail -60 "$LOG" >&2
    exit 1
fi
echo "PASS: QEMU keyboard input reached WindowServer through PearHID"

if [ "${PEAROS_APPKIT_QEMU_TEST:-0}" = 1 ]; then
    serial_command "OPEN_DEBUG=1 /usr/libexec/pearos/appkit-smoke &"
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        if grep -q "AppKitSmokeTest: READY visible=1" "$LOG"; then
            break
        fi
        if grep -q "AppKitSmokeTest: FAIL" "$LOG" ||
            grep -Eq 'dyld:.*(Symbol not found|AppKit|CoreGraphics|QuartzCore)' "$LOG"; then
            echo "FAIL: the AppKit GUI application failed during startup" >&2
            tail -80 "$LOG" >&2
            exit 1
        fi
        sleep 0.1
    done
    if ! grep -q "AppKitSmokeTest: READY visible=1" "$LOG"; then
        echo "FAIL: AppKit did not create and show its WindowServer window" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    sleep 1
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --appkit-green --appkit-layer \
        "$GPU_QMP_PORT" "$WORK/appkit-before-key.ppm"

    # The focused view changes its fill after a real QMP keyboard event.
    python3 "$ROOT/scripts/qmp-send-command.py" "$GPU_QMP_PORT" x
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        if grep -q "AppKitSmokeTest: PASS key-code=" "$LOG"; then
            break
        fi
        if grep -q "AppKitSmokeTest: FAIL" "$LOG"; then
            echo "FAIL: AppKit did not deliver the QEMU key event" >&2
            tail -80 "$LOG" >&2
            exit 1
        fi
        sleep 0.1
    done
    if ! grep -q "AppKitSmokeTest: PASS key-code=" "$LOG"; then
        echo "FAIL: AppKit did not receive a key event before its deadline" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    sleep 1
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --appkit-blue --appkit-layer \
        "$GPU_QMP_PORT" "$WORK/appkit-after-key.ppm"
    echo "PASS: AppKit drew a visible window and handled keyboard input"
fi
