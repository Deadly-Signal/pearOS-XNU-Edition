#!/usr/bin/env bash
#
# Bootstrap the Linux XNU cross toolchain into a project-local prefix.
#
# This wraps the pinned revision of:
#   https://github.com/Allenwdk/xnu-linux-toolchain
#
# It builds MIG, cctools-port ld64, libdispatch/BlocksRuntime, host-compat
# headers, and the shims needed to drive XNU's makefiles on Linux. It does NOT
# build the kernel; that is Phase 1 of todo.md.
#
# If autoconf/automake are missing, they are built into
# .toolchain/host-tools first (no root required).
#
# Usage:
#   scripts/bootstrap-xnu-toolchain.sh [--fetch-only] [--prefix DIR] [--jobs N]
#
# Environment:
#   XNU_LINUX_TOOLCHAIN_REF   git revision (default: pinned below)
#   XNU_LINUX_TOOLCHAIN_URL   repository URL
#   XNU_LINUX_TOOLCHAIN_SRC   source checkout (default: .cache/xnu-linux-toolchain)
#   XNU_LINUX_PREFIX          install prefix (default: .toolchain/xnu-linux)
#   JOBS                      parallel build jobs (default: nproc)
#
# The prefix and cache live outside the source tree and are git-ignored.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

XNU_LINUX_TOOLCHAIN_URL=${XNU_LINUX_TOOLCHAIN_URL:-https://github.com/Allenwdk/xnu-linux-toolchain.git}
XNU_LINUX_TOOLCHAIN_REF=${XNU_LINUX_TOOLCHAIN_REF:-961412e84745aa1a4c9a8183b583cbb6c7c95ba5}
XNU_LINUX_TOOLCHAIN_SRC=${XNU_LINUX_TOOLCHAIN_SRC:-$ROOT/.cache/xnu-linux-toolchain}
XNU_LINUX_PREFIX=${XNU_LINUX_PREFIX:-$ROOT/.toolchain/xnu-linux}
XNU_HOST_TOOLS_PREFIX=${XNU_HOST_TOOLS_PREFIX:-$ROOT/.toolchain/host-tools}
JOBS=${JOBS:-$(nproc)}

PASSTHROUGH=()
while [ $# -gt 0 ]; do
    case "$1" in
        --fetch-only)
            PASSTHROUGH+=(--fetch-only)
            shift
            ;;
        --prefix)
            XNU_LINUX_PREFIX=$2
            shift 2
            ;;
        --jobs)
            JOBS=$2
            shift 2
            ;;
        -h|--help)
            sed -n '2,30p' "$0"
            exit 0
            ;;
        *)
            echo "bootstrap-xnu-toolchain.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

need() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "bootstrap-xnu-toolchain.sh: missing '$1' — $2" >&2
        exit 1
    fi
}

echo "==> checking host dependencies"
# autoconf/automake are the only bootstrap prerequisites that a minimal
# Debian image commonly lacks. Provide them locally instead of asking for
# root; the upstream bootstrap builds tcsh, unifdef, lzfse and ninja itself.
if ! command -v autoconf >/dev/null 2>&1 || ! command -v automake >/dev/null 2>&1; then
    echo "==> autoconf/automake missing; building them into $XNU_HOST_TOOLS_PREFIX"
    "$ROOT/scripts/bootstrap-host-tools.sh" --prefix "$XNU_HOST_TOOLS_PREFIX" --jobs "$JOBS"
    export PATH="$XNU_HOST_TOOLS_PREFIX/bin:$PATH"
fi

need git "install git"
need cmake "install cmake"
need make "install make"
need clang "install clang (10 or newer)"
need python3 "install python3"
need flex "install flex"
need bison "install bison"
need autoconf "install autoconf"
need automake "install automake"
need pkg-config "install pkg-config"

mkdir -p "$(dirname "$XNU_LINUX_TOOLCHAIN_SRC")" "$XNU_LINUX_PREFIX"

if [ ! -d "$XNU_LINUX_TOOLCHAIN_SRC/.git" ]; then
    echo "==> cloning xnu-linux-toolchain"
    git clone --filter=blob:none "$XNU_LINUX_TOOLCHAIN_URL" "$XNU_LINUX_TOOLCHAIN_SRC"
fi

echo "==> checking out $XNU_LINUX_TOOLCHAIN_REF"
if ! git -C "$XNU_LINUX_TOOLCHAIN_SRC" cat-file -e "$XNU_LINUX_TOOLCHAIN_REF^{commit}" 2>/dev/null; then
    git -C "$XNU_LINUX_TOOLCHAIN_SRC" fetch --depth 1 origin "$XNU_LINUX_TOOLCHAIN_REF"
fi
git -C "$XNU_LINUX_TOOLCHAIN_SRC" checkout --detach "$XNU_LINUX_TOOLCHAIN_REF"

# Project fixes to the toolchain's shims. Applied idempotently so re-running
# this script does not fail on an already-patched checkout.
for p in "$ROOT"/patches/xnu-linux-toolchain/*.patch; do
    [ -e "$p" ] || continue
    if ! git -C "$XNU_LINUX_TOOLCHAIN_SRC" apply --reverse --check "$p" 2>/dev/null; then
        echo "==> applying $(basename "$p")"
        git -C "$XNU_LINUX_TOOLCHAIN_SRC" apply "$p"
    fi
done

echo "==> bootstrapping toolchain into $XNU_LINUX_PREFIX"
# shellcheck disable=SC2086
XNU_LINUX_PREFIX="$XNU_LINUX_PREFIX" JOBS="$JOBS" \
    "$XNU_LINUX_TOOLCHAIN_SRC/bootstrap.sh" \
    --prefix "$XNU_LINUX_PREFIX" --jobs "$JOBS" "${PASSTHROUGH[@]}"

cat <<EOF

Toolchain ready.

  prefix : $XNU_LINUX_PREFIX
  source : $XNU_LINUX_TOOLCHAIN_SRC

Use it in a shell with:

  source "$ROOT/scripts/xnu-env.sh"

EOF
