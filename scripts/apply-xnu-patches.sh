#!/usr/bin/env bash
#
# Apply this project's XNU patch series to the xnu/ submodule.
#
# The submodule is pinned to Apple's pristine tag. Patches are applied to its
# working tree only; they are never committed to the submodule here. The
# long-term plan is a pearOS fork (see patches/xnu/README.md).
#
# Idempotent: a patch that is already applied is skipped.
#
# Usage:
#   scripts/apply-xnu-patches.sh [--check] [-h|--help]

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHECK=0

while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            CHECK=1
            shift
            ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0
            ;;
        *)
            echo "apply-xnu-patches.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

cd "$ROOT"

applied=0
skipped=0
for p in "$ROOT"/patches/xnu/*.patch; do
    [ -e "$p" ] || continue
    name=$(basename "$p")
    if git -C xnu apply --reverse --check "$p" 2>/dev/null; then
        echo "  [skip] $name (already applied)"
        skipped=$((skipped + 1))
        continue
    fi
    if [ "$CHECK" = 1 ]; then
        if git -C xnu apply --check "$p" 2>/dev/null; then
            echo "  [ok]   $name"
        else
            echo "  [FAIL] $name does not apply" >&2
            exit 1
        fi
        continue
    fi
    git -C xnu apply "$p"
    echo "  [apply] $name"
    applied=$((applied + 1))
done

echo "XNU patches: $applied applied, $skipped already present."
