#!/usr/bin/env bash
#
# Rebuild the pinned PureDarwin Foundation derivation with this repository's
# shared Foundation compatibility fixes, then update the generated manifest.
#
# Usage:
#   scripts/build-patched-puredarwin-foundation.sh --manifest FILE
#
# The source and output stay in the machine-wide Nix store. Only a disposable
# source workspace and derivation JSON are created under TMPDIR.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MANIFEST=

usage() {
    cat <<'EOF'
Usage: scripts/build-patched-puredarwin-foundation.sh --manifest FILE

Applies the tracked Foundation patches to the source used by the pinned
PureDarwin Foundation derivation, rebuilds that derivation in /nix/store, and
atomically updates PD_FOUNDATION in the generated store-path manifest.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --manifest)
            [ "$#" -ge 2 ] || { echo "missing value for --manifest" >&2; exit 2; }
            MANIFEST=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "build-patched-puredarwin-foundation.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$MANIFEST" ] || [ ! -f "$MANIFEST" ]; then
    usage >&2
    exit 2
fi

. "$ROOT/scripts/lib/nix-toolchain.sh"
NIX=$(find_supported_nix) || {
    echo "build-patched-puredarwin-foundation.sh: Nix >= 2.27 using /nix/store is required" >&2
    exit 1
}
NIX_STORE=$(command -v nix-store) || {
    echo "build-patched-puredarwin-foundation.sh: nix-store is required" >&2
    exit 1
}
command -v jq >/dev/null 2>&1 || {
    echo "build-patched-puredarwin-foundation.sh: jq is required" >&2
    exit 1
}

. "$MANIFEST"
if [ -z "${PD_FOUNDATION:-}" ] || [ ! -d "$PD_FOUNDATION" ]; then
    echo "build-patched-puredarwin-foundation.sh: PD_FOUNDATION is absent from $MANIFEST" >&2
    exit 1
fi

DERIVATION=$("$NIX_STORE" -q --deriver "$PD_FOUNDATION")
case "$DERIVATION" in
    /nix/store/*.drv) ;;
    *)
        echo "build-patched-puredarwin-foundation.sh: no input-addressed Foundation derivation for $PD_FOUNDATION" >&2
        exit 1
        ;;
esac
SOURCE=$("$NIX_STORE" -q --binding src "$DERIVATION")
if [ ! -d "$SOURCE/KVC.subproj" ]; then
    echo "build-patched-puredarwin-foundation.sh: derivation source has no KVC.subproj: $SOURCE" >&2
    exit 1
fi
KVC_SOURCE=$SOURCE/KVC.subproj/NSKeyValueCoding.m
FORMATTER_SOURCE=$SOURCE/Formatters.subproj/NSNumberFormatter.m
if [ ! -f "$KVC_SOURCE" ] || [ ! -f "$FORMATTER_SOURCE" ]; then
    echo "build-patched-puredarwin-foundation.sh: required KVC or formatter source is missing from $SOURCE" >&2
    exit 1
fi
# A generated manifest is not itself a GC root; retain the provider it names.
register_foundation_root() {
    local output=$1 root
    local roots
    roots=$(dirname "$MANIFEST")/nix-roots
    mkdir -p "$roots"
    root=$roots/PD_FOUNDATION-$(basename "$output")
    if [ ! -L "$root" ] || [ "$(readlink -f "$root")" != "$output" ]; then
        "$NIX_STORE" --add-root "$root" --realise "$output" >/dev/null
    fi
}
if rg -q '^#define PEAROS_KVC_COLLECTION_OPERATORS_VERSION 2$' "$KVC_SOURCE" &&
    rg -q '^#define PEAROS_NUMBER_FORMATTER_ROUNDING_MODE_VERSION 1$' "$FORMATTER_SOURCE"; then
    register_foundation_root "$PD_FOUNDATION"
    printf 'PureDarwin Foundation already includes pearOS compatibility patches: %s\n' "$PD_FOUNDATION"
    exit 0
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearos-foundation-compat.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
mkdir "$WORK/Foundation"
cp -a --no-preserve=mode "$SOURCE/." "$WORK/Foundation/"

if ! rg -q '^#define PEAROS_KVC_COLLECTION_OPERATORS_VERSION 2$' \
    "$WORK/Foundation/KVC.subproj/NSKeyValueCoding.m"; then
    if rg -q 'static id KVCCollectionOperator' \
        "$WORK/Foundation/KVC.subproj/NSKeyValueCoding.m"; then
        patch --silent --forward --fuzz=0 -p4 -d "$WORK/Foundation" \
            < "$ROOT/patches/PureDarwin/0002-foundation-kvc-collection-operator-corrections.patch"
    else
        patch --silent --forward --fuzz=0 -p4 -d "$WORK/Foundation" \
            < "$ROOT/patches/PureDarwin/0001-foundation-kvc-collection-operators.patch"
    fi
fi
rg -q '^#define PEAROS_KVC_COLLECTION_OPERATORS_VERSION 2$' \
    "$WORK/Foundation/KVC.subproj/NSKeyValueCoding.m" || {
        echo "build-patched-puredarwin-foundation.sh: collection-operator patch was not applied" >&2
        exit 1
    }
if ! rg -q '^#define PEAROS_NUMBER_FORMATTER_ROUNDING_MODE_VERSION 1$' \
    "$WORK/Foundation/Formatters.subproj/NSNumberFormatter.m"; then
    patch --silent --forward --fuzz=0 -p4 -d "$WORK/Foundation" \
        < "$ROOT/patches/PureDarwin/0003-foundation-number-formatter-rounding-mode.patch"
fi
rg -q '^#define PEAROS_NUMBER_FORMATTER_ROUNDING_MODE_VERSION 1$' \
    "$WORK/Foundation/Formatters.subproj/NSNumberFormatter.m" || {
        echo "build-patched-puredarwin-foundation.sh: rounding-mode patch was not applied" >&2
        exit 1
    }

PATCHED_SOURCE=$("$NIX_STORE" --add-fixed --recursive sha256 "$WORK/Foundation")
DERIVATION_JSON=$WORK/foundation.derivation.json
"$NIX" --extra-experimental-features nix-command derivation show "$DERIVATION" |
    jq --arg source "$PATCHED_SOURCE" '
        .derivations | to_entries[0].value
        | .env.src = $source
        | .env.out = ""
        | .inputs.srcs += [($source | split("/")[-1])]
        | .outputs.out = {}
    ' > "$DERIVATION_JSON"
PATCHED_DERIVATION=$("$NIX" --extra-experimental-features nix-command \
    derivation add < "$DERIVATION_JSON")
PATCHED_FOUNDATION=$("$NIX_STORE" --realise "$PATCHED_DERIVATION")
if [ ! -f "$PATCHED_FOUNDATION/usr/lib/libFoundation.dylib" ]; then
    echo "build-patched-puredarwin-foundation.sh: rebuilt Foundation dylib is missing" >&2
    exit 1
fi

register_foundation_root "$PATCHED_FOUNDATION"

# Rewrite only the generated manifest entry, preserving all other cached
# PureDarwin package paths. Use a sibling temporary file for an atomic replace.
MANIFEST_TMP=$(mktemp "$(dirname "$MANIFEST")/.store-paths.XXXXXX")
trap 'rm -rf -- "$WORK"; rm -f -- "${MANIFEST_TMP:-}"' EXIT
found=0
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
        PD_FOUNDATION=*)
            [ "$found" -eq 0 ] || {
                echo "build-patched-puredarwin-foundation.sh: duplicate PD_FOUNDATION entries in $MANIFEST" >&2
                exit 1
            }
            printf 'PD_FOUNDATION=%s\n' "$PATCHED_FOUNDATION" >> "$MANIFEST_TMP"
            found=1
            ;;
        *) printf '%s\n' "$line" >> "$MANIFEST_TMP" ;;
    esac
done < "$MANIFEST"
if [ "$found" -ne 1 ]; then
    echo "build-patched-puredarwin-foundation.sh: PD_FOUNDATION entry disappeared from $MANIFEST" >&2
    exit 1
fi
mv -f -- "$MANIFEST_TMP" "$MANIFEST"

printf 'Patched PureDarwin Foundation: %s\n' "$PATCHED_FOUNDATION"
