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
