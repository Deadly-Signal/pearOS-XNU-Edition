#!/usr/bin/env bash
#
# Fetch the prebuilt Darwin userland from PureDarwin's Nix binary cache.
#
# pearOS does not build libSystem, dyld, libobjc, libc++ or the shells: they are
# Apple-licensed and large. PureDarwin builds them from Apple's open sources and
# publishes the results on its binary cache, so this script *substitutes* them
# (a download of a few MB) instead of building a 60 GB tree. The artifacts are
# x86_64 Mach-O, which is what this kernel loads.
#
# Output: the store paths are printed and recorded in $OUT/store-paths.env, the
# format scripts/stage-darwin-userland.sh reads through PEAROS_PD_STORE.
#
# Requirements: curl and network access. If Nix is missing, setup-nix.sh
# installs the official single-user Nix CLI and enables flakes automatically.
#
# Usage:
#   scripts/fetch-puredarwin-userland.sh [--force]
#   scripts/fetch-puredarwin-userland.sh --check-cache
#
# Return the shell's EX_TEMPFAIL status (75) for cache transport failures so
# callers can retry without confusing them with flake or build configuration
# errors.
#
# Environment:
#   PEAROS_PD_FLAKE   PureDarwin checkout (default: third_party/PureDarwin)
#   PEAROS_PD_OUT     where to write store-paths.env (default: build/darwin-pd)
#   PEAROS_PD_CACHE          preferred binary cache URL
#   PEAROS_PD_UPSTREAM_CACHE PureDarwin Hydra fallback URL

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/scripts/lib/puredarwin-nix-cache.sh"
FLAKE=${PEAROS_PD_FLAKE:-$ROOT/third_party/PureDarwin}
OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
CACHE_URL=$PEAROS_PD_CACHE
FALLBACK_CACHE_URL=$PEAROS_PD_UPSTREAM_CACHE
FORCE=0
CHECK_CACHE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        --check-cache) CHECK_CACHE=1; shift ;;
        -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
        *) echo "fetch-puredarwin-userland.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# Probe each cache endpoint with a hard timeout before asking Nix to resolve the
# flake. Nix's own file transfer retries can otherwise spend many minutes
# behind a stalled proxy or an upstream HTTP 5xx.
probe_cache() {
    local url=$1 body status attempt
    body=$(mktemp "${TMPDIR:-/tmp}/pear-cache.XXXXXX")
    status=000
    for attempt in 1 2; do
        status=$(curl -sS --connect-timeout 5 --max-time 15 -o "$body" \
            -w '%{http_code}' "$url/nix-cache-info" 2>/dev/null) || status=000
        if [ "$status" = 200 ] && rg -q '^StoreDir:' "$body"; then
            rm -f "$body"
            return 0
        fi
        [ "$attempt" = 1 ] && sleep 2
    done
    rm -f "$body"
    CACHE_PROBE_STATUS=$status
    return 1
}

check_cache() {
    local url
    for url in "$CACHE_URL" "$FALLBACK_CACHE_URL"; do
        [ -n "$url" ] || continue
        if probe_cache "$url"; then
            if [ "$url" != "$CACHE_URL" ]; then
                echo "fetch-puredarwin-userland.sh: preferred mirror unavailable; using $url" >&2
            fi
            return 0
        fi
        echo "fetch-puredarwin-userland.sh: cache unavailable: $url/nix-cache-info (HTTP ${CACHE_PROBE_STATUS:-unknown})" >&2
    done
    echo "fetch-puredarwin-userland.sh: PureDarwin binary cache unavailable" >&2
    echo "  Tried the preferred mirror and PureDarwin Hydra." >&2
    echo "  This is a cache outage; retry later or set PEAROS_USERLAND_TARBALL." >&2
    return 75
}

if [ "$CHECK_CACHE" = 1 ]; then
    if ! command -v curl >/dev/null 2>&1; then
        echo "fetch-puredarwin-userland.sh: curl is required for --check-cache" >&2
        exit 1
    fi
    check_cache
    exit $?
fi

ENVFILE=$OUT/store-paths.env
# Keep this list aligned with the package manifest below. Reusing an older
# manifest after a target is added would silently omit that dependency.
REQUIRED_VARS=(
    PD_LIBSYSTEM PD_LIBSYSTEM_UPSTREAM PD_LIBOBJC PD_LIBCXX PD_LIBCXXABI
    PD_BASH PD_ZSH PD_TOYBOX
    PD_COREF PD_FOUNDATION PD_ICU PD_ONYX2D PD_LIBSYSTEM_LINK PD_CORETEXT
    PD_COREGRAPHICS PD_FREETYPE PD_LIBPNG PD_LIBJPEG PD_ZLIB PD_LIBZ_DYLIB
    PD_LIBICONV PD_FONTCONFIG PD_EXPAT PD_MESA PD_LLVM PD_VIRGL_SHIM \
    PD_APP_FRAMEWORKS PD_APPKIT PD_COREDATA PD_COCOA \
    PD_AUDIO_TOOLBOX PD_CARBON PD_COREVIDEO PD_IOSURFACE PD_OPENGL_FRAMEWORK \
    PD_GLU PD_DISK_ARBITRATION PD_SECURITY PD_IOKIT PD_SYSTEM_CONFIGURATION \
    PD_SYMPTOM_REPORTER PD_SQLITE3 PD_LIBSQLITE3
)
paths_current=1
if [ ! -f "$ENVFILE" ]; then
    paths_current=0
else
    for var in "${REQUIRED_VARS[@]}"; do
        if ! rg -q "^${var}=" "$ENVFILE"; then
            paths_current=0
            break
        fi
    done
fi
if [ "$FORCE" != 1 ] && [ "$paths_current" = 1 ]; then
    echo "==> PureDarwin store paths already recorded ($ENVFILE); pass --force to refresh"
    cat "$ENVFILE"
    exit 0
fi

if ! command -v curl >/dev/null 2>&1; then
    echo "fetch-puredarwin-userland.sh: curl not found (needed for cache probe)" >&2
    exit 1
fi
check_cache

# PureDarwin outputs contain absolute /nix/store references. Always use the
# canonical machine-wide store; local per-project stores break those links.
# shellcheck disable=SC1091
. "$ROOT/scripts/lib/nix-toolchain.sh"
NIX=$(find_supported_nix || true)
if [ -z "$NIX" ]; then
    "$ROOT/scripts/setup-nix.sh"
    NIX=$(find_supported_nix || true)
fi
if [ -z "$NIX" ]; then
    echo "fetch-puredarwin-userland.sh: no supported Nix CLI using the shared /nix store" >&2
    exit 1
fi

if [ ! -f "$FLAKE/flake.nix" ]; then
    echo "fetch-puredarwin-userland.sh: no PureDarwin flake at $FLAKE" >&2
    echo "  clone it: git clone --depth 1 https://github.com/PureDarwin/PureDarwin $FLAKE" >&2
    exit 1
fi

mkdir -p "$OUT"
NIX_ROOTS=$OUT/nix-roots
mkdir -p "$NIX_ROOTS"
register_nix_root() {
    local name=$1 path=$2 root=$NIX_ROOTS/$1-$(basename "$2")
    if [ -L "$root" ] && [ "$(readlink -f "$root")" = "$path" ]; then
        return 0
    fi
    nix-store --add-root "$root" --realise "$path" >/dev/null
}

# nix resolves a flake reference relative to the working directory, so this must
# be absolute regardless of how the caller spelled it.
FLAKE=$(cd "$FLAKE" && pwd)

# The flake's package names, mapped to the variable the staging script reads.
# Written out rather than derived: the flake attribute names and the shell
# variable names do not follow one rule.
ATTRS=(
    "pd.x86_64.libSystem:PD_LIBSYSTEM"
    "pd.x86_64.libobjc:PD_LIBOBJC"
    "pd.x86_64.libcxx-dylib:PD_LIBCXX"
    "pd.x86_64.libcxxabi-dylib:PD_LIBCXXABI"
    "pd.x86_64.bash:PD_BASH"
    "pd.x86_64.zsh:PD_ZSH"
    # One multi-call binary with ~90 applets (ls, cat, grep, sed, find, tar,
    # gzip, diff, sort, ...): the toolbox a shell needs without pulling in a
    # separate package per GNU utility.
    "pd.x86_64.toybox:PD_TOYBOX"
    "pd.x86_64.corefoundation:PD_COREF"
    "pd.x86_64.foundation:PD_FOUNDATION"
    "pd.x86_64.icu:PD_ICU"
    "pd.x86_64.onyx2d:PD_ONYX2D"
    # TAPI link stub for source-built Darwin dylibs; the runtime libSystem
    # output is a Mach-O dylib, not a link-time export stub.
    "pd.x86_64.libSystemLink:PD_LIBSYSTEM_LINK"
    "pd.x86_64.coretext:PD_CORETEXT"
    "pd.x86_64.coregraphics:PD_COREGRAPHICS"
    "pd.x86_64.freetype2:PD_FREETYPE"
    "pd.x86_64.libpng:PD_LIBPNG"
    "pd.x86_64.libjpeg:PD_LIBJPEG"
    "pd.x86_64.zlib:PD_ZLIB"
    "pd.x86_64.libzDylib:PD_LIBZ_DYLIB"
    "pd.x86_64.libiconv:PD_LIBICONV"
    "pd.x86_64.fontconfig:PD_FONTCONFIG"
    "pd.x86_64.expat:PD_EXPAT"
    # AppKit's OpenGL public headers forward to Mesa's GL headers.
    "pd.x86_64.mesaNox:PD_MESA"
    # OpenGL.framework re-exports Mesa GL, whose Gallium backend uses LLVM
    # and PureDarwin's XNU virgl client shim.
    "pd.x86_64.llvm:PD_LLVM"
    "pd.x86_64.pdVirglShim:PD_VIRGL_SHIM"
    # Source-built runtime stubs and public headers for the open framework
    # APIs used by the upstream pearOS apps.
    "pd.x86_64.app-frameworks:PD_APP_FRAMEWORKS"
    # Full open AppKit API headers support the broad upstream app inventory.
    "pd.x86_64.appkit:PD_APPKIT"
    # Cocoa's upstream umbrella re-exports CoreData's runtime library.
    "pd.x86_64.coredata:PD_COREDATA"
    # Upstream's open Cocoa umbrella re-exports Foundation, AppKit, and CoreData.
    "pd.x86_64.cocoa:PD_COCOA"
    # AVFoundation's runtime closure includes CoreAudio and CoreVideo.
    "pd.x86_64.audiotoolbox:PD_AUDIO_TOOLBOX"
    # Open HIToolbox/Carbon text-input-source implementation.
    "pd.x86_64.carbon:PD_CARBON"
    "pd.x86_64.corevideo:PD_COREVIDEO"
    "pd.x86_64.iosurface:PD_IOSURFACE"
    "pd.x86_64.openglFrameworkNox:PD_OPENGL_FRAMEWORK"
    "pd.x86_64.gluNox:PD_GLU"
    # DiskArbitration and apps consuming the network/system configuration APIs
    # need PureDarwin's source-built framework at runtime, not just the SDK stub.
    "pd.x86_64.systemConfiguration:PD_SYSTEM_CONFIGURATION"
    "pd.x86_64.symptomReporter:PD_SYMPTOM_REPORTER"
    "pd.x86_64.diskArbitration:PD_DISK_ARBITRATION"
    # Security.framework is needed by Keychain Access and by apps using
    # certificate, identity, authorization, and keychain APIs.
    "pd.x86_64.security:PD_SECURITY"
    # The loginwindow session agent uses the public power-management APIs.
    "pd.x86_64.iokit:PD_IOKIT"
    # Photos uses sqlite3; fetch both the Darwin dylib and upstream headers.
    "pd.x86_64.sqlite:PD_SQLITE3"
    "pd.x86_64.libsqlite3Dylib:PD_LIBSQLITE3"
)

echo "==> substituting from the PureDarwin binary cache"
echo "    preferred cache: $CACHE_URL"
echo "    fallback cache:  $FALLBACK_CACHE_URL"
echo "    (downloads only: these are prebuilt x86_64 Mach-O binaries)"

# Append the signed mirror, official Nix cache, and PureDarwin Hydra without
# overriding system defaults. The mirror's lower cache priority makes it the
# first source for matching PureDarwin paths.
NIX_OPTS=(
    --extra-experimental-features 'nix-command flakes'
    "${PD_NIX_CACHE_NIX_OPTS[@]}"
    --option connect-timeout 10
    --option stalled-download-timeout 60
    --option filetransfer-retry-attempts 3
)
# Write only after every package succeeded: a partial fetch must not replace
# an existing store-paths.env with an incomplete one.
TMPFILE=$(mktemp "$OUT/.store-paths.XXXXXX")
trap 'rm -f "$TMPFILE"' EXIT
NIX_ERROR=$(mktemp "${TMPDIR:-/tmp}/pear-nix.XXXXXX")
trap 'rm -f "$TMPFILE" "$NIX_ERROR"' EXIT
UPSTREAM_LIBSYSTEM=
for entry in "${ATTRS[@]}"; do
    attr=${entry%%:*}
    var=${entry#*:}
    echo "    $attr"
    # Keep failures inside the conditional: with errexit and pipefail, an
    # unguarded command substitution would exit before printing Nix's stderr.
    if ! path=$(
        "$NIX" build --no-link "${NIX_OPTS[@]}" --print-out-paths \
            "$FLAKE#$attr" 2>"$NIX_ERROR" | tail -1
    ); then
        if rg -qi 'HTTP error (408|429|5[0-9][0-9])|curl error:|unable to download .*Timeout was reached' "$NIX_ERROR"; then
            echo "fetch-puredarwin-userland.sh: binary cache temporarily unavailable while fetching $attr" >&2
            tail -40 "$NIX_ERROR" >&2
            exit 75
        fi
        echo "fetch-puredarwin-userland.sh: could not fetch $attr" >&2
        tail -40 "$NIX_ERROR" >&2
        exit 1
    fi
    if [ -z "$path" ]; then
        echo "fetch-puredarwin-userland.sh: could not fetch $attr" >&2
        tail -40 "$NIX_ERROR" >&2
        exit 1
    fi
    case "$path" in
        /nix/store/*) ;;
        *)
            echo "fetch-puredarwin-userland.sh: Nix returned a noncanonical store path: $path" >&2
            echo "  Configure Nix to use its standard /nix/store." >&2
            exit 1
            ;;
    esac
    if [ ! -d "$path" ]; then
        echo "fetch-puredarwin-userland.sh: Nix output is missing from the shared store: $path" >&2
        exit 1
    fi
    if [ "$var" = PD_LIBSYSTEM ]; then
        UPSTREAM_LIBSYSTEM=$path
    fi
    # The store-path manifest is not visible to Nix's garbage collector.
    # Register every active output as a canonical-store GC root so routine
    # nix-collect-garbage runs cannot invalidate this build environment.
    register_nix_root "$var" "$path"
    echo "$var=$path" >> "$TMPFILE"
done
if [ -z "$UPSTREAM_LIBSYSTEM" ]; then
    echo "fetch-puredarwin-userland.sh: upstream libSystem path was not recorded" >&2
    exit 1
fi
# PureDarwin's pinned libnv (src/Libraries/XPC/libnv) aborts on xpc_uuid
# serialization (nvpair_pack_binary asserted NV_TYPE_BINARY only). Every
# launchservicesd reply carries the LaunchServices ASN marker UUID, so
# substitute the libSystem output built from the same pinned revision with the
# tracked libnv and libxpc patches applied (patches/puredarwin/0003-* and 0005-*).
PATCHED_LIBSYSTEM=$(
    PEAROS_PD_FLAKE="$FLAKE" PEAROS_PD_OUT="$OUT" NIX_BIN="$NIX" \
        "$ROOT/scripts/build-puredarwin-patched-libsystem.sh" 2>"$NIX_ERROR" | tail -1
) || {
    echo "fetch-puredarwin-userland.sh: patched libSystem build failed" >&2
    tail -60 "$NIX_ERROR" >&2
    exit 1
}
if [ -z "$PATCHED_LIBSYSTEM" ] || [ ! -f "$PATCHED_LIBSYSTEM/usr/lib/system/libxpc.dylib" ]; then
    echo "fetch-puredarwin-userland.sh: patched libSystem output is incomplete" >&2
    exit 1
fi
register_nix_root PD_LIBSYSTEM "$PATCHED_LIBSYSTEM"
register_nix_root PD_LIBSYSTEM_UPSTREAM "$UPSTREAM_LIBSYSTEM"
SED_TMP=$(mktemp "$OUT/.store-paths.XXXXXX")
sed "s|^PD_LIBSYSTEM=.*|PD_LIBSYSTEM=$PATCHED_LIBSYSTEM|" "$TMPFILE" > "$SED_TMP"
printf 'PD_LIBSYSTEM_UPSTREAM=%s\n' "$UPSTREAM_LIBSYSTEM" >> "$SED_TMP"
mv "$SED_TMP" "$TMPFILE"
mv "$TMPFILE" "$ENVFILE"
rm -f "$NIX_ERROR"
trap - EXIT

echo
echo "store paths recorded in $ENVFILE"
cat "$ENVFILE"
