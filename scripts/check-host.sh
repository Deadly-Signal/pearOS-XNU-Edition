#!/usr/bin/env bash
#
# Check the host for the tools pearOS XNU Edition needs.
#
# Usage:
#   scripts/check-host.sh            # userspace + QEMU smoke tools
#   scripts/check-host.sh --kernel   # also the XNU Linux toolchain prerequisites
#
# Exit status: 0 if every required tool is present, 1 otherwise.

set -u

MODE=${1:-}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

missing=0
required=()
optional=()

required+=(
    "git:version control"
    "clang:C compiler"
    "meson:userspace build system"
    "ninja:meson backend"
    "python3:scripts and tests"
)

optional+=(
    "qemu-system-aarch64:QEMU arm64 smoke test"
    "file:Mach-O artifact inspection"
    "llvm-objdump:Mach-O artifact inspection"
    "cmake:kernel toolchain bootstrap"
    "flex:MIG / kernel toolchain"
    "bison:MIG / kernel toolchain"
    "autoconf:MIG / kernel toolchain"
    "automake:MIG / kernel toolchain"
    "pkg-config:kernel toolchain"
)

if [ "$MODE" = "--kernel" ]; then
    required+=(
        "cmake:kernel toolchain bootstrap"
        "flex:MIG / kernel toolchain"
        "bison:MIG / kernel toolchain"
        "autoconf:MIG / kernel toolchain"
        "automake:MIG / kernel toolchain"
        "pkg-config:kernel toolchain"
        "make:kernel build"
    )
fi

check() {
    local tool=$1 why=$2 severity=$3
    if command -v "$tool" >/dev/null 2>&1; then
        printf '  [ok]   %-24s %s\n' "$tool" "$why"
    else
        printf '  [%s] %-24s %s\n' "$severity" "$tool" "$why"
        if [ "$severity" = "FAIL" ]; then
            missing=1
        fi
    fi
}

echo "pearOS XNU Edition — host check"
echo "  root: $ROOT"
echo

echo "Required:"
for entry in "${required[@]}"; do
    check "${entry%%:*}" "${entry#*:}" FAIL
done

echo
echo "Optional / kernel:"
for entry in "${optional[@]}"; do
    check "${entry%%:*}" "${entry#*:}" warn
done

echo
echo "Cross-compiler probe (arm64 Mach-O object):"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pearos-check.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
printf 'int pear_probe(void) { return 42; }\n' > "$tmp/probe.c"
if clang -target arm64-apple-ios17.0 -c -nostdinc "$tmp/probe.c" -o "$tmp/probe.o" 2>"$tmp/err"; then
    if command -v file >/dev/null 2>&1 && file "$tmp/probe.o" | grep -q 'Mach-O 64-bit arm64'; then
        echo "  [ok]   clang emits Mach-O arm64 (arm64-apple-ios17.0)"
    else
        echo "  [warn] clang produced an object but 'file' did not recognise Mach-O arm64"
    fi
else
    echo "  [FAIL] clang cannot cross-compile to arm64-apple-ios17.0"
    sed 's/^/         /' "$tmp/err"
    missing=1
fi

echo
if [ "$missing" -eq 0 ]; then
    echo "Result: required tools present."
else
    echo "Result: missing required tools. On Debian/Ubuntu, try:"
    echo "  ./scripts/install-deps-debian.sh"
fi
exit "$missing"
