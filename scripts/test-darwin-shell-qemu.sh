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
#   7. with --toybox, the toybox applets work (`ls`, `sed`, `grep`, `uname`),
#      which is what proves a staged from-source artifact carries the toolbox;
#   8. with --services, launchd loaded the job plists and a look-up starts
#      opendirectoryd (the lookuptest diagnostic), which then checks in.
#
# Usage:
#   scripts/test-darwin-shell-qemu.sh [--timeout SECONDS] [--smp COUNT]
#                                    [--toybox] [--services]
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
SERVICES=0
LOG=${PEARBOOT_DARWIN_LOG:-/tmp/pearboot-darwin-shell.log}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT=$2; shift 2 ;;
        --smp) SMP=$2; shift 2 ;;
        --toybox) TOYBOX=1; shift ;;
        --services) SERVICES=1; shift ;;
        -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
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
echo "==> qemu: q35, 2G, -cpu Haswell, -smp $SMP, modern VirtIO net inventory"
echo "==> log: $LOG"
: >"$LOG"

qemu-system-x86_64 \
    -M q35 -m 2G -cpu Haswell -smp "$SMP" \
    -device pcie-root-port,id=rp1,bus=pcie.0,addr=0x4 \
    -device virtio-net-pci,disable-legacy=on,bus=rp1 \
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
export PEARBOOT_DARWIN_SERVICES=$SERVICES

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
wait_for {pearboot: MCFG ECAM base} \
    "pearBoot did not discover a valid ACPI MCFG table"
wait_for {pearboot: GOP framebuffer} \
    "pearBoot did not hand a valid UEFI framebuffer to XNU"
wait_for {pearos-pci: validated [1-9][0-9]* PCI root resource windows} \
    "PearPCIScan did not accept pearBoot's PCI root-bridge resource map"
wait_for {pearos-pci: ECAM mapped at physical} \
    "PearPCIScan did not map the segment-zero ECAM window"
wait_for {pearos-pci: [0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7] 1234:1111} \
    "PearPCIScan did not find QEMU's standard VGA device"
wait_for {pearos-pci: bridge buses primary=0 secondary=1 subordinate=1} \
    "PearPCIScan did not follow the configured PCIe root-port bus window"
wait_for {pearos-pci: 01:00.0 1af4:1041} \
    "PearPCIScan did not find the modern VirtIO network device behind a bridge"
wait_for {pearos-pci: 01:00.0 BAR4 MMIO size 0x0000000000004000} \
    "the PCI owner did not safely size and claim the VirtIO common-config BAR"
wait_for {pearos-pci: nub config read verified for 01:00.0} \
    "the VirtIO nub did not provide serialized PCI config-space reads"
wait_for {pearos-pci: nub 01:00.0 exposes 2 MMIO resources} \
    "the VirtIO nub did not expose both validated BAR mappings"
wait_for {pearos-pci: published IOService nub 01:00.0 1af4:1041} \
    "PearPCIScan did not publish the VirtIO function to the IOKit service plane"
wait_for {pearos-pci: BAR4 64-bit MMIO base} \
    "PearPCIScan did not decode the VirtIO 64-bit BAR"
wait_for {pearos-pci: BAR4 base is inside its declared root window} \
    "the VirtIO BAR lies outside every firmware-declared root window"
wait_for {pearos-pci: PCI scan complete: [1-9][0-9]* functions, [1-9][0-9]* bridges, [1-9][0-9]* buses} \
    "PearPCIScan did not enumerate PCI functions"
wait_for {launchd: serving the bootstrap port} \
    "launchd never reached its bootstrap loop (kernel did not exec it?)"
wait_for {launchd: started the job com.apple.console-shell} \
    "launchd did not spawn the console shell"

# 2. The real shell runs: bash prints an interactive prompt.
wait_for $prompt "bash never printed a prompt"

# 2b. It runs with the login environment launchd gives it.
send "echo \$PATH\r"
wait_for {/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin} \
    "the shell did not get the PATH launchd sets"
wait_for $prompt "no prompt after echoing PATH"
send "echo \$HOME \$TERM \$USER\r"
wait_for {/var/root vt100 root} "HOME, TERM or USER is wrong"
wait_for $prompt "no prompt after echoing HOME/TERM/USER"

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

# 5b. The shell is a KeepAlive job: after `exit`, launchd starts it again.
send "exit\r"
wait_for {launchd: the job com.apple.console-shell exited} \
    "launchd did not notice the shell exiting"
wait_for {launchd: started the job com.apple.console-shell} \
    "launchd did not restart the shell after exit"
wait_for $prompt "no prompt from the restarted shell"
send "echo respawned\r"
wait_for {respawned} "the restarted shell does not run commands"
wait_for $prompt "no prompt after the restarted shell's command"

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

# 7. The daemons of d: launchd loaded their job plists from
# /usr/libexec/pearos/jobs, and a bootstrap look-up starts the on-demand one
# (opendirectoryd), which must then check its service in.
if {$env(PEARBOOT_DARWIN_SERVICES) == 1} {
    # The load lines were printed during launchd's start, before the later
    # waits consumed the stream, so they are read from the raw log file.
    set fh [open $env(LOG) r]
    set logdata [read $fh]
    close $fh
    if {![regexp {launchd: job com\.apple\.opendirectoryd \(/usr/libexec/pearos/opendirectoryd\)} $logdata]} {
        fail "launchd did not load opendirectoryd's job"
    }
    if {![regexp {launchd: job com\.apple\.distnoted\.xpc\.daemon} $logdata]} {
        fail "launchd did not load distnoted's job"
    }

    # The look-up is what makes an on-demand job start, as on a Mac; the
    # daemon's check-in arrives on the same serial stream afterwards.
    send "/usr/libexec/pearos/lookuptest com.apple.system.opendirectoryd.libinfo\r"
    wait_for {bootstrap_look_up: kr 0} "the look-up of opendirectoryd failed"
    # The daemon's own output can come after the prompt, so take the prompt
    # first and then wait for the check-in line.
    wait_for $prompt "no prompt after the lookuptest"
    wait_for {launchd: check_in2 com\.apple\.system\.opendirectoryd\.libinfo} \
        "the look-up did not start and check in opendirectoryd"
    # The shell must still be alive and usable next to the daemon.
    send "echo daemons up\r"
    wait_for {daemons up} "the shell stopped working while a daemon ran"
    wait_for $prompt "no prompt after the daemon checked in"

    # CoreFoundation-backed cfprefsd exercises the framework and ICU dylibs.
    # Its system instance is also demand-started by service lookup.
    send "/usr/libexec/pearos/lookuptest com.apple.cfprefsd.daemon\r"
    wait_for {bootstrap_look_up: kr 0} "the cfprefsd service lookup failed"
    wait_for $prompt "no prompt after the cfprefsd look-up"
    wait_for {cfprefsd: starting} "cfprefsd did not enter its program"
    wait_for {launchd: check_in2 com\.apple\.cfprefsd\.daemon} \
        "cfprefsd did not check in its daemon service"
    send "echo preferences daemon up\r"
    wait_for {preferences daemon up} "shell stopped after cfprefsd startup"
    wait_for $prompt "no prompt after cfprefsd started"
}

puts "PASS: launchd -> dyld/libSystem/CoreFoundation -> bash -> input -> exec -> daemons"
exit 0
EXPECT
