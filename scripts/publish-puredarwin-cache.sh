#!/usr/bin/env bash
#
# Publish pinned PureDarwin outputs and their closures as a signed Nix cache.
# The upload is limited to one explicit OSS prefix and never deletes objects.
#
# Usage:
#   PEAROS_PD_CACHE_OSS_URL=oss://bucket/nix-cache/ \
#     scripts/publish-puredarwin-cache.sh [--dry-run]
#
# Environment:
#   PEAROS_PD_OUT                  manifest directory (default: build/darwin-pd)
#   PEAROS_PD_FLAKE                PureDarwin checkout (default: third_party/PureDarwin)
#   PEAROS_PD_CACHE_OSS_URL        required OSS destination ending in /nix-cache/
#   PEAROS_PD_CACHE_SIGNING_KEY    private key (default: XDG Nix config directory)
#   PEAROS_PD_CACHE_STAGE_PARENT   staging and Nix temp filesystem (default: /var/tmp)
#
# Keep the private signing key outside the repository. Only its public key is
# tracked in scripts/lib/puredarwin-cache-public-key.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
PD_FLAKE=${PEAROS_PD_FLAKE:-$ROOT/third_party/PureDarwin}
OSS_DEST=${PEAROS_PD_CACHE_OSS_URL:-}
CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}
SIGNING_KEY=${PEAROS_PD_CACHE_SIGNING_KEY:-$CONFIG_HOME/nix/pearos-pd-cache.sec}
STAGE_PARENT=${PEAROS_PD_CACHE_STAGE_PARENT:-/var/tmp}
DRY_RUN=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        -h|--help)
            sed -n '2,23p' "$0"
            exit 0
            ;;
        *) echo "publish-puredarwin-cache.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

if [[ ! "$OSS_DEST" =~ ^oss://[^/]+/nix-cache/$ ]]; then
    echo "publish-puredarwin-cache.sh: set PEAROS_PD_CACHE_OSS_URL to a bucket-root prefix ending in /nix-cache/" >&2
    exit 2
fi

ENVFILE=$PD_OUT/store-paths.env
if [ ! -f "$ENVFILE" ]; then
    echo "publish-puredarwin-cache.sh: missing $ENVFILE; fetch the PureDarwin outputs first" >&2
    exit 1
fi
if [ ! -f "$SIGNING_KEY" ]; then
    echo "publish-puredarwin-cache.sh: missing private cache signing key: $SIGNING_KEY" >&2
    echo "  Generate it with nix-store --generate-binary-cache-key pearos-pd-cache-1 <secret-file> <public-file>" >&2
    exit 1
fi
if ! command -v ossutil >/dev/null 2>&1; then
    echo "publish-puredarwin-cache.sh: ossutil is required" >&2
    exit 1
fi

# shellcheck disable=SC1091
. "$ROOT/scripts/lib/nix-toolchain.sh"
NIX=$(find_supported_nix || true)
if [ -z "$NIX" ]; then
    echo "publish-puredarwin-cache.sh: Nix >= 2.27 using /nix/store is required" >&2
    exit 1
fi

if [ ! -d "$STAGE_PARENT" ] || [ ! -w "$STAGE_PARENT" ]; then
    echo "publish-puredarwin-cache.sh: staging directory is not writable: $STAGE_PARENT" >&2
    exit 1
fi

roots=()
upstream_libsystem=
while IFS='=' read -r name path; do
    case "$name" in
        PD_*)
            if [ -z "$path" ] || [[ "$path" != /nix/store/* ]] || [ ! -d "$path" ]; then
                echo "publish-puredarwin-cache.sh: invalid $name store path: $path" >&2
                exit 1
            fi
            roots+=("$path")
            if [ "$name" = PD_LIBSYSTEM_UPSTREAM ]; then
                upstream_libsystem=$path
            fi
            ;;
    esac
done < "$ENVFILE"

# Resolve the unpatched upstream libSystem output too. The fetched manifest
# records it explicitly; this fallback supports older manifests without
# building the flake output.
if [ -z "$upstream_libsystem" ]; then
    if [ ! -f "$PD_FLAKE/flake.nix" ]; then
        echo "publish-puredarwin-cache.sh: missing PureDarwin flake at $PD_FLAKE" >&2
        exit 1
    fi
    upstream_libsystem=$(
        "$NIX" eval --raw --extra-experimental-features 'nix-command flakes' \
            "$PD_FLAKE#pd.x86_64.libSystem.outPath"
    )
    if [[ "$upstream_libsystem" != /nix/store/* ]] || [ ! -d "$upstream_libsystem" ]; then
        echo "publish-puredarwin-cache.sh: pinned upstream libSystem is not in the local Nix store" >&2
        echo "  Fetch the PureDarwin package manifest before publishing." >&2
        exit 1
    fi
    roots+=("$upstream_libsystem")
fi

if [ "${#roots[@]}" -lt 2 ]; then
    echo "publish-puredarwin-cache.sh: no PureDarwin output roots were found in $ENVFILE" >&2
    exit 1
fi

echo "==> PureDarwin cache mirror plan"
echo "    output roots, including patched and upstream libSystem: ${#roots[@]}"
echo "    OSS destination: $OSS_DEST"
echo "    signing key: $SIGNING_KEY"
if [ "$DRY_RUN" = 1 ]; then
    exit 0
fi

WORKROOT=$(mktemp -d "$STAGE_PARENT/pearos-pd-publish.XXXXXX")
STAGE=$WORKROOT/cache
UPLOAD_LOG_DIR=$WORKROOT/ossutil-output
cleanup() {
    rm -rf "$WORKROOT"
}
trap cleanup EXIT
mkdir -p "$STAGE" "$UPLOAD_LOG_DIR"

echo "==> checking the local closure and available staging space"
"$NIX" path-info --extra-experimental-features 'nix-command flakes' \
    --json --recursive "${roots[@]}" > "$WORKROOT/closure.json"
python3 - "$WORKROOT/closure.json" "$STAGE_PARENT" <<'PY'
import json
import shutil
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    closure = json.load(source)

nar_bytes = sum(path["narSize"] for path in closure.values())
largest_nar = max(path["narSize"] for path in closure.values())
free_bytes = shutil.disk_usage(sys.argv[2]).free
minimum = nar_bytes + largest_nar + nar_bytes // 20
print(f"    paths: {len(closure)}")
print(f"    serialized NAR data: {nar_bytes / 1024**3:.2f} GiB")
print(f"    largest individual NAR: {largest_nar / 1024**3:.2f} GiB")
print(f"    free staging space: {free_bytes / 1024**3:.2f} GiB")
if free_bytes < minimum:
    print("publish-puredarwin-cache.sh: insufficient staging space (need closure size, one largest NAR, and 5% headroom)", file=sys.stderr)
    raise SystemExit(1)
PY

KEY_URI=$(
    python3 - "$SIGNING_KEY" <<'PY'
import sys
from urllib.parse import quote

print(quote(sys.argv[1], safe="/:"))
PY
)

echo "==> serializing and signing PureDarwin output closures"
TMPDIR="$WORKROOT" "$NIX" copy --extra-experimental-features 'nix-command flakes' \
    --to "file://$STAGE?secret-key=$KEY_URI" "${roots[@]}"

# Nix creates this metadata file. Give immutable store objects a long TTL while
# keeping the small cache configuration short-lived.
cat > "$STAGE/nix-cache-info" <<'EOF'
StoreDir: /nix/store
WantMassQuery: 1
Priority: 10
EOF

shopt -s nullglob
narinfos=("$STAGE"/*.narinfo)
narinfo_count=${#narinfos[@]}
if [ "$narinfo_count" -eq 0 ]; then
    echo "publish-puredarwin-cache.sh: Nix generated no narinfo files" >&2
    exit 1
fi
signed_count=0
for narinfo in "${narinfos[@]}"; do
    if rg -q '^Sig: pearos-pd-cache-1:' "$narinfo"; then
        signed_count=$((signed_count + 1))
    fi
done
if [ "$signed_count" -ne "$narinfo_count" ]; then
    echo "publish-puredarwin-cache.sh: only $signed_count of $narinfo_count narinfos carry the mirror signature" >&2
    exit 1
fi
echo "    signed NAR metadata entries: $signed_count"
du -sh "$STAGE"

echo "==> uploading only to the configured OSS prefix (no deletes or ACL changes)"
# Publish the metadata index last so a first-time cache is not advertised before
# all referenced NARs and narinfos are present.
mv "$STAGE/nix-cache-info" "$WORKROOT/nix-cache-info"
ossutil cp "$STAGE/" "$OSS_DEST" --recursive --update --disable-ignore-error \
    --meta='Cache-Control:public,max-age=31536000,immutable' \
    --output-dir="$UPLOAD_LOG_DIR"
ossutil cp "$WORKROOT/nix-cache-info" "$OSS_DEST" --force --disable-ignore-error \
    --meta='Cache-Control:public,max-age=300' \
    --output-dir="$UPLOAD_LOG_DIR"

echo "==> uploaded $narinfo_count signed Nix store paths"
