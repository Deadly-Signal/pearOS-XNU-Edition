#!/usr/bin/env bash
#
# Build the GNU autotools that XNU's Linux toolchain bootstrap needs.
#
# Debian minimal images ship m4 and perl but not autoconf/automake, and the
# XNU bootstrap must not require root. This installs both into a project-local
# prefix and verifies the release tarballs by SHA-256.
#
# Usage:
#   scripts/bootstrap-host-tools.sh [--prefix DIR] [--jobs N]
#
# Environment:
#   XNU_HOST_TOOLS_PREFIX  install prefix (default: <repo>/.toolchain/host-tools)
#   JOBS                   parallel build jobs (default: nproc)
#   TMPDIR                 scratch directory (default: /tmp)
#   XNU_GNU_MIRROR         GNU mirror (default: https://mirrors.kernel.org/gnu)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PREFIX=${XNU_HOST_TOOLS_PREFIX:-$ROOT/.toolchain/host-tools}
JOBS=${JOBS:-$(nproc)}
MIRROR=${XNU_GNU_MIRROR:-https://mirrors.kernel.org/gnu}

AUTOCONF_VERSION=2.72
AUTOCONF_SHA256=ba885c1319578d6c94d46e9b0dceb4014caafe2490e437a0dbca3f270a223f5a
AUTOMAKE_VERSION=1.17
AUTOMAKE_SHA256=8920c1fc411e13b90bf704ef9db6f29d540e76d232cb3b2c9f4dc4cc599bd990

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)
            PREFIX=$2
            shift 2
            ;;
        --jobs)
            JOBS=$2
            shift 2
            ;;
        -h|--help)
            sed -n '2,22p' "$0"
            exit 0
            ;;
        *)
            echo "bootstrap-host-tools.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

need() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "bootstrap-host-tools.sh: missing '$1' — $2" >&2
        exit 1
    fi
}

need curl "install curl"
need tar "install tar"
need make "install make"
need m4 "install m4 (autoconf needs it)"
need perl "install perl (automake needs it)"
need sha256sum "install coreutils"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearos-host-tools.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$PREFIX"

build_gnu() {
    local name=$1 version=$2 sha256=$3
    local tarball="$WORK/$name-$version.tar.xz"
    local log="$WORK/$name.log"

    if "$PREFIX/bin/$name" --version 2>/dev/null | head -1 | grep -q " $version"; then
        echo "==> $name $version already installed in $PREFIX"
        return
    fi

    echo "==> downloading $name $version"
    if [ ! -f "$tarball" ]; then
        curl -fsSL --retry 3 --max-time 180 \
            "$MIRROR/$name/$name-$version.tar.xz" -o "$tarball"
    fi
    printf '%s  %s\n' "$sha256" "$tarball" | sha256sum -c - >/dev/null

    echo "==> building $name $version"
    tar -xf "$tarball" -C "$WORK"
    if ! (
        cd "$WORK/$name-$version"
        ./configure --prefix="$PREFIX"
        make -j"$JOBS"
        make install
    ) >"$log" 2>&1; then
        echo "bootstrap-host-tools.sh: $name build failed; last lines:" >&2
        tail -40 "$log" >&2
        exit 1
    fi
}

build_gnu autoconf "$AUTOCONF_VERSION" "$AUTOCONF_SHA256"

# automake's configure looks for the autoconf we just installed.
export PATH="$PREFIX/bin:$PATH"
build_gnu automake "$AUTOMAKE_VERSION" "$AUTOMAKE_SHA256"

echo
echo "Host tools ready:"
echo "  prefix : $PREFIX"
"$PREFIX/bin/autoconf" --version | head -1
"$PREFIX/bin/automake" --version | head -1
echo
echo "Next: ./scripts/bootstrap-xnu-toolchain.sh"
