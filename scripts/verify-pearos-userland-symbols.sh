#!/usr/bin/env bash
#
# Verify the architecture and public symbol tables of the source-built
# pearOS userland outputs before they are copied into the root filesystem.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
STAGE=
DAEMON_LIST=$ROOT/scripts/lib/pearos-daemons.list

usage() {
    cat <<'EOF'
Usage: scripts/verify-pearos-userland-symbols.sh [--output DIR] [--stage DIR]

Checks that the built pearOS applications, daemons, servers, and frameworks
are x86_64 Mach-O files with global symbols and valid executable entry points.
When --stage is supplied, it also verifies every installed Mach-O binary and
its entry point in the staged deliverable.
The static Rust bootstrap binaries use LC_UNIXTHREAD rather than LC_MAIN.
Build the Darwin desktop and daemon targets first. WINDOWSERVER_OUT is the
default scan root; --output selects another build tree.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --output|--root)
            [ "$#" -ge 2 ] || {
                echo "verify-pearos-userland-symbols.sh: $1 requires a directory" >&2
                exit 2
            }
            OUT=$2
            shift 2
            ;;
        --stage)
            [ "$#" -ge 2 ] || {
                echo "verify-pearos-userland-symbols.sh: --stage requires a directory" >&2
                exit 2
            }
            STAGE=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "verify-pearos-userland-symbols.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

NM=${LLVM_NM:-llvm-nm}
FILE=${FILE:-file}
OBJDUMP=${LLVM_OBJDUMP:-llvm-objdump}
command -v "$NM" >/dev/null 2>&1 || {
    echo "verify-pearos-userland-symbols.sh: llvm-nm not found (set LLVM_NM)" >&2
    exit 1
}
command -v "$FILE" >/dev/null 2>&1 || {
    echo "verify-pearos-userland-symbols.sh: file not found (set FILE)" >&2
    exit 1
}
command -v "$OBJDUMP" >/dev/null 2>&1 || {
    echo "verify-pearos-userland-symbols.sh: llvm-objdump not found (set LLVM_OBJDUMP)" >&2
    exit 1
}
if [ -n "$STAGE" ] && [ ! -d "$STAGE" ]; then
    echo "verify-pearos-userland-symbols.sh: staged tree not found: $STAGE" >&2
    exit 1
fi

failures=0

verify_macho() {
    local path=$1
    local description=$2
    local kind headers sections nm_status=0 symbols
    MACHO_SYMBOLS=
    if [ ! -f "$path" ]; then
        echo "MISSING: $description: $path" >&2
        failures=$((failures + 1))
        return
    fi
    if [ "$#" -ge 3 ]; then
        kind=$3
    else
        kind=$("$FILE" -b "$path" 2>/dev/null || true)
    fi
    if [[ "$kind" != 'Mach-O 64-bit x86_64 '* ]]; then
        echo "WRONG FORMAT: $description: $kind" >&2
        failures=$((failures + 1))
        return
    fi
    # Retain one symbol-table read for the caller's entry-point checks too.
    # Capturing first avoids a second llvm-nm process and avoids SIGPIPE on
    # large frameworks when a downstream search finds an early match.
    symbols=$("$NM" -g --defined-only "$path" 2>/dev/null) || nm_status=$?
    MACHO_SYMBOLS=$symbols
    if (( nm_status != 0 )) || ! rg -q '\S' <<<"$symbols"; then
        headers=$("$OBJDUMP" --macho --private-headers "$path" 2>/dev/null || true)
        # Re-export-only umbrella dylibs expose their API through the referenced
        # dylibs, while intentionally empty stub dylibs have no code or symbols.
        # Accept those shapes, but keep rejecting ordinary symbol-less binaries.
        if [[ "$kind" == *"dynamically linked shared library"* ]] &&
            { rg -q 'cmd LC_REEXPORT_DYLIB' <<<"$headers" ||
                { rg -q 'cmd LC_ID_DYLIB' <<<"$headers" &&
                    sections=$("$OBJDUMP" --macho --section-headers "$path" 2>/dev/null) &&
                    awk 'NR > 3 && $3 !~ /^0+$/ { nonempty = 1 } END { exit nonempty }' <<<"$sections"; }; }; then
            echo "ok: $description (x86_64 Mach-O, symbol-free dylib stub/re-export)"
            return
        fi
        echo "NO GLOBAL DEFINITIONS: $description: $path" >&2
        failures=$((failures + 1))
        return
    fi
    echo "ok: $description (x86_64 Mach-O, global symbols present)"
}

verify_executable() {
    local name=$1
    local path=$OUT/$name
    verify_macho "$path" "$name"
    [ -f "$path" ] || return
    if ! rg -q ' _main$' <<<"$MACHO_SYMBOLS"; then
        echo "MISSING ENTRY SYMBOL: $name does not define _main" >&2
        failures=$((failures + 1))
    fi
    if ! "$OBJDUMP" --macho --private-headers "$path" 2>/dev/null |
        rg 'cmd LC_MAIN' >/dev/null; then
        echo "MISSING ENTRY COMMAND: $name has no LC_MAIN entry point" >&2
        failures=$((failures + 1))
    fi
}

verify_bootstrap_executable() {
    local name=$1
    local path=$OUT/bootstrap/bin/$name
    verify_macho "$path" "bootstrap/$name"
    [ -f "$path" ] || return

    # These no_std Rust executables have no `main` symbol or LC_MAIN command:
    # their entry point is encoded directly in the x86_64 thread state.
    if ! rg -q ' __mh_execute_header$' <<<"$MACHO_SYMBOLS"; then
        echo "MISSING MACH-O HEADER SYMBOL: bootstrap/$name" >&2
        failures=$((failures + 1))
    fi
    if ! "$OBJDUMP" --macho --private-headers "$path" 2>/dev/null |
        awk '
            /cmd LC_UNIXTHREAD/ { in_thread = 1; next }
            in_thread && /rip[[:space:]]+0x/ {
                for (i = 1; i < NF; i++) {
                    if ($i == "rip" && $(i + 1) ~ /^0x[0-9a-fA-F]+$/ &&
                        $(i + 1) !~ /^0x0+$/)
                        found = 1
                }
            }
            END { exit !found }
        '; then
        echo "MISSING UNIXTHREAD ENTRY POINT: bootstrap/$name" >&2
        failures=$((failures + 1))
    fi
}

verify_archive_symbols() {
    local path=$1
    shift
    local symbol
    if [ ! -f "$path" ]; then
        echo "MISSING: static library: $path" >&2
        failures=$((failures + 1))
        return
    fi
    for symbol in "$@"; do
        if ! "$NM" -g --defined-only "$path" 2>/dev/null |
            rg " ${symbol}$" >/dev/null; then
            echo "MISSING SYMBOL: $symbol in $path" >&2
            failures=$((failures + 1))
        else
            echo "ok: $symbol"
        fi
    done
}

verify_exports() {
    local path=$1 symbol
    shift
    for symbol in "$@"; do
        if ! "$NM" -g --defined-only "$path" 2>/dev/null |
            awk -v symbol="_$symbol" '$NF == symbol { found = 1 } END { exit !found }'; then
            echo "MISSING EXPORT: $symbol in $path" >&2
            failures=$((failures + 1))
        else
            echo "ok: $symbol in ${path#"$ROOT"/}"
        fi
    done
}

for executable in Dock Finder Terminal TopBar WindowServer launchd notifyd \
    cfprefsd lookuptest pear-console-session pear-framebuffer-test \
    windowserver-smoke appkit-smoke; do
    verify_executable "$executable"
done
for executable in launchd sh pearmount pearnet; do
    verify_bootstrap_executable "$executable"
done

# The daemon build list is the single source of truth for additional d daemons.
while IFS='|' read -r name _; do
    case "$name" in ""|\#*) continue ;; esac
    case "$name" in
        launchd|notifyd|cfprefsd|lookuptest) continue ;;
    esac
    verify_executable "$name"
done < "$DAEMON_LIST"

SERVICES_LIST=$ROOT/scripts/lib/pearos-services.list
while IFS='|' read -r name _repository _plist _image_path kind; do
    case "$name" in ''|\#*) continue ;; esac
    case "$kind" in
        executable)
            verify_executable "$name"
            ;;
        library)
            verify_macho "$OUT/$name" "$name"
            if [ "$name" = libLaunchServicesSupport.dylib ]; then
                exports=$ROOT/third_party/pearOS-LaunchServices/libLaunchServicesSupport/exports.txt
                while IFS= read -r symbol || [ -n "$symbol" ]; do
                    case "$symbol" in ''|\#*) continue ;; esac
                    if ! "$NM" -g --defined-only "$OUT/$name" 2>/dev/null |
                        awk -v symbol="$symbol" '$NF == symbol { found = 1 } END { exit !found }'; then
                        echo "MISSING EXPORT: $symbol in $OUT/$name" >&2
                        failures=$((failures + 1))
                    fi
                done < "$exports"
            fi
            ;;
        *)
            echo "verify-pearos-userland-symbols.sh: unknown service kind '$kind' for $name" >&2
            failures=$((failures + 1))
            ;;
    esac
done < "$SERVICES_LIST"

if [ -n "$STAGE" ]; then
    verify_exports "$STAGE/usr/lib/system/libxpc.dylib" xpc_copy
fi
if [ -f "$OUT/coregraphics-source/usr/lib/libCoreGraphicsObjC.dylib" ]; then
    verify_exports "$OUT/coregraphics-source/usr/lib/libCoreGraphicsObjC.dylib" \
        CGImageGetTypeID CGPreflightPostEventAccess
    if [ -n "$STAGE" ]; then
        verify_exports "$STAGE/usr/lib/libCoreGraphicsObjC.dylib" \
            CGImageGetTypeID CGPreflightPostEventAccess
    fi
fi

for framework in \
    AppKit QuartzCore CoreServices ImageIO UniformTypeIdentifiers InputMethodKit \
    Automator MapKit; do
    binary=$OUT/System/Library/Frameworks/$framework.framework/Versions/A/$framework
    verify_macho "$binary" "$framework.framework"
done

verify_exports "$OUT/System/Library/Frameworks/Automator.framework/Versions/A/Automator" \
    'OBJC_CLASS_$_AMAction' 'OBJC_CLASS_$_AMBundleAction' \
    'OBJC_CLASS_$_AMWorkflow' 'OBJC_CLASS_$_AMWorkflowController'
verify_exports "$OUT/System/Library/Frameworks/MapKit.framework/Versions/A/MapKit" \
    'OBJC_CLASS_$_MKMapView'
for runtime_test in automator-framework-test mapkit-framework-test; do
    verify_macho "$OUT/tests/$runtime_test" "$runtime_test"
    if [ -n "$STAGE" ]; then
        verify_macho "$STAGE/usr/libexec/pearos/$runtime_test" "staged $runtime_test"
    fi
done

imk=System/Library/Frameworks/InputMethodKit.framework/Versions/A/InputMethodKit
verify_exports "$OUT/$imk" 'OBJC_CLASS_$_IMKServer' 'OBJC_CLASS_$_IMKInputController'
if [ -n "$STAGE" ]; then
    verify_macho "$STAGE/usr/lib/libCoreDataObjC.dylib" \
        "staged CoreData runtime"
    cocoa=System/Library/Frameworks/Cocoa.framework/Versions/A/Cocoa
    verify_macho "$STAGE/$cocoa" "staged Cocoa.framework"
    verify_exports "$STAGE/$imk" 'OBJC_CLASS_$_IMKServer' 'OBJC_CLASS_$_IMKInputController'
    verify_macho "$STAGE/System/Library/Input Methods/AinuIM.app/Contents/MacOS/AinuIM" AinuIM
    hitoolbox="$STAGE/System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/HIToolbox"
    verify_macho "$hitoolbox" HIToolbox
    verify_exports "$hitoolbox" TISCreateInputSourceList TISGetInputSourceProperty TISSelectInputSource
fi

skylight=$OUT/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight
verify_macho "$skylight" "SkyLight.framework"
verify_archive_symbols "$OUT/libpearframebuffer.a" \
    _pear_fb_client_open _pear_fb_client_present _pear_hid_client_read

# The list above provides targeted diagnostics for the established desktop and
# service ABI. Also scan every finished Mach-O in the build and, when supplied,
# staged tree so a new manifest target or copied dependency cannot bypass the
# architecture and entry-point checks.
verify_tree() {
    local tree=$1 path description kind
    while IFS= read -r -d '' path; do
        if [ "$tree" = "$OUT" ]; then
            case "$path" in
                */.obj/*|*/cargo/*|*/stage/*|*/bootstrap/bin/*) continue ;;
            esac
        fi
        description=${path#"$tree"/}
        kind=$("$FILE" -b "$path" 2>/dev/null || true)
        case "$kind" in
            'Mach-O '*)
                case "$kind" in
                    'Mach-O 64-bit x86_64 '*) ;;
                    *)
                        echo "WRONG ARCHITECTURE: $description: $kind" >&2
                        failures=$((failures + 1))
                        continue
                        ;;
                esac
                verify_macho "$path" "$description" "$kind"
                case "$kind" in
                    *' dynamic linker'*)
                        if ! rg -q ' __dyld_start$' <<<"$MACHO_SYMBOLS"; then
                            echo "MISSING DYLD ENTRY SYMBOL: $description" >&2
                            failures=$((failures + 1))
                        fi
                        if ! "$OBJDUMP" --macho --private-headers "$path" 2>/dev/null |
                            awk '
                                /cmd LC_UNIXTHREAD/ { in_thread = 1; next }
                                in_thread && /rip[[:space:]]+0x/ {
                                    for (i = 1; i < NF; i++) {
                                        if ($i == "rip" && $(i + 1) ~ /^0x[0-9a-fA-F]+$/ &&
                                            $(i + 1) !~ /^0x0+$/)
                                            found = 1
                                    }
                                }
                                END { exit !found }
                            '; then
                            echo "MISSING DYLD ENTRY COMMAND: $description" >&2
                            failures=$((failures + 1))
                        fi
                        ;;
                    *executable*|*'command '*)
                        if ! rg -q ' _main$' <<<"$MACHO_SYMBOLS"; then
                            echo "MISSING ENTRY SYMBOL: $description does not define _main" >&2
                            failures=$((failures + 1))
                        fi
                        if ! "$OBJDUMP" --macho --private-headers "$path" 2>/dev/null |
                            rg 'cmd LC_MAIN' >/dev/null; then
                            echo "MISSING ENTRY COMMAND: $description has no LC_MAIN entry point" >&2
                            failures=$((failures + 1))
                        fi
                        ;;
                esac
                ;;
        esac
    done < <(
        if command -v fdfind >/dev/null 2>&1; then
            fdfind --no-ignore --hidden -0 -t f . "$tree"
        else
            find "$tree" -type f -print0
        fi
    )
}

verify_tree "$OUT"
if [ -n "$STAGE" ]; then
    echo "Checking staged Mach-O architecture, symbols, and entry points: $STAGE"
    verify_tree "$STAGE"
fi

if [ "$failures" -ne 0 ]; then
    echo "Symbol/architecture verification failed: $failures issue(s)." >&2
    exit 1
fi

echo "Symbol/architecture verification passed."
