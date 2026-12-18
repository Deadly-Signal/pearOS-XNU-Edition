#!/usr/bin/env bash
#
# Resolve every load command in the generated userland against its staged root.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/pearos-userland}
STAGE=${PEAROS_USERLAND_STAGE:-$OUT/stage}
FILE=${FILE:-file}
OBJDUMP=${LLVM_OBJDUMP:-llvm-objdump}

usage() {
    cat <<'EOF'
Usage: scripts/verify-pearos-userland-dependencies.sh [--output DIR] [--stage DIR]

Checks Mach-O load commands in the built userland against its staged root.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --output) [ "$#" -ge 2 ] || exit 2; OUT=$2; shift 2 ;;
        --stage) [ "$#" -ge 2 ] || exit 2; STAGE=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "verify-pearos-userland-dependencies.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

for tool in "$FILE" "$OBJDUMP"; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "verify-pearos-userland-dependencies.sh: required tool not found: $tool" >&2
        exit 1
    }
done
for path in "$OUT" "$STAGE"; do
    [ -d "$path" ] || {
        echo "verify-pearos-userland-dependencies.sh: missing directory: $path" >&2
        exit 1
    }
done

failures=0
checked=0

resolve_rpath() {
    local rpath=$1 binary=$2
    case "$rpath" in
        @loader_path*) printf '%s/%s' "$(dirname "$binary")" "${rpath#@loader_path/}" ;;
        @executable_path*) printf '%s/%s' "$STAGE" "${rpath#@executable_path/}" ;;
        /*) printf '%s%s' "$STAGE" "$rpath" ;;
        *) return 1 ;;
    esac
}

resolve_dependency() {
    local dependency=$1 binary=$2 rpath candidate
    case "$dependency" in
        /*) printf '%s%s' "$STAGE" "$dependency" ;;
        @loader_path/*) printf '%s/%s' "$(dirname "$binary")" "${dependency#@loader_path/}" ;;
        @executable_path/*) printf '%s/%s' "$STAGE" "${dependency#@executable_path/}" ;;
        @rpath/*)
            while IFS= read -r rpath; do
                [ -n "$rpath" ] || continue
                candidate=$(resolve_rpath "$rpath" "$binary") || continue
                candidate=$candidate/${dependency#@rpath/}
                if [ -e "$candidate" ]; then
                    printf '%s' "$candidate"
                    return 0
                fi
            done < <("$OBJDUMP" --macho --rpaths "$binary" 2>/dev/null |
                tail -n +2 | sed 's/^[[:space:]]*//')
            return 1
            ;;
        *) return 1 ;;
    esac
}

verify_binary() {
    local binary=$1 description=$2 kind line dependency resolved weak
    kind=$("$FILE" -b "$binary" 2>/dev/null || true)
    case "$kind" in 'Mach-O '* ) ;; *) return 0 ;; esac
    checked=$((checked + 1))

    while IFS= read -r line; do
        line=${line#"${line%%[![:space:]]*}"}
        case "$line" in ""|"$binary:"*) continue ;; esac
        dependency=${line%% (compatibility version*}
        [ "$dependency" != "$line" ] || continue
        weak=0
        case "$line" in *' (weak)'*|*', weak)'*) weak=1 ;; esac
        resolved=$(resolve_dependency "$dependency" "$binary" || true)
        if [ -z "$resolved" ] || [ ! -e "$resolved" ]; then
            if [ "$weak" = 1 ]; then
                echo "ok: optional weak load absent: $description -> $dependency"
            else
                echo "UNRESOLVED LOAD: $description -> $dependency" >&2
                failures=$((failures + 1))
            fi
        fi
    done < <("$OBJDUMP" --macho --dylibs-used "$binary" 2>/dev/null)
}

verify_tree() {
    local tree=$1 path description
    while IFS= read -r -d '' path; do
        case "$path" in */.obj/*|*/cargo/*) continue ;; esac
        description=${path#"$tree"/}
        verify_binary "$path" "$description"
    done < <(
        if command -v fdfind >/dev/null 2>&1; then
            fdfind --no-ignore --hidden -0 -t f . "$tree"
        else
            find "$tree" -type f -print0
        fi
    )
}

# Only the staged root is a deliverable. The build output also contains
# intentional test fixtures and private SDK/linker intermediates that are not
# copied into the image and may contain build-tree install names.
verify_tree "$STAGE"

if [ "$failures" -ne 0 ]; then
    echo "Mach-O dependency verification failed: $failures unresolved load(s) across $checked binaries." >&2
    exit 1
fi
echo "Mach-O dependency verification passed: $checked binaries resolve against $STAGE."
