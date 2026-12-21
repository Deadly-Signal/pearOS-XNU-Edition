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
    local status=$?
    if [ "$status" -ne 0 ] &&
        [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
        # Preserve the guest's last visible state even when a startup assertion
        # fails before the normal desktop screenshot has been captured.
        mkdir -p "$(dirname "$DESKTOP_SCREENSHOT")" || true
        python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
            "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-failure.ppm")" \
            >/dev/null 2>&1 || true
    fi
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
check_desktop_failure() {
    [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ] || return 0
    # UART titles can contain NUL bytes. Match text even in those logs and
    # stop before accepting a stale success marker from a previous process.
    local failure
    if failure=$(grep -aEm1 'FrameworkRuntimeTest: FAIL|AutomatorFrameworkTest: FAIL|MapKitFrameworkTest: FAIL|open: CRASH|open: exception while drawing|open: cannot create the window|PD-UNRECOGNIZED|unrecognized selector|EXC_CORPSE_NOTIFY|panic\(cpu|libc\+\+abi: terminating|appkit-ls: (LaunchServices client unavailable|launchservicesd check-in failed|reopen exception)|dock-client: .*failed|dock: bounce of .*application up after -1\.00 s|dyld:.*Symbol not found|launchd: the job org\.pearos\.(ActivityMonitor|Calculator|Console|Dock|Finder|ScriptEditor|Terminal|TextEdit) exited' "$LOG"); then
        echo "FAIL: desktop during $1: $failure" >&2
        tail -60 "$LOG" >&2
        exit 1
    fi
}
wait_for_dock_running() {
    local app_name=$1 app_path=$2
    for _ in $(seq 1 100); do
        check_desktop_failure "waiting for $app_name Dock running state"
        if awk -v tile="dock: tile path=$app_path" \
            'index($0, tile) && index($0, "running=1") { running=1 } END { exit !running }' \
            "$LOG"; then
            return 0
        fi
        sleep 0.1
    done
    echo "FAIL: Dock did not mark $app_name as running after LaunchServices check-in" >&2
    tail -100 "$LOG" >&2
    return 1
}
run_display_client_smokes() {
    # Run the direct and AppKit client pixel checks before opening multiple
    # application windows; a later foreground app can cover the fixed
    # WindowServer smoke-test sample point.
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
        check_desktop_failure "WindowServer presentation"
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
        check_desktop_failure "WindowServer input"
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
            check_desktop_failure "AppKit startup"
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
        for marker in \
            "AppKitSmokeTest: PASS TextKit" \
            "AppKitSmokeTest: PASS CoreGraphics display-mode="; do
            for _ in $(seq 1 $((TIMEOUT * 10))); do
                check_desktop_failure "AppKit framework behavior"
                if grep -Fq "$marker" "$LOG"; then
                    break
                fi
                sleep 0.1
            done
            if ! grep -Fq "$marker" "$LOG"; then
                echo "FAIL: AppKit framework behavior was not verified: $marker" >&2
                tail -100 "$LOG" >&2
                exit 1
            fi
        done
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
}
if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        check_desktop_failure startup
        if grep -q "dock: window id" "$LOG" &&
            grep -q "dock: wallpaper loaded" "$LOG" &&
            grep -q "dock: tile path=/Applications/Terminal.app center=" "$LOG" &&
            grep -q "dock: icon /System/Library/CoreServices/Finder.app applied" "$LOG" &&
            grep -q "dock: icon /Applications/Terminal.app applied" "$LOG" &&
            grep -q "finder: desktop ready" "$LOG" &&
            grep -q "appkit-ls: checked in Finder (" "$LOG" &&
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
    if ! python3 - "$LOG" <<'PY'
import re
import sys

lines = open(sys.argv[1], errors="replace").read().splitlines()
centres = {}
for line in lines:
    match = re.search(r"dock: tile path=(.*?) center=(\d+),(\d+)", line)
    if match:
        centres[match.group(1)] = (int(match.group(2)), int(match.group(3)))
occupied_apps = [
    "/System/Library/CoreServices/Finder.app",
    "/Applications/Terminal.app",
    "/Applications/pearOS/calculator/Calculator.app",
    "/Applications/pearOS/textedit/TextEdit.app",
    "/Applications/pearOS/activitymonitor/Activity Monitor.app",
    "/Applications/pearOS/console/Console.app",
    "/Applications/pearOS/scripteditor/Script Editor.app",
]
missing = [path for path, (x, y) in centres.items()
           if path and path not in occupied_apps]
if missing:
    raise SystemExit("Dock contains unexpected running app tile(s): " + ", ".join(missing))
PY
    then
        echo "FAIL: Dock lists an unexpected running application tile" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    python3 - "$LOG" >"$WORK/dock-icons.txt" <<'PY'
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
apps = (
    ("calculator", "/Applications/pearOS/calculator/Calculator.app", "orange"),
    ("textedit", "/Applications/pearOS/textedit/TextEdit.app", "light"),
    ("activity", "/Applications/pearOS/activitymonitor/Activity Monitor.app", "activity"),
    ("console", "/Applications/pearOS/console/Console.app", "console"),
    ("script", "/Applications/pearOS/scripteditor/Script Editor.app", "orange"),
)
print(*finder, *terminal, size)
for name, path, kind in apps:
    centre = centres.get(path)
    if not centre:
        raise SystemExit(f"Dock did not report tile geometry for {name}: {path}")
    print(name, centre[0], centre[1], size, kind)
PY
    { read -r finder_x finder_y terminal_x terminal_y icon_size; } <"$WORK/dock-icons.txt"
    mapfile -t icon_lines < <(tail -n +2 "$WORK/dock-icons.txt")
    icon_args=()
    for line in "${icon_lines[@]}"; do
        read -r icon_name icon_x icon_y icon_s icon_kind <<<"$line"
        icon_args+=(--desktop-icon "$icon_name" "$icon_x" "$icon_y" "$icon_s" "$icon_kind")
    done
    mkdir -p "$(dirname "$DESKTOP_SCREENSHOT")"
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
        --desktop-wallpaper --desktop-icons "$finder_x" "$finder_y" \
        "$terminal_x" "$terminal_y" "$icon_size" \
        "${icon_args[@]}" \
        "$GPU_QMP_PORT" "$(realpath -m "$DESKTOP_SCREENSHOT")"
    echo "PASS: Dock default pinned apps render their bundled icons"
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
if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" = 1 ]; then
    # Do not resize the live desktop underneath applications. The separate
    # non-desktop QEMU test still exercises alternate-mode switching.
    serial_command '/usr/libexec/pearos/pear-framebuffer-test --same-mode-only'
else
    serial_command /usr/libexec/pearos/pear-framebuffer-test
fi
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
    # These absolute paths are inside the guest; host-side -x checks would
    # accidentally inspect this machine instead of the ISO root image.
    serial_command '/usr/libexec/pearos/automator-framework-test && /usr/libexec/pearos/mapkit-framework-test || printf "FrameworkRuntimeTest: %s\n" FAIL'
    for _ in $(seq 1 300); do
        check_desktop_failure "Automator and MapKit runtime tests"
        if grep -aFq 'AutomatorFrameworkTest: PASS' "$LOG" &&
            grep -aFq 'MapKitFrameworkTest: PASS' "$LOG"; then
            break
        fi
        sleep 0.1
    done
    if ! grep -aFq 'AutomatorFrameworkTest: PASS' "$LOG" ||
        ! grep -aFq 'MapKitFrameworkTest: PASS' "$LOG"; then
        echo "FAIL: the staged Automator/MapKit framework regressions did not pass" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    echo "PASS: staged Automator and MapKit framework runtime tests"

    run_display_client_smokes

    # Menu-bar regression: only one dropdown may be open at a time, and
    # clicking another title switches to it instead of stacking popups.
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
        "$GPU_QMP_PORT" "$WORK/menubar-before-popup.ppm" >/dev/null
    menubar_cells=$(python3 "$ROOT/scripts/check-desktop-menubar.py" --print-cells \
        "$WORK/menubar-before-popup.ppm")
    file_x=$(printf '%s\n' "$menubar_cells" | awk '$1 == "cell" && $2 == 2 { print $3 }')
    edit_x=$(printf '%s\n' "$menubar_cells" | awk '$1 == "cell" && $2 == 3 { print $3 }')
    if [ -z "$file_x" ] || [ -z "$edit_x" ]; then
        echo "FAIL: could not locate File/Edit menu-bar cells" >&2
        printf '%s\n' "$menubar_cells" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$file_x" 15 "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
    for _ in $(seq 1 100); do
        check_desktop_failure "opening File"
        if grep -q "open: menu popup open title=File windows=1" "$LOG"; then
            break
        fi
        sleep 0.1
    done
    if ! grep -q "open: menu popup open title=File windows=1" "$LOG"; then
        echo "FAIL: clicking File did not open its menu-bar dropdown" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$edit_x" 15 "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
    for _ in $(seq 1 100); do
        check_desktop_failure "switching to Edit"
        if grep -q "open: menu popup open title=Edit windows=1" "$LOG"; then
            break
        fi
        sleep 0.1
    done
    if ! grep -q "open: menu tracking switch from=File to=Edit" "$LOG" ||
        ! grep -q "open: menu popup open title=Edit windows=1" "$LOG"; then
        echo "FAIL: clicking Edit did not switch the open menu-bar dropdown" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    if grep -q "open: menu popup rejected" "$LOG"; then
        echo "FAIL: a second menu-bar popup was opened while another was active" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    # Clicking the same title again toggles its dropdown closed.
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$edit_x" 15 "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
    for _ in $(seq 1 100); do
        check_desktop_failure "closing Edit"
        if grep -q "open: menu popup close title=Edit windows=0 reason=toggle" "$LOG"; then
            break
        fi
        sleep 0.1
    done
    if ! grep -q "open: menu popup close title=Edit windows=0 reason=toggle" "$LOG"; then
        echo "FAIL: clicking the open menu-bar title did not close its dropdown" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    echo "PASS: menu bar keeps exactly one dropdown open and switches/toggles titles"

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
        check_desktop_failure "launching Terminal"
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
        check_desktop_failure "Terminal input"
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
    terminal_geometry=$(python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
        --desktop-wallpaper --terminal-text --print-terminal-position \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-terminal.ppm")" |
        sed -n 's/^\(terminal\|titlebar\): \([0-9][0-9]*\) \([0-9][0-9]*\)$/\1 \2 \3/p')
    terminal_text_x=$(printf '%s\n' "$terminal_geometry" | awk '$1 == "terminal" { print $2 }')
    terminal_text_y=$(printf '%s\n' "$terminal_geometry" | awk '$1 == "terminal" { print $3 }')
    terminal_title_x=$(printf '%s\n' "$terminal_geometry" | awk '$1 == "titlebar" { print $2 }')
    terminal_title_y=$(printf '%s\n' "$terminal_geometry" | awk '$1 == "titlebar" { print $3 }')
    if [ -z "$terminal_text_x" ] || [ -z "$terminal_title_x" ]; then
        echo "FAIL: could not locate the Terminal prompt and title bar in the scanout" >&2
        exit 1
    fi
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
    # The focused Terminal window must draw the three coloured traffic lights
    # (close red, minimize yellow, zoom green) in its title bar.
    traffic_lights=$(python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
        --desktop-wallpaper --terminal-text --print-terminal-position \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-terminal.ppm")" |
        sed -n 's/^traffic: //p' | tail -1)
    if [ -z "$traffic_lights" ]; then
        echo "FAIL: focused window does not show coloured traffic-light buttons" >&2
        exit 1
    fi
    echo "PASS: focused window shows colored close/minimize/zoom buttons ($traffic_lights)"
    # Drag the located title bar by (160, -80); the prompt text must move with
    # the window rather than staying at its old screen position.
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$terminal_title_x" "$terminal_title_y" \
        "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT" \
        "$((terminal_title_x + 160))" "$((terminal_title_y - 80))"
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper --terminal-text \
        --terminal-at "$((terminal_text_x + 160))" "$((terminal_text_y - 80))" \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-drag.ppm")"
    # Dock draws a running indicator dot under Terminal's tile once the app has
    # checked in with LaunchServices.
    if ! grep -q "appkit-ls: checked in Terminal" "$LOG"; then
        echo "FAIL: Terminal did not check in with LaunchServices" >&2
        tail -80 "$LOG" >&2
        exit 1
    fi
    echo "PASS: Terminal checked in with LaunchServices"
    wait_for_dock_running Terminal /Applications/Terminal.app
    # Compare the dot below the icon against the pre-launch capture. The
    # bottom Dock places it just above the lower edge of the bar.
    python3 - "$DESKTOP_SCREENSHOT" "${DESKTOP_SCREENSHOT%.*}-drag.ppm" \
        "$terminal_x" "$terminal_y" "$icon_size" <<'PY'
import sys
from pathlib import Path

x, y, size = map(int, sys.argv[3:])
def dot(path):
    with Path(path).open("rb") as image:
        assert image.readline().strip() == b"P6"
        width, height = map(int, image.readline().split())
        assert image.readline().strip() == b"255"
        pixels = image.read()
    return sum(min(pixels[i:i+3]) > 190
               for row in range(y + size // 2, height)
               for i in range(3 * (row * width + x - 2), 3 * (row * width + x + 3), 3))

before, after = map(dot, sys.argv[1:3])
if after - before < 6:
    raise SystemExit(f"Terminal running indicator missing: {before} -> {after} bright pixels")
print(f"PASS: Terminal running indicator appeared ({before} -> {after} bright pixels)")
PY

    # Minimize through the title bar, verify the window tile, then click
    # the pinned application as in the original duplicate-launch report.
    terminal_controls=$(python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" \
        --desktop-wallpaper --terminal-text --print-terminal-position \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-terminal-controls.ppm")" |
        sed -n 's/^traffic: //p' | tail -1)
    read -r _ _ minimize_x minimize_y _ _ <<<"$terminal_controls"
    if [ -z "$minimize_x" ] || [ -z "$minimize_y" ]; then
        echo "FAIL: could not locate Terminal's focused minimize control" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$minimize_x" "$minimize_y" "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        check_desktop_failure "minimizing Terminal"
        if grep -aFq ' of /Applications/Terminal.app frame ' "$LOG" &&
            grep -aFq 'dock: minimized tile "' "$LOG"; then
            break
        fi
        sleep 0.1
    done
    if ! grep -aFq ' of /Applications/Terminal.app frame ' "$LOG"; then
        echo "FAIL: Dock did not associate the minimized window with Terminal" >&2
        tail -40 "$LOG" >&2
        exit 1
    fi
    minimized_center=$(python3 - "$LOG" <<'PY'
import re
import sys

pattern = re.compile(r'dock: minimized tile ".*" at ([0-9.]+),([0-9.]+)')
matches = [pattern.search(line) for line in open(sys.argv[1], errors="replace")]
matches = [match for match in matches if match]
if not matches:
    raise SystemExit("Dock did not lay out a minimized Terminal tile")
print(*(round(float(value)) for value in matches[-1].groups()))
PY
    ) || {
        echo "FAIL: Terminal did not appear as a minimized Dock tile" >&2
        tail -100 "$LOG" >&2
        exit 1
    }
    read -r minimized_x minimized_y <<<"$minimized_center"
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
        --desktop-icon minimized "$minimized_x" "$minimized_y" "$icon_size" green \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-minimized.ppm")"
    # Adding the minimized tile shifts the pinned icons. Use the live layout.
    pinned=$(grep -aoE 'tile path=/Applications/Terminal\.app center=[0-9]+,[0-9]+ running=1' "$LOG" |
        tail -1 | cut -d= -f3 | cut -d' ' -f1)
    IFS=, read -r pinned_x pinned_y <<<"$pinned"
    python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
        "$pinned_x" "$pinned_y" "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
    for _ in $(seq 1 $((TIMEOUT * 10))); do
        check_desktop_failure "restoring Terminal"
        if grep -aFq "dock-client: SelectWindow " "$LOG"; then
            break
        fi
        sleep 0.1
    done
    if ! grep -aFq "dock-client: SelectWindow " "$LOG"; then
        echo "FAIL: clicking the minimized Terminal tile did not request window restoration" >&2
        tail -100 "$LOG" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper --terminal-text \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-terminal-restored.ppm")"
    if [ "$(grep -ac 'terminal: phase main entered' "$LOG")" -ne 1 ]; then
        echo "FAIL: clicking pinned Terminal started another process" >&2
        exit 1
    fi
    echo "PASS: pinned Terminal restored the minimized window without another launch"

    # Exercise the previously crashing Calculator and reactivate Finder through
    # their actual pinned Dock tiles. LaunchServices check-in proves Calculator
    # reached AppKit; the selector/crash checks below catch the old failures.
    for app_path in \
        /System/Library/CoreServices/Finder.app \
        /Applications/pearOS/calculator/Calculator.app; do
        app_label=${app_path##*/}
        if [ "$app_label" = Calculator.app ]; then
            app_name=Calculator
        else
            app_name=Finder
        fi
        app_center=$(python3 - "$LOG" "$app_path" <<'PY'
import re
import sys

path = re.escape(sys.argv[2])
pattern = re.compile(r"dock: tile path=" + path + r" center=(\d+),(\d+)")
matches = [pattern.search(line) for line in open(sys.argv[1], errors="replace")]
matches = [match for match in matches if match]
if not matches:
    raise SystemExit(f"Dock did not report tile geometry for {sys.argv[2]}")
print(*matches[-1].groups())
PY
        ) || exit 1
        read -r app_x app_y <<<"$app_center"
        python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
            "$app_x" "$app_y" "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
        for _ in $(seq 1 $((TIMEOUT * 10))); do
            check_desktop_failure "opening $app_name"
            if grep -aFq "dock: open tile $app_path" "$LOG" &&
                { { [ "$app_name" = Finder ] && grep -aFq "finder: browser ready visible=1" "$LOG"; } ||
                  { [ "$app_name" = Calculator ] && grep -aFq "appkit-ls: checked in Calculator" "$LOG"; }; }; then
                break
            fi
            sleep 0.1
        done
        if ! grep -Fq "dock: open tile $app_path" "$LOG"; then
            echo "FAIL: clicking the $app_name tile did not reach Dock's open action" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        if [ "$app_name" = Calculator ] &&
            ! grep -q "appkit-ls: checked in Calculator" "$LOG"; then
            echo "FAIL: the Calculator Dock tile did not launch/check in with AppKit" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        wait_for_dock_running "$app_name" "$app_path"
        if [ "$app_name" = Finder ]; then
            # Drive the upstream Finder command interface in the same browser.
            # Wait for its history dump, not the shell echo of the request.
            serial_command 'touch /tmp/finder-debug'
            for folder in /Applications /Applications/pearOS; do
                serial_command "rm -f /tmp/finder-nav.txt; printf 'goto $folder\\nnav\\n' > /tmp/finder-do"
                serial_command 'until test -s /tmp/finder-nav.txt; do sleep 1; done; cat /tmp/finder-nav.txt'
                serial_command "printf 'layers\\n' > /tmp/finder-do"
                expected=fc:Recents
                if [ "$folder" = /Applications/pearOS ]; then expected=/Applications; fi
                for _ in $(seq 1 200); do
                    check_desktop_failure "Finder navigation to $folder"
                    if grep -aEq "back .*${expected}.*forward .*subitems" "$LOG"; then break; fi
                    sleep 0.1
                done
                check_desktop_failure "Finder navigation to $folder"
                if ! grep -aFq 'layers: contentView' "$LOG"; then
                    echo "FAIL: Finder did not expose the populated view hierarchy" >&2
                    tail -60 "$LOG" >&2
                    exit 1
                fi
                if ! python3 - "$LOG" "$folder" <<'PY'
import re
import sys

path = re.escape(sys.argv[2])
pattern = re.compile(
    r"folder draw: " + path +
    r" entries=[1-9][0-9]* frame=\{\{[^}]+\}, \{([0-9.]+), ([0-9.]+)\}\}")
for line in open(sys.argv[1], errors="replace"):
    match = pattern.search(line)
    if match and all(float(size) > 0 for size in match.groups()):
        break
else:
    raise SystemExit(f"Finder's populated view has no drawable frame for {sys.argv[2]}")
PY
                then
                    echo "FAIL: Finder's populated folder view still has a zero-sized frame" >&2
                    tail -80 "$LOG" >&2
                    exit 1
                fi
                if ! grep -aEq "folder contents: $folder entries=[1-9][0-9]*" "$LOG"; then
                    echo "FAIL: Finder did not enumerate entries in $folder" >&2
                    tail -80 "$LOG" >&2
                    exit 1
                fi
                python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
                    "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-finder-${folder##*/}.ppm")"
            done
            python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
                "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-finder.ppm")"
        fi
    done
    if ! grep -aFq "finder: browser ready visible=1" "$LOG"; then
        echo "FAIL: Finder did not present a file browser after the Dock click" >&2
        tail -60 "$LOG" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper --calculator \
        "$GPU_QMP_PORT" "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-calculator.ppm")"
    check_desktop_failure "Calculator launch and Finder activation"
    echo "PASS: Calculator launched and Finder reactivated without selector errors or crashes"

    # Launch the other four bundled applications from their pinned Dock tiles.
    # Their LaunchServices check-in, Dock running state, and crash-free window
    # setup cover application startup rather than just the build inventory.
    # Console also has a ready marker after its window is ordered because its
    # LaunchServices check-in can precede visible-window setup by several seconds.
    for app_spec in \
        "TextEdit|/Applications/pearOS/textedit/TextEdit.app" \
        "Activity Monitor|/Applications/pearOS/activitymonitor/Activity Monitor.app" \
        "Console|/Applications/pearOS/console/Console.app" \
        "Script Editor|/Applications/pearOS/scripteditor/Script Editor.app"; do
        IFS='|' read -r app_name app_path <<<"$app_spec"
        app_key=$(printf '%s' "$app_name" | tr '[:upper:] ' '[:lower:]-')
        # Move off the previous Dock icon before reading the next live layout;
        # otherwise Dock magnification can shift neighboring tile centers.
        python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
            8 100 "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
        app_center=$(python3 - "$LOG" "$app_path" <<'PY'
import re
import sys

path = re.escape(sys.argv[2])
pattern = re.compile(r"dock: tile path=" + path + r" center=(\d+),(\d+)")
matches = [pattern.search(line) for line in open(sys.argv[1], errors="replace")]
matches = [match for match in matches if match]
if not matches:
    raise SystemExit(f"Dock did not report tile geometry for {sys.argv[2]}")
print(*matches[-1].groups())
PY
        ) || {
            echo "FAIL: Dock has no tile geometry for $app_name" >&2
            exit 1
        }
        read -r app_x app_y <<<"$app_center"
        python3 "$ROOT/scripts/qmp-send-pointer.py" "$GPU_QMP_PORT" \
            "$app_x" "$app_y" "$DESKTOP_WIDTH" "$DESKTOP_HEIGHT"
        for _ in $(seq 1 $((TIMEOUT * 10))); do
            check_desktop_failure "launching $app_name"
            if grep -aFq "dock: open tile $app_path" "$LOG" &&
                grep -aFq "appkit-ls: checked in $app_name (" "$LOG"; then
                break
            fi
            sleep 0.1
        done
        if ! grep -aFq "dock: open tile $app_path" "$LOG"; then
            echo "FAIL: clicking the $app_name Dock tile did not request launch" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        if ! grep -aFq "appkit-ls: checked in $app_name (" "$LOG"; then
            echo "FAIL: $app_name did not check in with AppKit/LaunchServices" >&2
            tail -100 "$LOG" >&2
            exit 1
        fi
        wait_for_dock_running "$app_name" "$app_path"
        if [ "$app_name" = Console ]; then
            for _ in $(seq 1 $((TIMEOUT * 10))); do
                check_desktop_failure "waiting for the Console window"
                if grep -aFq "console: window ready visible=1" "$LOG"; then
                    break
                fi
                sleep 0.1
            done
            if ! grep -aFq "console: window ready visible=1" "$LOG"; then
                echo "FAIL: Console did not order a visible window after LaunchServices check-in" >&2
                tail -100 "$LOG" >&2
                exit 1
            fi
        fi
        python3 "$ROOT/scripts/check-virtio-gpu-scanout.py" --desktop-wallpaper \
            "$GPU_QMP_PORT" \
            "$(realpath -m "${DESKTOP_SCREENSHOT%.*}-${app_key}.ppm")"
        check_desktop_failure "capturing $app_name"
        if [ "$app_name" = Console ]; then
            echo "PASS: Console launched from Dock, checked in, marked running, and ordered a visible window"
        else
            echo "PASS: $app_name launched from Dock, checked in, and is marked running"
        fi
    done
fi

if [ "${PEAROS_DESKTOP_QEMU_TEST:-0}" != 1 ]; then
    run_display_client_smokes
fi
