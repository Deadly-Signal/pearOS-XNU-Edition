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
#   6. the shell has a login environment (PATH, HOME, TERM) and comes back
#      after `exit` (launchd runs it as a KeepAlive job);
#   7. the VirtIO block disk mounts, and a guest write survives unmount;
#      BSD en0 resolves ARP and exchanges UDP packets with a host peer;
#   8. with --toybox, the toybox applets work (`ls`, `sed`, `grep`, `uname`),
#      which is what proves a staged from-source artifact carries the toolbox;
#   9. with --services, launchd loaded the job plists and a look-up starts
#      opendirectoryd (the lookuptest diagnostic), which then checks in.
#
# Usage:
#   scripts/test-darwin-shell-qemu.sh [--timeout SECONDS] [--smp COUNT]
#                                    [--toybox] [--services] [--pci-only] [--root-source aml|uefi]
#                                    [--multi-root] [--intx] [--generic-intx] [--aml-fixtures] [--link-fixture] [--apic-link-fixture] [--vtd]
#                                    [--mq] [--link-change] [--virtio-recovery] [--tap]
#
# Environment:
#   PEARBOOT_EFI   loader to boot (default: build/pearboot/pearboot.efi)
#   PEAROS_ISO     optional ISO to boot instead of the temporary EFI FAT disk
#   PEAROS_QEMU_VGA_ONLY=1 omit VirtIO-GPU and exercise VGA's WindowServer fallback
#   PEAROS_QEMU_VMWARE_SVGA=1 use QEMU's VMware SVGA-II device (implies VGA-only)
#   PEAROS_XPC_COPY_QEMU_TEST=1 run the explicitly staged libxpc regression
#   PEARBOOT_DARWIN_LOG  serial log (default: /tmp/pearboot-darwin-shell.log)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=${PEARBOOT_EFI:-$ROOT/build/pearboot/pearboot.efi}
TIMEOUT=200
SMP=2
TOYBOX=0
SERVICES=0
PCI_ONLY=0
MULTI_ROOT=0
INTX=0
VTD=0
GENERIC_INTX=0
AML_FIXTURES=0
LINK_FIXTURE=0
APIC_LINK_FIXTURE=0
MQ=0
LINK_CHANGE=0
VIRTIO_RECOVERY=0
TAP=0
VGA_ONLY=${PEAROS_QEMU_VGA_ONLY:-0}
VMWARE_SVGA=${PEAROS_QEMU_VMWARE_SVGA:-0}
if [ "$VMWARE_SVGA" = 1 ]; then
    VGA_ONLY=1
fi
ROOT_SOURCE=
LOG=${PEARBOOT_DARWIN_LOG:-/tmp/pearboot-darwin-shell.log}
ORIG_ARGS=("$@")

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        --smp) SMP=$2; shift 2 ;;
        --toybox) TOYBOX=1; shift ;;
        --services) SERVICES=1; shift ;;
        --pci-only) PCI_ONLY=1; shift ;;
        --multi-root) MULTI_ROOT=1; shift ;;
        --intx) INTX=1; shift ;;
        --vtd) VTD=1; shift ;;
        --generic-intx) GENERIC_INTX=1; shift ;;
        --aml-fixtures) AML_FIXTURES=1; shift ;;
        --link-fixture) LINK_FIXTURE=1; shift ;;
        --apic-link-fixture) APIC_LINK_FIXTURE=1; shift ;;
        --mq) MQ=1; shift ;;
        --link-change) LINK_CHANGE=1; shift ;;
        --virtio-recovery) VIRTIO_RECOVERY=1; shift ;;
        --tap) TAP=1; shift ;;
        --root-source)
            case "$2" in aml|uefi) ROOT_SOURCE=$2 ;; *) echo "invalid --root-source" >&2; exit 2 ;; esac
            shift 2 ;;
        -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
        *) echo "test-darwin-shell-qemu.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ "$APIC_LINK_FIXTURE" = 1 ] &&
   { [ "$ROOT_SOURCE" != aml ] || [ "$INTX" = 1 ] || [ "$GENERIC_INTX" = 1 ] ||
     [ "$MULTI_ROOT" = 1 ] || [ "$AML_FIXTURES" = 1 ] || [ "$LINK_FIXTURE" = 1 ]; }; then
    echo "--apic-link-fixture requires --root-source aml and cannot be combined with other routing fixtures or --intx" >&2
    exit 2
fi
if [ "$VTD" = 1 ] &&
    { [ ! -c /dev/kvm ] || [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; }; then
    echo "--vtd requires an accessible /dev/kvm; QEMU EIM requires KVM with kernel-irqchip=split" >&2
    exit 2
fi

if [ -z "${PEAROS_ISO:-}" ] && [ ! -f "$EFI" ]; then
    echo "test-darwin-shell-qemu.sh: $EFI missing; run scripts/build-pearboot.sh" >&2
    exit 1
fi
if [ "$TAP" = 1 ] && [ "${PEARBOOT_DARWIN_TAP_NS:-0}" != 1 ]; then
    # A private network namespace gives an unprivileged user CAP_NET_ADMIN,
    # so the QEMU TAP backend can be exercised without host-side privileges.
    exec unshare -Urn -- env PEARBOOT_DARWIN_TAP_NS=1 \
        "$ROOT/scripts/test-darwin-shell-qemu.sh" "${ORIG_ARGS[@]}"
fi
if [ "$TAP" = 1 ]; then
    for tool in ip python3; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "test-darwin-shell-qemu.sh: $tool is required for --tap" >&2
            exit 1
        fi
    done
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

for tool in mkfs.ext2 debugfs rustc; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "test-darwin-shell-qemu.sh: $tool is required" >&2
        exit 1
    fi
done

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/pearboot-darwin.XXXXXX")
QPID=
PEER_PID=
stop_vm() {
    if [ -n "$QPID" ]; then
        kill "$QPID" 2>/dev/null || true
        wait "$QPID" 2>/dev/null || true
        QPID=
    fi
}
cleanup() {
    local status=$?
    if [ "$status" -ne 0 ] && [ -s "$WORK/net-peer.log" ]; then
        tail -12 "$WORK/net-peer.log" >&2
    fi
    if [ "$status" -ne 0 ] && [ -s "$WORK/qemu.out" ]; then
        tail -20 "$WORK/qemu.out" >&2
    fi
    stop_vm
    if [ -n "$PEER_PID" ]; then
        kill "$PEER_PID" 2>/dev/null || true
        wait "$PEER_PID" 2>/dev/null || true
    fi
    if [ "$status" -eq 0 ]; then
        rm -rf "$WORK"
    else
        echo "test-darwin-shell-qemu.sh: preserving failed-run artifacts at $WORK" >&2
    fi
}
trap cleanup EXIT
mkdir -p "$WORK/esp/EFI/BOOT"
BOOT_MEDIA=(-drive "format=raw,file=fat:rw:$WORK/esp")
if [ -n "${PEAROS_ISO:-}" ]; then
    if [ ! -f "$PEAROS_ISO" ]; then
        echo "test-darwin-shell-qemu.sh: ISO not found: $PEAROS_ISO" >&2
        exit 1
    fi
    BOOT_MEDIA=(-cdrom "$PEAROS_ISO")
else
    cp "$EFI" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"
fi
cp "$OVMF_VARS" "$WORK/vars.fd"
SOCKET=$WORK/serial.sock
NET_PORT_FILE=$WORK/net.port
# Keep the RAM disk as root; mount this disposable ext2 disk from the shell.
DISK=$WORK/block.img
mkdir "$WORK/fixture"
printf 'PEAROS_BLOCK_MOUNTED_FILE_OK\n' > "$WORK/fixture/blockmarker"
truncate -s 4M "$DISK"
mkfs.ext2 -q -F -b 1024 -I 128 -O ^resize_inode,^has_journal,^extent,^64bit \
    -d "$WORK/fixture" "$DISK"
PEER_LOG=$WORK/net-peer.log
NETDEV_ARGS=()
if [ "$TAP" = 1 ]; then
    TAP_IF=peartap0
    TAP_QUEUES=1
    [ "$MQ" = 1 ] && TAP_QUEUES=2
    ip link set lo up
    # Let QEMU own the TAP file descriptor so a multiqueue request uses
    # IFF_MULTI_QUEUE. The interface and peer are configured after launch.
    NETDEV_ARGS=(-netdev "tap,id=net0,ifname=$TAP_IF,script=no,downscript=no,queues=$TAP_QUEUES")
else
    PEER=$WORK/virtio-net-peer
    rustc --edition=2021 "$ROOT/scripts/virtio-net-test-peer.rs" -o "$PEER"
    "$PEER" "$NET_PORT_FILE" >"$PEER_LOG" 2>&1 &
    PEER_PID=$!
    # The peer publishes the port after binding; only then can QEMU connect.
    for _ in $(seq 1 100); do
        [ -s "$NET_PORT_FILE" ] && break
        sleep 0.1
    done
    if [ ! -s "$NET_PORT_FILE" ]; then
        echo "test-darwin-shell-qemu.sh: VirtIO packet peer did not publish a port" >&2
        cat "$PEER_LOG" >&2
        exit 1
    fi
    NET_PORT=$(cat "$NET_PORT_FILE")
    NETDEV_ARGS=(-netdev socket,id=net0,connect=127.0.0.1:"$NET_PORT")
fi

# QEMU QMP endpoint used to verify actual VGA console glyphs.
VGA_QMP_PORT=${VGA_QMP_PORT:-5599}
VGA_SCREENSHOT=$WORK/screen.ppm
if [ "$VGA_ONLY" = 1 ]; then
    mkdir -p "$ROOT/build/test-artifacts"
fi
VGA_PRESENT_SCREENSHOT="$ROOT/build/test-artifacts/desktop-qemu-vga-present-$VMWARE_SVGA.ppm"
export ROOT VGA_QMP_PORT VGA_SCREENSHOT VGA_PRESENT_SCREENSHOT

echo "==> Darwin shell test: ${PEAROS_ISO:-$EFI}"
echo "==> OVMF: $OVMF_CODE"
echo "==> log: $LOG"
: >"$LOG"

PCI_EXTRA=()
ACCEL_ARGS=()
CPU_MODEL=Haswell
if [ "$VTD" = 1 ]; then
    ACCEL_ARGS=(-accel kvm,kernel-irqchip=split)
    # Advertise the requested Intel model consistently on AMD-backed KVM
    # hosts; XNU intentionally rejects non-Intel CPU vendors.
    CPU_MODEL=Haswell,+x2apic,vendor=GenuineIntel
    PCI_EXTRA+=(-device intel-iommu,intremap=on,dma-translation=off,eim=on)
fi
echo "==> qemu: q35, 2G, -cpu $CPU_MODEL, -smp $SMP, VirtIO net UDP peer + block + VGA"
VIRTIO_VECTORS=
ROOT_PORT=0x4
if [ "$MULTI_ROOT" = 1 ]; then
    PCI_EXTRA+=(-device pxb-pcie,id=pxb1,bus_nr=64,bus=pcie.0,addr=0x8
        -device pcie-root-port,id=rp2,bus=pxb1,addr=0x1,chassis=2,slot=1
        -device pci-testdev,bus=rp2)
fi
if [ "$INTX" = 1 ]; then
    # Root port slot 6 and block slot 2 share the q35 PIRQ/GSI.
    ROOT_PORT=0x6
    VIRTIO_VECTORS=,vectors=0
fi
NET_VECTORS=$VIRTIO_VECTORS
if [ "$MQ" = 1 ]; then
    if [ "$INTX" = 1 ] || [ "$TAP" != 1 ]; then
        echo "--mq requires --tap and cannot be combined with --intx" >&2
        exit 2
    fi
    # Two queue pairs plus the configuration vector. QEMU's socket frame
    # backend has no multiqueue support; TAP exposes it with queues=2.
    NET_VECTORS=",mq=on,vectors=6"
fi
if [ "$GENERIC_INTX" = 1 ]; then
    # Explicitly select the primary root when a pxb-pcie is also present.
    PCI_EXTRA+=(-device edu,bus=pcie.0,addr=0x7)
fi
if [ "$AML_FIXTURES" = 1 ]; then
    if [ "$ROOT_SOURCE" != aml ]; then
        echo "--aml-fixtures requires --root-source aml" >&2
        exit 2
    fi
    python3 "$ROOT/tests/qemu/acpi-fixtures.py" "$WORK"
    PCI_EXTRA+=(-acpitable "file=$WORK/pear-oem.aml" -acpitable "file=$WORK/pear-ssdt.aml")
fi
if [ "$APIC_LINK_FIXTURE" = 1 ]; then
    if ! command -v iasl >/dev/null 2>&1; then
        echo "--apic-link-fixture requires iasl" >&2
        exit 1
    fi
    # This SSDT replaces the APIC _PRT with routes for these two devices only.
    # Keep VirtIO on MSI-X and do not use this test topology on real hardware.
    iasl -p "$WORK/q35-apic-links" "$ROOT/tests/qemu/q35-apic-links.asl" >"$WORK/iasl.log" 2>&1 || {
        cat "$WORK/iasl.log" >&2
        exit 1
    }
    PCI_EXTRA+=(-acpitable "file=$WORK/q35-apic-links.aml"
        -device edu,bus=pcie.0,addr=0x1c
        -device edu,bus=pcie.0,addr=0x1d)
fi

GPU_ARGS=(-device "virtio-gpu-pci,disable-legacy=on$VIRTIO_VECTORS")
DISPLAY_ARGS=(-vga std)
if [ "$VGA_ONLY" = 1 ]; then
    GPU_ARGS=()
fi
if [ "$VMWARE_SVGA" = 1 ]; then
    DISPLAY_ARGS=(-vga none -device vmware-svga,addr=0x1)
fi
qemu-system-x86_64 \
    "${ACCEL_ARGS[@]}" \
    -M q35 -m 2G -cpu "$CPU_MODEL" -smp "$SMP" \
    -device pcie-root-port,id=rp1,bus=pcie.0,addr="$ROOT_PORT" \
    "${NETDEV_ARGS[@]}" \
    -device "virtio-net-pci,disable-legacy=on,bus=rp1,netdev=net0$NET_VECTORS" \
    -drive if=none,id=vd0,format=raw,file="$DISK" \
    -device "virtio-blk-pci,addr=0x2,disable-legacy=on,drive=vd0$VIRTIO_VECTORS" \
    "${GPU_ARGS[@]}" \
    "${PCI_EXTRA[@]}" \
    "${DISPLAY_ARGS[@]}" \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    "${BOOT_MEDIA[@]}" \
    -display none \
    -qmp tcp:127.0.0.1:$VGA_QMP_PORT,server=on,wait=off \
    -serial "unix:$SOCKET,server=on,wait=off" \
    -no-reboot -no-shutdown \
    >"$WORK/qemu.out" 2>&1 &
QPID=$!

if [ "$TAP" = 1 ]; then
    for _ in $(seq 1 100); do
        ip link show "$TAP_IF" >/dev/null 2>&1 && break
        kill -0 "$QPID" 2>/dev/null || break
        sleep 0.1
    done
    if ! ip link show "$TAP_IF" >/dev/null 2>&1; then
        echo "test-darwin-shell-qemu.sh: QEMU did not create the TAP interface" >&2
        cat "$WORK/qemu.out" >&2
        exit 1
    fi
    ip link set "$TAP_IF" up
    ip addr add 10.0.2.2/24 dev "$TAP_IF"
    python3 "$ROOT/scripts/tap-udp-peer.py" 10.0.2.2 7777 >"$PEER_LOG" 2>&1 &
    PEER_PID=$!
fi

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
export PEARBOOT_DARWIN_SERVICES=$SERVICES
export PEARBOOT_DARWIN_PCI_ONLY=$PCI_ONLY
export PEARBOOT_DARWIN_ROOT_SOURCE=$ROOT_SOURCE
export PEARBOOT_DARWIN_MULTI_ROOT=$MULTI_ROOT
export PEARBOOT_DARWIN_INTX=$INTX
export PEARBOOT_DARWIN_VTD=$VTD
export PEARBOOT_DARWIN_GENERIC_INTX=$GENERIC_INTX
export PEARBOOT_DARWIN_AML_FIXTURES=$AML_FIXTURES
export PEARBOOT_DARWIN_LINK_FIXTURE=$LINK_FIXTURE
export PEARBOOT_DARWIN_APIC_LINK_FIXTURE=$APIC_LINK_FIXTURE
export PEARBOOT_DARWIN_MQ=$MQ
export PEARBOOT_DARWIN_LINK_CHANGE=$LINK_CHANGE
export PEARBOOT_DARWIN_VIRTIO_RECOVERY=$VIRTIO_RECOVERY
export PEARBOOT_DARWIN_TAP=$TAP
export PEARBOOT_DARWIN_VGA_ONLY=$VGA_ONLY
export PEARBOOT_QEMU_VMWARE_SVGA=$VMWARE_SVGA
export PEAROS_XPC_COPY_QEMU_TEST=${PEAROS_XPC_COPY_QEMU_TEST:-0}

expect -f - <<'EXPECT'
set timeout $env(PEARBOOT_DARWIN_TIMEOUT)
log_user 0
log_file -a $env(LOG)
spawn nc -U $env(SOCKET)
fconfigure $spawn_id -translation binary -buffering none

proc fail {message} {
    puts stderr "FAIL: $message"
    exit 1
}

set serial_data ""

# Search the whole persistent transcript, not only unread data: boot messages
# from several drivers interleave, so an assertion must not depend on the order
# in which earlier waits happened to consume the stream.
proc wait_for_text {text message {start 0}} {
    global serial_data
    while {1} {
        set found [string first $text $serial_data $start]
        if {$found >= 0} {
            return [expr {$found + [string length $text]}]
        }
        expect {
            -re {.+} {
                append serial_data $expect_out(buffer)
                if {[string first {panic(cpu } $serial_data] >= 0} {
                    # Continue reading, not just sleeping: Expect only copies
                    # the serial stream to the log while an expect is active.
                    expect -timeout 5 {
                        -re {(?s).*Debugger message: panic.*} {}
                        timeout {}
                        eof {}
                    }
                    fail "XNU panicked; see the serial log"
                }
            }
            timeout { fail $message }
            eof { fail "$message (serial stream closed)" }
        }
    }
}

set serial_prompt_from 0

# Readline enables bracketed paste during interactive startup, but other
# processes can write to the shared serial console between that escape sequence
# and the prompt. Verify the enable marker and prompt independently.
proc wait_for_prompt {message} {
    global serial_prompt_from
    set paste_enabled [wait_for_text "\x1b\[?2004h" $message $serial_prompt_from]
    set prompt [wait_for_text {bash-} $message $paste_enabled]
    set serial_prompt_from [wait_for_text {# } $message $prompt]
}

proc run_shell {command message {output ""} {expected_status 0}} {
    global serial_data serial_prompt_from
    if {$output ne "" && [string first $output $command] >= 0} {
        fail "shell assertion could match echoed input: $command"
    }
    # Bash and the tty both echo commands. Split the status marker in the
    # input so only printf's actual output can produce the complete token.
    set start $serial_prompt_from
    send -- "$command; printf '\\n%s%s%d\\n' __PEAR_ STATUS__ \"\$?\"\r"
    # Background jobs share the serial console and can write a line between
    # printf's leading newline and its status marker. Match the marker itself
    # rather than requiring it to be adjacent to a newline; the echoed command
    # only contains the split "__PEAR_ STATUS__" form.
    set status_start [wait_for_text "__PEAR_STATUS__" $message $start]
    set status_end [wait_for_text "\n" $message $status_start]
    set status [string trim [string range $serial_data $status_start [expr {$status_end - 1}]]]
    if {$status ne $expected_status} {
        fail "$message (exit status $status, expected $expected_status)"
    }
    set transcript [string range $serial_data $start [expr {$status_start - 1}]]
    # The guest TTY and serial relay can add more than one CR per line.
    if {$output ne "" && [string first $output [string map {"\r" ""} $transcript]] < 0} {
        fail "$message (missing output: $output)"
    }
    set serial_prompt_from $status_end
    wait_for_prompt $message
}

# 1. launchd must be the PID 1 that serves the bootstrap port.
wait_for_text {pearboot: MCFG ECAM base} \
    "pearBoot did not discover a valid ACPI MCFG table"
# Assert which resource source was actually used, not merely that a map exists.
if {$env(PEARBOOT_DARWIN_ROOT_SOURCE) eq "aml"} {
    wait_for_text {pearboot: PCI root resources from AML _CRS} \
        "PCI resource discovery did not use AML _CRS"
} elseif {$env(PEARBOOT_DARWIN_ROOT_SOURCE) eq "uefi"} {
    wait_for_text {pearboot: PCI root resources from UEFI} \
        "PCI resource discovery did not use UEFI Configuration()"
}
wait_for_text {pearboot: GOP framebuffer} \
    "pearBoot did not hand a valid UEFI framebuffer to XNU"
wait_for_text {pearOS: GOP text console enabled} \
    "XNU did not acquire the GOP text console"
wait_for_text {PearPlatformExpert: published firmware platform UUID} \
    "the platform UUID required for by-host preferences is unavailable"
# Check real kernel glyphs, not the UEFI screen or serial output alone.
if {[catch {exec python3 "$env(ROOT)/scripts/check-vga-scanout.py" \
    $env(VGA_QMP_PORT) "$env(VGA_SCREENSHOT).boot.ppm" \
    --expect-any {pearos-pci:} --expect-any {Darwin Kernel Version} \
    --expect-any {pearOS: GOP text console enabled} --expect-any {PearVGA:} \
    >@ stdout 2>@ stderr} message]} {
    fail "buffered kernel text missing from VGA scanout: $message"
}
wait_for_text {pearos-pci: validated } \
    "PearPCIScan did not validate pearBoot's PCI root-bridge resources"
wait_for_text { PCI root resource windows} \
    "PearPCIScan did not accept pearBoot's PCI root-bridge resource map"
wait_for_text {pearos-pci: ECAM mapped at physical} \
    "PearPCIScan did not map the segment-zero ECAM window"
if {$env(PEARBOOT_QEMU_VMWARE_SVGA) == 1} {
    wait_for_text {15ad:0405} \
        "PearPCIScan did not find QEMU's VMware SVGA-II device"
} else {
    wait_for_text {1234:1111} \
        "PearPCIScan did not find QEMU's standard VGA device"
}
wait_for_text {bridge buses primary=0 secondary=1 subordinate=1} \
    "PearPCIScan did not follow the configured PCIe root-port bus window"
wait_for_text {01:00.0 1af4:1041} \
    "PearPCIScan did not find the modern VirtIO network device behind a bridge"
wait_for_text {disabled inherited bus mastering for 01:00.0} \
    "PearPCIScan left firmware-enabled DMA active on the VirtIO function"
wait_for_text {01:00.0 BAR4 MMIO size 0x0000000000004000} \
    "the PCI owner did not safely size and claim the VirtIO common-config BAR"
wait_for_text {nub config read verified for 01:00.0} \
    "the VirtIO nub did not provide serialized PCI config-space reads"
if {$env(PEARBOOT_DARWIN_INTX) == 1} {
    wait_for_text {nub 01:00.0 exposes 1 MMIO resources} "the VirtIO nub did not expose its validated BAR"
} else {
    wait_for_text {nub 01:00.0 exposes 2 MMIO resources} \
        "the VirtIO nub did not expose both validated BAR mappings"
}
wait_for_text {published IOService nub 01:00.0 1af4:1041} \
    "PearPCIScan did not publish the VirtIO function to the IOKit service plane"
if {$env(PEARBOOT_DARWIN_VTD) == 1} {
    wait_for_text {PearVTd: interrupt remapping enabled} "VT-d activation missing"
}
set irqmode "MSI-X"
if {$env(PEARBOOT_DARWIN_INTX) == 1} {
    set irqmode "INTx"
    wait_for_text {AML INTx routes (metadata only)} "ACPI routes were not handed to the PCI provider"
    wait_for_text {pre-publication IRQ source preflight passed} "PCI source masking preflight did not pass"
    wait_for_text {firmware PCI INTx routes before publication} "kernel IRQ reservation batch did not run"
    set display_test_devices {00:02.0 01:00.0}
    if {$env(PEARBOOT_DARWIN_VGA_ONLY) == 0} {
        lappend display_test_devices 00:03.0
    }
    foreach bdf $display_test_devices {
        # Wait for the complete line, not a partial serial read of its vector.
        set start [wait_for_text "INTx enabled $bdf GSI=" "IOAPIC route missing for $bdf"]
        wait_for_text "\n" "Incomplete IOAPIC route for $bdf" $start
    }
    if {![regexp {INTx enabled 00:02\.0 GSI=([0-9]+) vector=(0x[0-9a-f]+)} $serial_data -> gsi vector] ||
        [string first "INTx enabled 01:00.0 GSI=$gsi vector=$vector" $serial_data] < 0} {
        fail "block and network devices did not share an IOAPIC vector"
    }
    puts "PASS: shared INTx GSI $gsi vector $vector"
} else {
    set display_test_devices {00:02.0 01:00.0}
    if {$env(PEARBOOT_DARWIN_VGA_ONLY) == 0} {
        lappend display_test_devices 00:03.0
    }
    foreach bdf $display_test_devices {
        wait_for_text "MSI-X resources validated $bdf " \
            "PearPCIScan did not validate the VirtIO MSI-X table and pending-bit array at $bdf"
        if {$env(PEARBOOT_DARWIN_VTD) == 1} {
            set start [wait_for_text "MSI-X $bdf entry=0 vector=" "MSI-X route missing for $bdf"]
            set end [wait_for_text "\n" "Incomplete MSI-X route for $bdf" $start]
            if {[string first " remapped" [string range $serial_data $start $end]] < 0} {
                fail "remappable MSI-X route missing for $bdf"
            }
        }
    }
}
if {$env(PEARBOOT_DARWIN_MULTI_ROOT) == 1} {
    wait_for_text {segment 0 buses 64-} "additional PCIe root was not scanned"
    wait_for_text {41:00.0 1b36:0005} "PCI test device behind additional root was not found"
    wait_for_text {nub config read verified for 41:00.0} "additional root device config read failed"
    wait_for_text {published IOService nub 41:00.0 1b36:0005} "additional root device was not published"
    puts "PASS: additional PCIe root and endpoint BAR/config access"
}
if {$env(PEARBOOT_DARWIN_AML_FIXTURES) == 1} {
    wait_for_text {pearboot: AML dynamically loaded definition blocks 0x2} \
        "injected AML definition blocks were not both executed"
    puts "PASS: injected ACPI DataTableRegion, LoadTable and Load"
}
if {$env(PEARBOOT_DARWIN_LINK_FIXTURE) == 1} {
    wait_for_text {PearPlatformExpert: link fixture hold rolled back} "kernel AML link rollback missing"
    wait_for_text {PearPlatformExpert: link fixture hold committed} "kernel AML link commit missing"
    wait_for_text {PearAML: reserved link fixture: rollback and commit verified} "kernel AML link readback missing"
    set preflight_end [wait_for_text {pre-publication IRQ source preflight passed} \
        "PCI sources were not quiesced before the live _SRS batch"]
    set ich9_end [wait_for_text {PearAML: ICH9 PIRQ _SRS batch verified by _CRS and PCI readback; original bytes restored} \
        "live Q35 legacy routing batch did not verify and restore" $preflight_end]
    wait_for_text {firmware PCI INTx routes before publication} \
        "APIC routes were not reserved after the verified live _SRS batch" $ich9_end
    wait_for_text {PearAML: firmware link readback verified 128/128 linked routes} "real firmware link readback did not match all Q35 routes"
    puts "PASS: isolated AML link _SRS rollback and commit under real XNU IRQ holds"
    puts "PASS: real Q35 ICH9 legacy _SRS batch, register readback and restoration before APIC route publication"
    puts "PASS: real Q35 firmware link readback verified 128/128 routes"
}
if {$env(PEARBOOT_DARWIN_GENERIC_INTX) == 1} {
    wait_for_text {pre-publication IRQ source preflight passed} "PCI source masking preflight did not pass"
    wait_for_text {firmware PCI INTx routes before publication} "kernel IRQ reservation batch did not run"
    wait_for_text {PearPCIIRQTest: EDU generic INTx filter claimed two interrupts and unregistered} \
        "generic non-VirtIO PCI IRQ registration, delivery or teardown failed"
    wait_for_text {PearPCIIRQTest: 96 interrupt registration lifetimes completed} \
        "EDU interrupt vector reuse regression failed"
    puts "PASS: EDU non-VirtIO generic interrupt filter, 96 registration lifetimes"
}
if {$env(PEARBOOT_DARWIN_APIC_LINK_FIXTURE) == 1} {
    set preflight_end [wait_for_text {pre-publication IRQ source preflight passed} \
        "PCI sources were not quiesced before the APIC link transaction"]
    set hold_end [wait_for_text {Q35 fixture: staged hold acquired} \
        "Q35 staged hold was not acquired" $preflight_end]
    set suppressed_end [wait_for_text {Q35 fixture: suppressed second forward write} \
        "Q35 second forward write was not suppressed" $hold_end]
    set rollback_end [wait_for_text {Q35 fixture: rollback verified} \
        "failed APIC link batch was not verified rolled back" $suppressed_end]
    set commit_end [wait_for_text {Q35 fixture: retry committed} \
        "Q35 APIC link retry was not committed" $rollback_end]
    # The fixture routes start at GSI 16. Requiring both changed GSIs and
    # two independent EDU completion markers proves actual post-commit
    # delivery, rather than accepting a successful _SRS readback alone.
    foreach {bdf gsi} {00:1d.0 17 00:1c.0 18} {
        wait_for_text "INTx enabled $bdf GSI=$gsi " \
            "committed APIC route missing for $bdf" $commit_end
    }
    set marker {PearPCIIRQTest: 96 interrupt registration lifetimes completed}
    set first [wait_for_text $marker "first EDU interrupt regression did not complete"]
    wait_for_text $marker "second EDU interrupt regression did not complete" $first
    puts "PASS: both APIC-linked EDU devices delivered interrupts on their committed routes"
}
wait_for_text {BAR4 64-bit MMIO base} \
    "PearPCIScan did not decode the VirtIO 64-bit BAR"
wait_for_text {BAR4 base is inside its declared root window} \
    "the VirtIO BAR lies outside every firmware-declared root window"
wait_for_text {PCI scan complete: } \
    "PearPCIScan did not report its completed inventory"
wait_for_text { functions, } \
    "PearPCIScan did not report its function count"
wait_for_text { bridges, } \
    "PearPCIScan did not report its bridge count"
wait_for_text { buses} \
    "PearPCIScan did not enumerate PCI functions"
if {$env(PEARBOOT_DARWIN_VIRTIO_RECOVERY) == 1} {
    wait_for_text {PearVirtIOBlock: injected reset recovery} \
        "the block driver did not inject a reset"
    wait_for_text {PearVirtIOBlock: reset recovery complete} \
        "the block driver did not recover after reset"
    wait_for_text {PearVirtIO: injected reset recovery} \
        "the network driver did not inject a reset"
    wait_for_text {PearVirtIO: reset recovery complete, } \
        "the network driver did not recover its queue pairs"
}
wait_for_text {PearVirtIO: MAC } \
    "PearVirtIO did not read a stable MAC address from device configuration"
wait_for_text {PearVirtIO: queue 0 enabled size=8 desc=} \
    "VirtIO receive queue was not DMA-backed and enabled"
wait_for_text {PearVirtIO: queue 1 enabled size=8 desc=} \
    "VirtIO transmit queue was not DMA-backed and enabled"
if {$env(PEARBOOT_DARWIN_MQ) == 1} {
    wait_for_text {PearVirtIO: queue 2 enabled size=8 desc=} \
        "the second VirtIO receive queue was not enabled"
    wait_for_text {PearVirtIO: queue 3 enabled size=8 desc=} \
        "the second VirtIO transmit queue was not enabled"
}
wait_for_text {PearVirtIO: PCI bus mastering enabled after queue setup} \
    "PCI bus mastering was not enabled after queue configuration"
if {$env(PEARBOOT_DARWIN_MQ) == 1} {
    wait_for_text {PearVirtIO: DRIVER_OK with 2 DMA-backed queue pair(s)} \
        "PearVirtIO did not activate two DMA-backed network queue pairs"
    puts "PASS: VirtIO multi-queue negotiated and enabled two queue pairs"
} else {
    wait_for_text {PearVirtIO: DRIVER_OK with } \
        "PearVirtIO did not activate its DMA-backed network queues"
}
wait_for_text {PearVirtIO: attached BSD ifnet en0} \
    "VirtIO did not attach an Ethernet interface to BSD"
if {$env(PEARBOOT_DARWIN_LINK_CHANGE) == 1} {
    wait_for_text {PearVirtIO: link up} \
        "the VirtIO link was not reported up at attach"
}
wait_for_text {PearVGA: framebuffer service published} \
    "the VGA driver did not publish its display service"
if {$env(PEARBOOT_QEMU_VMWARE_SVGA) == 1} {
    wait_for_text {PearVGA: matching VMware SVGA-II (15ad:0405)} \
        "the VMware SVGA-II personality did not match"
    wait_for_text {PearVGA: VMware SVGA-II v2 GOP scanout } \
        "the VMware SVGA-II scanout or FIFO did not initialize"
}
wait_for_text {service verified, base } \
    "the VGA display service contract was not consumable"
puts "PASS: VGA display service contract verified"
wait_for_text {PearVirtIOBlock: block ready 8192 sectors} \
    "the VirtIO block driver did not read the disk capacity"
if {$env(PEARBOOT_DARWIN_VGA_ONLY) == 1} {
    wait_for_text {PearVGA: preserving firmware text console} \
        "the VGA driver did not preserve the GOP console"
    wait_for_text {WindowServer: PearFramebuffer } \
        "WindowServer could not open the VGA framebuffer fallback"
} else {
    wait_for_text {PearVirtIOGpu: DRIVER_OK with DMA-backed control queue} \
        "the VirtIO GPU control queue was not activated"
    wait_for_text {PearVirtIOGpu: 2D scanout active } \
        "the VirtIO GPU 2D scanout did not become active"
    wait_for_text {PearVirtIOGpu: framebuffer service published} \
        "the VirtIO GPU did not publish its display service"
    wait_for_text {PearFBTest: service reports } \
        "a display client could not describe the framebuffer service"
    wait_for_text {PearVirtIOGpu: keeping the firmware text console} \
        "the secondary GPU took over the primary VGA text console"
    wait_for_text {PearVirtIOGpu: mode change active 1280x720} \
        "the display service did not switch the scanout mode"
    wait_for_text {PearFBTest: secondary display mapping verified} \
        "the secondary display did not expose its mapped framebuffer"
    wait_for_text {PearFBTest: framebuffer service verified} \
        "the display client could not read its pixels back"
}
# Route programming alone does not prove delivery. Each marker follows both
# a new platform interrupt generation and a completed used-ring entry.
if {$env(PEARBOOT_DARWIN_VGA_ONLY) == 0} {
    wait_for_text "PearVirtIOGpu: $irqmode control completion" \
        "the GPU control queue did not complete through MSI-X"
}
wait_for_text "PearVirtIOBlock: $irqmode completion type=0" \
    "the first VirtIO disk read did not complete through MSI-X"
if {$env(PEARBOOT_DARWIN_VGA_ONLY) == 0} {
    wait_for_text {PearVGA: preserving firmware text console} \
        "the VGA driver did not preserve the GOP console"
}
wait_for_text {launchd: serving the bootstrap port} \
    "launchd never reached its bootstrap loop (kernel did not exec it?)"
wait_for_text {launchd: job com.apple.console-shell} \
    "launchd did not load the console shell job"
# The job-start log can interleave with dyld's comm-page output on serial;
# Bash's interactive prompt is the reliable proof that launchd spawned it.
wait_for_prompt "launchd did not spawn the console shell"
if {$env(PEARBOOT_DARWIN_VGA_ONLY) == 1} {
    wait_for_text {dock: wallpaper loaded} "Dock failed to load the wallpaper"
    wait_for_text {dock: controller started} "Dock controller failed to start"
    wait_for_text {PearVGA: compositor acquired scanout} "VGA ownership transfer failed"
    wait_for_text {finder: desktop ready} "Finder did not reach desktop readiness"
    # The client paints a transient marker directly into scanout. Repeat it
    # while QMP samples so a concurrent compositor redraw cannot hide it.
    run_shell {rm -f /tmp/pear-fb-done /tmp/pear-fb-stopped /tmp/pear-fb-result; (while [ ! -e /tmp/pear-fb-done ]; do /usr/libexec/pearos/pear-framebuffer-test > /tmp/pear-fb-result 2>&1 || exit; done; touch /tmp/pear-fb-stopped) & :} \
        "could not start the VGA framebuffer client loop"
    set present_result [catch {exec python3 "$env(ROOT)/scripts/check-vga-scanout.py" \
        $env(VGA_QMP_PORT) $env(VGA_PRESENT_SCREENSHOT) --desktop \
        --present-marker \
        >@ stdout 2>@ stderr} message]
    run_shell {touch /tmp/pear-fb-done; sleep 0.1} \
        "could not stop the VGA framebuffer client loop"
    if {$present_result} {
        fail "presented framebuffer marker missing from QMP scanout: $message"
    }
    run_shell {i=0; while [ ! -e /tmp/pear-fb-stopped ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done; test -e /tmp/pear-fb-stopped} \
        "the VGA framebuffer client loop did not stop"
    run_shell {grep -q 'PearFBClientTest: PASS open/query/map/mode/present' /tmp/pear-fb-result} \
        "the VGA user client could not map and present a framebuffer update"
}

# Three full turns of both eight-entry rings, including ARP resolution.
run_shell {/sbin/pearnet en0 10.0.2.15 24 10.0.2.2 7777} \
    "Darwin UDP echo failed on en0" {24 UDP echoes verified}
wait_for_text "PearVirtIO: $irqmode network completion" \
    "the network queue did not complete through MSI-X"
puts "PASS: Darwin en0 sent and received 24 UDP datagrams"

if {$env(PEARBOOT_DARWIN_LINK_CHANGE) == 1} {
    set link_start $serial_prompt_from
    if {[catch {exec python3 "$env(ROOT)/scripts/qmp-set-link.py" \
        $env(VGA_QMP_PORT) net0 down >@ stdout 2>@ stderr} message]} {
        fail "could not set the QEMU link down: $message"
    }
    set down_end [wait_for_text {PearVirtIO: link down} \
        "the guest did not observe the link-down event" $link_start]
    if {[catch {exec python3 "$env(ROOT)/scripts/qmp-set-link.py" \
        $env(VGA_QMP_PORT) net0 up >@ stdout 2>@ stderr} message]} {
        fail "could not set the QEMU link up: $message"
    }
    wait_for_text {PearVirtIO: link up} \
        "the guest did not observe the link-up event" $down_end
    run_shell {printf '%s%s\n' LINK_ STATUS_OK} \
        "the shell did not survive the link-change event" {LINK_STATUS_OK}
    puts "PASS: VirtIO link-down/link-up events reached BSD"
}

# IOStorageFamily publishes /dev/disk0 once IOBlockStorageDriver starts.
run_shell {test -b /dev/disk0} \
    "IOStorageFamily did not publish a BSD disk node for the VirtIO block device"

# pearmount uses the VFS's registered ext4 implementation for the ext2 fixture.
run_shell {/sbin/pearmount /dev/disk0 /mnt} \
    "the ext2 filesystem did not mount through Darwin VFS"
run_shell {IFS= read -r marker < /mnt/blockmarker && printf '%s\n' "$marker"} \
    "the mounted VirtIO filesystem did not return its marker file" \
    {PEAROS_BLOCK_MOUNTED_FILE_OK}
run_shell {printf '%s%s\n' PEAROS_GUEST_ WRITE_OK > /mnt/guestwrite} \
    "the mounted VirtIO filesystem did not complete a guest write"
run_shell {IFS= read -r marker < /mnt/guestwrite && printf '%s\n' "$marker"} \
    "the mounted VirtIO filesystem did not read back the guest-written file" \
    {PEAROS_GUEST_WRITE_OK}
run_shell {/sbin/pearmount -u /mnt && test ! -e /mnt/blockmarker} \
    "the mounted VirtIO filesystem did not unmount"
wait_for_text "PearVirtIOBlock: $irqmode completion type=4" \
    "the disk cache flush did not complete through MSI-X"
puts "PASS: $irqmode queue completion for network, disk read and cache flush"
puts "PASS: VirtIO /dev/disk0 mounted via ext4; fixture and guest-written files read back"

if {$env(PEARBOOT_DARWIN_PCI_ONLY) == 0} {
# 2b. It runs with the login environment launchd gives it.
run_shell {echo "$PATH"} "the shell did not get the PATH launchd sets" \
    {/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin}
run_shell {echo "$HOME $TERM $USER"} "HOME, TERM or USER is wrong" {/var/root vt100 root}

# 3. Input reaches the shell and the builtins work.
run_shell {echo __SHELL_ECHO_''OK__} "echo produced no output" {__SHELL_ECHO_OK__}
run_shell {printf 'ROOT_PWD='; pwd} "pwd did not print the root directory" "ROOT_PWD=/\n"
run_shell {cd /usr} "cd /usr failed"
run_shell {printf 'USR_PWD='; pwd} "pwd after cd printed the wrong directory" "USR_PWD=/usr\n"
run_shell {cd /} "cd / did not return to the root"

# 4. A failing command must not take the shell down.
run_shell {nosuchcommand} "a missing command was not reported" {command not found} 127

# 5. An external program: bash forks and execs another bash.
run_shell {/bin/bash -c 'printf "%s%s\n" __CHILD_BASH_ OK__'} \
    "the external bash produced no output" {__CHILD_BASH_OK__}

# 5b. The shell is a KeepAlive job: after `exit`, launchd starts it again.
send "exit\r"
set shell_exited [wait_for_text {launchd: the job com.apple.console-shell exited} \
    "launchd did not notice the shell exiting" $serial_prompt_from]
wait_for_text {launchd: started the job com.apple.console-shell} \
    "launchd did not restart the shell after exit" $shell_exited
wait_for_prompt "no prompt from the restarted shell"
run_shell {echo re''spawned} "the restarted shell does not run commands" {respawned}

# 6. The toybox applet set, when the image was staged from an artifact that
# carries it. Each check uses a real applet, not just `toybox --help`.
if {$env(PEARBOOT_DARWIN_TOYBOX) == 1} {
    run_shell {ls /bin/toy''box} "ls did not list toybox in /bin" "/bin/toybox\n"
    run_shell {echo pear-os | sed s/pear/PEAR/} \
        "sed did not transform its input" {PEAR-os}

    # Read from a pipe, not from an /etc file, so the check depends only on the
    # applet and not on what the root image happens to contain.
    run_shell {printf 'x\ny\n' | grep -q y} "grep did not find the piped line"

    # XNU reports "Darwin" from uname; the echo of the command itself does not
    # contain that word.
    run_shell {uname -s} "uname -s did not print Darwin" "Darwin\n"
}

# 7. The daemons of d: launchd loaded their job plists from
# /usr/libexec/pearos/jobs, and a bootstrap look-up starts the on-demand one
# (opendirectoryd), which must then check its service in.
if {$env(PEARBOOT_DARWIN_SERVICES) == 1} {
    # The load lines were printed during launchd's start, before the later
    # waits consumed the stream, so they are read from the raw log file.
    set fh [open $env(LOG) r]
    set logdata [read $fh]
    close $fh
    if {[string first {launchd: job com.apple.opendirectoryd (/usr/libexec/pearos/opendirectoryd)} $logdata] < 0} {
        fail "launchd did not load opendirectoryd's job"
    }
    if {[string first {launchd: job com.apple.distnoted.xpc.daemon} $logdata] < 0} {
        fail "launchd did not load distnoted's job"
    }

    # The look-up is what makes an on-demand job start, as on a Mac; the
    # daemon's check-in arrives on the same serial stream afterwards.
    set lookup_from $serial_prompt_from
    run_shell {/usr/libexec/pearos/lookuptest com.apple.system.opendirectoryd.libinfo} \
        "the look-up of opendirectoryd failed" {bootstrap_look_up: kr 00000000}
    # The daemon's own output can arrive on either side of the prompt.
    wait_for_text {launchd: check_in2 com.apple.system.opendirectoryd.libinfo} \
        "the look-up did not start and check in opendirectoryd" $lookup_from
    # The shell must still be alive and usable next to the daemon.
    run_shell {echo dae''mons up} "the shell stopped working while a daemon ran" {daemons up}

    # CoreFoundation-backed cfprefsd exercises the framework and ICU dylibs.
    # Its system instance is also demand-started by service lookup.
    set lookup_from $serial_prompt_from
    run_shell {/usr/libexec/pearos/lookuptest com.apple.cfprefsd.daemon} \
        "the cfprefsd service lookup failed" {bootstrap_look_up: kr 00000000}
    wait_for_text {cfprefsd: starting} "cfprefsd did not enter its program" $lookup_from
    wait_for_text {launchd: check_in2 com.apple.cfprefsd.daemon} \
        "cfprefsd did not check in its daemon service" $lookup_from
    run_shell {echo prefer''ences daemon up} \
        "shell stopped after cfprefsd startup" {preferences daemon up}
}

}

# This is explicitly enabled only for images that stage the guest regression.
if {$env(PEAROS_XPC_COPY_QEMU_TEST) == 1} {
    run_shell {/usr/libexec/pearos/tests/xpc-copy-test} \
        "the staged libxpc copy regression failed" {xpc-copy: PASS}
}

# Split the marker in the command so echoed input cannot produce it.
run_shell {printf '%s%s\n' PEAR_VGA_ SHELL_OK} \
    "the shell did not print the VGA regression marker" {PEAR_VGA_SHELL_OK}
puts "DONE"
exit 0
EXPECT

if [ "$TAP" = 1 ]; then
    if [ "$(grep -c '^peer: UDP echo ' "$PEER_LOG")" -lt 24 ]; then
        cat "$PEER_LOG" >&2
        exit 1
    fi
    echo "PASS: TAP backend carried 24 UDP echoes"
elif ! grep -q 'peer: answered ARP' "$PEER_LOG" ||
    [ "$(grep -c '^peer: UDP echo ' "$PEER_LOG")" -ne 24 ]; then
    cat "$PEER_LOG" >&2
    exit 1
fi

# The shell assertions above end with DONE. The display check runs afterwards
# from the host side because it needs QEMU's QMP monitor, not the serial line.
if [ "$VGA_ONLY" = 1 ]; then
    mkdir -p "$ROOT/build/test-artifacts"
    python3 "$ROOT/scripts/check-vga-scanout.py" "$VGA_QMP_PORT" \
        "$ROOT/build/test-artifacts/desktop-qemu-vga-$VMWARE_SVGA.ppm" vd0 \
        --desktop
else
    python3 "$ROOT/scripts/check-vga-scanout.py" "$VGA_QMP_PORT" "$VGA_SCREENSHOT" vd0 \
        --expect-text PEAR_VGA_SHELL_OK --expect-text bash-
fi

# QEMU must close the disposable backing file before the host checks persistence.
stop_vm
printf 'PEAROS_GUEST_WRITE_OK\n' > "$WORK/expected"
debugfs -R 'cat /guestwrite' "$DISK" > "$WORK/actual" 2>"$WORK/debugfs.log"
if ! cmp -s "$WORK/expected" "$WORK/actual"; then
    echo "FAIL: guest write was not persisted to the VirtIO disk image" >&2
    cat "$WORK/debugfs.log" >&2
    exit 1
fi
echo "PASS: mounted VirtIO filesystem guest write persisted to the disk image"

if [ "$PCI_ONLY" = 1 ]; then
    echo "PASS: PCI resource provider -> VirtIO net/block/GPU -> Darwin shell"
else
    echo "PASS: launchd -> dyld/libSystem/CoreFoundation -> bash -> input -> exec -> daemons"
fi
