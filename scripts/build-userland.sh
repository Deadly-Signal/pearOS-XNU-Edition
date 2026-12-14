#!/usr/bin/env bash
#
# Build the pearOS userspace binaries that go into the root image.
#
# There is no libSystem or dyld in the bootstrap image yet, so these are static,
# no_std Rust MH_EXECUTE Mach-O images for x86_64 Darwin (see src/userspace):
#
#   pearinit   bootstrap PID 1, installed as /sbin/launchd (the path the
#              kernel's load_init_program() execs)
#   pearsh     the serial shell, installed as /bin/sh
#   pearmount  local ext-family mount utility, installed as /sbin/pearmount
#   pearnet    IPv4 setup and UDP echo diagnostic, installed as /sbin/pearnet
#
# Output:
#   build/userspace/bin/launchd
#   build/userspace/bin/sh
#   build/userspace/bin/pearmount
#   build/userspace/bin/pearnet
#
# Usage:
#   scripts/build-userland.sh [--force]
#
# Environment:
#   USERLAND_OUT   output directory (default: <repo>/build/userspace)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${USERLAND_OUT:-$ROOT/build/userspace}
FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "build-userland.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# The linker wrapper needs the project's cctools ld64 (scripts/xnu-env.sh).
# shellcheck disable=SC1091
source "$ROOT/scripts/xnu-env.sh" >/dev/null

if [ ! -d "$(rustc --print sysroot)/lib/rustlib/x86_64-apple-darwin" ]; then
    echo "build-userland.sh: rust-std for x86_64-apple-darwin is missing" >&2
    echo "  run: rustup target add x86_64-apple-darwin" >&2
    exit 1
fi

mkdir -p "$OUT/bin"

# Rebuild only when a source file changed, so a normal boot cycle does not pay
# for a cargo invocation. `find -newer` covers the workspace and the linker.
needs_rebuild() {
    local out=$1
    [ "$FORCE" = 1 ] && return 0
    [ ! -f "$out" ] && return 0
    [ -n "$(find "$ROOT/src/userspace" -type f -newer "$out" -print -quit)" ] && return 0
    [ "$ROOT/scripts/xnu-userld" -nt "$out" ] && return 0
    return 1
}

if needs_rebuild "$OUT/bin/launchd" || needs_rebuild "$OUT/bin/sh" ||
    needs_rebuild "$OUT/bin/pearmount" || needs_rebuild "$OUT/bin/pearnet"; then
    echo "==> pearOS userspace (static Darwin binaries)"
    CARGO_TARGET_DIR=$OUT/cargo \
        cargo build --release --target x86_64-apple-darwin \
        --manifest-path "$ROOT/src/userspace/Cargo.toml" \
        --config "target.x86_64-apple-darwin.linker=\"$ROOT/scripts/xnu-userld\""
    install -m755 "$OUT/cargo/x86_64-apple-darwin/release/pearinit" "$OUT/bin/launchd"
    install -m755 "$OUT/cargo/x86_64-apple-darwin/release/pearsh" "$OUT/bin/sh"
    install -m755 "$OUT/cargo/x86_64-apple-darwin/release/pearmount" "$OUT/bin/pearmount"
    install -m755 "$OUT/cargo/x86_64-apple-darwin/release/pearnet" "$OUT/bin/pearnet"
    file "$OUT/bin/launchd" "$OUT/bin/sh" "$OUT/bin/pearmount" "$OUT/bin/pearnet"
else
    echo "==> userspace binaries already built ($OUT/bin); pass --force to rebuild"
fi
