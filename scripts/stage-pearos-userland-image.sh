#!/usr/bin/env bash
#
# Install a previously verified pearOS userland staging tree into the ext2
# root image. This is image assembly only; it never launches a guest or QEMU.
#
# Usage:
#   scripts/stage-pearos-userland-image.sh --tree DIR --image IMG

set -euo pipefail

TREE=
IMAGE=

usage() {
    cat <<'EOF'
Usage: scripts/stage-pearos-userland-image.sh --tree DIR --image IMG

Copies every regular file, directory, and symbolic link from a staged Darwin
userland tree into an ext2 image using debugfs. The image must already have
enough free space; use ROOTFS_SIZE_MB=auto with build-rootfs.sh to size it.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tree)
            [ "$#" -ge 2 ] || { echo "missing value for --tree" >&2; exit 2; }
            TREE=$2
            shift 2
            ;;
        --image)
            [ "$#" -ge 2 ] || { echo "missing value for --image" >&2; exit 2; }
            IMAGE=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "stage-pearos-userland-image.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$TREE" ] || [ -z "$IMAGE" ] || [ ! -d "$TREE" ] || [ ! -f "$IMAGE" ]; then
    usage >&2
    exit 2
fi
command -v debugfs >/dev/null 2>&1 || {
    echo "stage-pearos-userland-image.sh: debugfs not found (install e2fsprogs)" >&2
    exit 1
}

TREE=$(cd "$TREE" && pwd)
IMAGE=$(cd "$(dirname "$IMAGE")" && pwd)/$(basename "$IMAGE")
COMMANDS=$(mktemp "${TMPDIR:-/tmp}/pearos-userland-image.XXXXXX")
trap 'rm -f "$COMMANDS"' EXIT

debugfs_quote() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '"%s"' "$value"
}

walk_tree() {
    local kind=$1
    if command -v fdfind >/dev/null 2>&1; then
        # The prepared root tree lives under gitignored build/ output.
        fdfind --no-ignore --hidden -0 -t "$kind" . "$TREE"
    else
        case "$kind" in
            d) find "$TREE" -mindepth 1 -type d -print0 ;;
            l) find "$TREE" -mindepth 1 -type l -print0 ;;
            f) find "$TREE" -mindepth 1 -type f -print0 ;;
        esac
    fi
}

# Make parent directories before writing files. Rootfs bootstrap directories
# may already exist; debugfs reports those mkdirs but continues through the
# command file, and every staged payload is replaced by the exact build output.
# Keep one output descriptor open while generating commands; reopening it for
# every staged entry adds avoidable metadata I/O on large app/framework trees.
{
    while IFS= read -r -d '' path; do
        relative=${path#"$TREE"}
        relative=${relative%/}
        [ -n "$relative" ] || continue
        printf 'mkdir %s\n' "$(debugfs_quote "$relative")"
    done < <(walk_tree d | sort -z)

    while IFS= read -r -d '' path; do
        relative=${path#"$TREE"}
        quoted_relative=$(debugfs_quote "$relative")
        printf 'rm %s\n' "$quoted_relative"
        printf 'symlink %s %s\n' \
            "$(debugfs_quote "$relative")" \
            "$(debugfs_quote "$(readlink "$path")")"
    done < <(walk_tree l)

    while IFS= read -r -d '' path; do
        relative=${path#"$TREE"}
        mode=0100644
        if [ -x "$path" ]; then
            mode=0100755
        fi
        quoted_relative=$(debugfs_quote "$relative")
        printf 'rm %s\n' "$quoted_relative"
        printf 'write %s %s\n' \
            "$(debugfs_quote "$path")" "$quoted_relative"
        printf 'sif %s mode %s\n' "$quoted_relative" "$mode"
    done < <(walk_tree f)
} >"$COMMANDS"

DEBUGFS_LOG=$(mktemp "${TMPDIR:-/tmp}/pearos-userland-image-debugfs.XXXXXX")
if ! debugfs -w -f "$COMMANDS" "$IMAGE" >"$DEBUGFS_LOG" 2>&1; then
    echo "stage-pearos-userland-image.sh: debugfs failed; log: $DEBUGFS_LOG" >&2
    tail -100 "$DEBUGFS_LOG" >&2
    exit 1
fi

if rg -n '^(write|symlink|sif):' "$DEBUGFS_LOG" >/dev/null; then
    echo "stage-pearos-userland-image.sh: one or more staged entries failed; log: $DEBUGFS_LOG" >&2
    rg -n '^(write|symlink|sif):' "$DEBUGFS_LOG" >&2
    exit 1
fi

echo "Installed staged Darwin userland from $TREE into $IMAGE"
rm -f "$DEBUGFS_LOG"

# Remind about the embedded pearBoot payload: a stale EFI binary would boot
# the previous root filesystem even though the image was just updated.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EFI=$ROOT/build/pearboot/pearboot.efi
if [ -f "$EFI" ] && [ "$IMAGE" -nt "$EFI" ]; then
    echo "stage-pearos-userland-image.sh: note: $IMAGE is newer than $EFI; rebuild pearBoot (scripts/build-pearboot.sh) before building an ISO" >&2
fi
