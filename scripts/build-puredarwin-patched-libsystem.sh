#!/usr/bin/env bash
#
# Build PureDarwin libSystem with the tracked libnv and libxpc fixes applied.
#
# PureDarwin's vendored FreeBSD libnv (src/Libraries/XPC/libnv) serializes
# UUID entries by packing them through nvpair_pack_binary(), whose assert only
# accepted NV_TYPE_BINARY. Any XPC dictionary carrying an xpc_uuid (the
# LaunchServices ASN marker dictionary every launchservicesd reply includes)
# therefore aborted the daemon the first time it was sent.
#
# The patch is applied to a temporary worktree of the pinned PureDarwin commit
# and only the libSystem output is built and cached in /nix/store. This keeps
# third_party/PureDarwin unmodified while giving every build (local and CI)
# the same patched runtime.
#
# Usage:
#   scripts/build-puredarwin-patched-libsystem.sh [--print-only]
#
# Environment:
#   PEAROS_PD_FLAKE   PureDarwin checkout (default: third_party/PureDarwin)
#   PEAROS_PD_OUT     manifest/cache directory (default: build/darwin-pd)
#   NIX_BIN           supported Nix CLI override

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/scripts/lib/puredarwin-nix-cache.sh"
FLAKE=${PEAROS_PD_FLAKE:-$ROOT/third_party/PureDarwin}
OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
PATCHES=(
    "$ROOT/patches/puredarwin/0003-libnv-uuid-serialization.patch"
    "$ROOT/patches/puredarwin/0005-xpc-copy-and-array-ownership.patch"
)
# Keep early stderr diagnostics out of normal images and their cache.
CACHE=$OUT/patched-libsystem.path
if [[ ${PEAROS_DYLD_STARTUP_TRACE:-0} == 1 ]]; then
    PATCHES+=("$ROOT/patches/puredarwin/0010-dyld4-startup-trace.patch")
    CACHE=$OUT/traced-libsystem.path
fi

for PATCH in "${PATCHES[@]}"; do
    if [ ! -f "$PATCH" ]; then
        echo "build-puredarwin-patched-libsystem.sh: missing $PATCH" >&2
        exit 1
    fi
done
if [ ! -f "$FLAKE/flake.nix" ]; then
    echo "build-puredarwin-patched-libsystem.sh: missing PureDarwin flake at $FLAKE" >&2
    exit 1
fi

# shellcheck disable=SC1091
. "$ROOT/scripts/lib/nix-toolchain.sh"
NIX=$(find_supported_nix || true)
if [ -z "$NIX" ]; then
    echo "build-puredarwin-patched-libsystem.sh: Nix >= 2.27 using /nix/store is required" >&2
    exit 1
fi

FLAKE_ABS=$(cd "$FLAKE" && pwd)
REV=$(git -C "$FLAKE_ABS" rev-parse HEAD)
PATCH_HASH=$(sha256sum "${PATCHES[@]}" | awk '{ print $1 }' | sha256sum | awk '{ print $1 }')
KEY="$REV:$PATCH_HASH"

mkdir -p "$OUT"
if [ -f "$CACHE" ]; then
    cached_key=$(sed -n '1s/^key=//p' "$CACHE")
    cached_path=$(sed -n '2s/^path=//p' "$CACHE")
    if [ "$cached_key" = "$KEY" ] && [ -n "$cached_path" ] &&
        [ -f "$cached_path/usr/lib/libSystem.B.dylib" ] &&
        [ -f "$cached_path/usr/lib/system/libxpc.dylib" ]; then
        echo "==> Using cached patched PureDarwin libSystem: $cached_path"
        printf '%s\n' "$cached_path"
        exit 0
    fi
fi

WORKROOT=$(mktemp -d "${TMPDIR:-/tmp}/pearos-pd-patch.XXXXXX")
WORKTREE=$WORKROOT/pd
cleanup() {
    if [ -d "$WORKTREE" ]; then
        rm -rf "$WORKTREE"
        git -C "$FLAKE_ABS" worktree prune >/dev/null 2>&1 || true
    fi
    rm -rf "$WORKROOT"
}
trap cleanup EXIT

git -C "$FLAKE_ABS" worktree add --detach "$WORKTREE" "$REV" >/dev/null
# The flake takes corecrypto from ./external/corecrypto as a path input. Reuse
# the already-checked-out submodule from the main checkout instead of cloning
# it again (works on offline/CI runners alike). Drop the worktree git links:
# evaluating the checkout as a plain path avoids libgit2 resolving submodule
# gitdirs that point back into the main repository.
if [ -d "$FLAKE_ABS/external/corecrypto" ]; then
    rm -rf "$WORKTREE/external/corecrypto"
    mkdir -p "$WORKTREE/external/corecrypto"
    cp -a "$FLAKE_ABS/external/corecrypto/." "$WORKTREE/external/corecrypto/"
    rm -rf "$WORKTREE/external/corecrypto/.git"
fi
rm -f "$WORKTREE/.git"
for PATCH in "${PATCHES[@]}"; do
    if ! patch --dry-run --silent --fuzz=0 -p1 -d "$WORKTREE" < "$PATCH"; then
        echo "build-puredarwin-patched-libsystem.sh: patch does not apply at $REV" >&2
        exit 1
    fi
    patch --silent --forward --fuzz=0 -p1 -d "$WORKTREE" < "$PATCH"
done

echo "==> Building patched PureDarwin libSystem from $REV" >&2
PATCHED=$("$NIX" build --no-link --print-out-paths \
    --extra-experimental-features 'nix-command flakes' \
    "${PD_NIX_CACHE_NIX_OPTS[@]}" \
    "$WORKTREE#pd.x86_64.libSystem" | tail -1)
if [ -z "$PATCHED" ] || [ ! -f "$PATCHED/usr/lib/system/libxpc.dylib" ]; then
    echo "build-puredarwin-patched-libsystem.sh: patched libSystem output is incomplete" >&2
    exit 1
fi

printf 'key=%s\npath=%s\n' "$KEY" "$PATCHED" > "$CACHE"
printf '%s\n' "$PATCHED"
