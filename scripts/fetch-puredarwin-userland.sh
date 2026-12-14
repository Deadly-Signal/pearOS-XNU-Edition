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
# Requirements: nix with flakes, and network access to hydra.lab004.dev.
#
# Usage:
#   scripts/fetch-puredarwin-userland.sh [--force]
#
# Environment:
#   PEAROS_PD_FLAKE   PureDarwin checkout (default: third_party/PureDarwin)
#   PEAROS_NIX_STORE  store the artifacts land in (default: /nix/store)
#   PEAROS_PD_OUT     where to write store-paths.env (default: build/darwin-pd)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FLAKE=${PEAROS_PD_FLAKE:-$ROOT/third_party/PureDarwin}
STORE=${PEAROS_NIX_STORE:-/nix/store}
OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "fetch-puredarwin-userland.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if ! command -v nix >/dev/null 2>&1; then
    echo "fetch-puredarwin-userland.sh: nix not found" >&2
    echo "  install it from https://nixos.org/download (flakes enabled)" >&2
    exit 1
fi

if [ ! -f "$FLAKE/flake.nix" ]; then
    echo "fetch-puredarwin-userland.sh: no PureDarwin flake at $FLAKE" >&2
    echo "  clone it: git clone --depth 1 https://github.com/PureDarwin/PureDarwin $FLAKE" >&2
    exit 1
fi

ENVFILE=$OUT/store-paths.env
if [ "$FORCE" != 1 ] && [ -f "$ENVFILE" ]; then
    echo "==> PureDarwin store paths already recorded ($ENVFILE); pass --force to refresh"
    cat "$ENVFILE"
    exit 0
fi

mkdir -p "$OUT"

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
)

echo "==> substituting from the PureDarwin binary cache"
echo "    (downloads only: these are prebuilt x86_64 Mach-O binaries)"

# --option on the command line works for an untrusted user, unlike a substituter
# in nix.conf, which Nix ignores unless the user is trusted. Only the PureDarwin
# cache and the standard Nix cache are both explicitly named.
NIX_OPTS=(
    --extra-experimental-features 'nix-command flakes'
    --option substituters 'https://cache.nixos.org https://hydra.lab004.dev'
    --option trusted-public-keys 'hydra.lab004.dev-1:gPXVaEarmWgIFDuqmpf+9gXetBCC9jxzkZg+CZ8cC+M='
 )
# The default Nix store uses the configured daemon. An absolute --store
# argument denotes a rooted local store, not the daemon's /nix/store path.
if [ "$STORE" != /nix/store ]; then
    NIX_OPTS+=(--store "$STORE")
fi

: > "$ENVFILE"
for entry in "${ATTRS[@]}"; do
    attr=${entry%%:*}
    var=${entry#*:}
    echo "    $attr"
    path=$(nix build --no-link "${NIX_OPTS[@]}" --print-out-paths "$FLAKE#$attr" 2>/dev/null | tail -1)
    # The path Nix prints is the store path *inside* $STORE; with a custom
    # --store it is not literally $path on this filesystem.
    if [ -z "$path" ]; then
        echo "fetch-puredarwin-userland.sh: could not fetch $attr" >&2
        exit 1
    fi
    # A custom --store is a different root: /nix/store/<hash>-name there is
    # $STORE/nix/store/<hash>-name on the host. Record the real location so the
    # staging script can read the files.
    local_path=${path/#\/nix\/store/$STORE/nix/store}
    if [ -d "$local_path" ]; then
        path=$local_path
    fi
    echo "$var=$path" >> "$ENVFILE"
done

echo
echo "store paths recorded in $ENVFILE"
cat "$ENVFILE"
