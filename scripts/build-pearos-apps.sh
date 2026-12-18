#!/usr/bin/env bash
#
# Cross-build the complete checked-out pearOS-apps inventory on Linux.
# Prefer the upstream BSD recipes; use the original build.sh or the app's
# explicit macOS Makefile target for the remaining source projects.
#
# Usage:
#   scripts/build-pearos-apps.sh [--inventory] [--only APP]
#
# Environment:
#   WINDOWSERVER_OUT       output root shared with the framework builders
#   PEAROS_PD_OUT          PureDarwin package-path manifest
#   PEAROS_DARWIN_SDK      PureDarwin open-source SDK
#   LD64_LLD               Mach-O linker
#   PEAROS_APP_BUILD_LOG_DIR logs (default: $TMPDIR/pearos-userland)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
APP_SRC=$ROOT/third_party/pearOS-apps
OUT=${WINDOWSERVER_OUT:-$ROOT/build/pearos-userland}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
LOG_DIR=${PEAROS_APP_BUILD_LOG_DIR:-${PEAROS_BUILD_LOG_DIR:-${TMPDIR:-/tmp}/pearos-userland}}
INVENTORY=0
ONLY_APP=

usage() {
    cat <<'EOF'
Usage: scripts/build-pearos-apps.sh [--inventory] [--only APP]

Builds each top-level pearOS-apps target using its upstream build-bsd.sh,
build.sh, or explicit macOS Makefile target. It does not run an ISO or VM.

Options:
  --inventory  print the discovered recipe for every app directory
  --only APP   build one target while iterating on a recipe or toolchain issue
  -h, --help   show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --inventory) INVENTORY=1 ;;
        --only)
            [ "$#" -ge 2 ] || { echo "missing value for --only" >&2; exit 2; }
            ONLY_APP=$2
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "build-pearos-apps.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

recipe_for() {
    local app=$1
    case "$app" in
        common) echo 'shared-only' ;;
        # The established desktop builder owns the Dock/Finder/Terminal
        # patch sets; reuse its verified artifacts instead of compiling those
        # apps a second time through their less-complete generic BSD recipes.
        # Darwin uses the sibling Cocoa app for TextEdit and the tested
        # source-built TopBar; loginwindow's macOS session agent is nested.
        dock-cocoa) echo 'existing-app:Dock' ;;
        finder-cocoa) echo 'existing-app:Finder' ;;
        textedit) echo 'variant:textedit-mac' ;;
        terminal) echo 'existing-app:Terminal' ;;
        topbar) echo 'existing:TopBar' ;;
        loginwindow) echo 'nested:session' ;;
        *)
            if [ -f "$APP_SRC/$app/build-bsd.sh" ]; then
                echo 'build-bsd.sh'
            elif [ -f "$APP_SRC/$app/build.sh" ]; then
                echo 'build.sh'
            elif [ -f "$APP_SRC/$app/Makefile" ] &&
                rg -q '(^|[[:space:]])mac:' "$APP_SRC/$app/Makefile"; then
                echo 'Makefile:mac'
            elif [ -f "$APP_SRC/$app/Makefile" ]; then
                echo 'Makefile:no-mac-target'
            else
                echo 'MISSING'
            fi
            ;;
    esac
}

inventory_apps() {
    local app recipe missing=0
    printf '%-32s %s\n' APP RECIPE
    for source in "$APP_SRC"/*; do
        [ -d "$source" ] || continue
        app=${source##*/}
        recipe=$(recipe_for "$app")
        printf '%-32s %s\n' "$app" "$recipe"
        case "$recipe" in
            MISSING|Makefile:no-mac-target) missing=1 ;;
        esac
    done
    return "$missing"
}

if [ "$INVENTORY" = 1 ]; then
    inventory_apps
    exit $?
fi
if [ -n "$ONLY_APP" ]; then
    if [ ! -d "$APP_SRC/$ONLY_APP" ]; then
        echo "build-pearos-apps.sh: unknown app target: $ONLY_APP" >&2
        exit 2
    fi
    if [ "$(recipe_for "$ONLY_APP")" = shared-only ]; then
        echo "build-pearos-apps.sh: $ONLY_APP is shared source, not a build target" >&2
        exit 2
    fi
fi

for required in "$APP_SRC" "$PD_OUT/store-paths.env"; do
    [ -e "$required" ] || {
        echo "build-pearos-apps.sh: missing $required" >&2
        exit 1
    }
done
for variable in PEAROS_DARWIN_SDK LD64_LLD; do
    eval "value=\${$variable:-}"
    [ -n "$value" ] || {
        echo "build-pearos-apps.sh: set $variable first" >&2
        exit 1
    }
done

# shellcheck disable=SC1090
. "$PD_OUT/store-paths.env"
for package in PD_LIBSYSTEM PD_LIBOBJC PD_COREF PD_FOUNDATION \
    PD_COREGRAPHICS PD_CORETEXT PD_ONYX2D PD_APP_FRAMEWORKS PD_APPKIT \
    PD_MESA PD_SECURITY PD_IOKIT PD_SQLITE3 PD_LIBSQLITE3; do
    eval "value=\${$package:-}"
    [ -d "$value" ] || {
        echo "build-pearos-apps.sh: $package is absent from $PD_OUT/store-paths.env" >&2
        exit 1
    }
done

HOST_CLANG=${PEAROS_HOST_CLANG:-$(command -v clang || true)}
command -v "$HOST_CLANG" >/dev/null 2>&1 || {
    echo "build-pearos-apps.sh: host clang not found" >&2
    exit 1
}
command -v llvm-nm >/dev/null 2>&1 || {
    echo "build-pearos-apps.sh: llvm-nm not found" >&2
    exit 1
}

mkdir -p "$OUT/.obj" "$OUT/apps" "$OUT/.obj/apps/include/Cocoa" "$LOG_DIR"
RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)-$$
RUN_OUT=$OUT/.obj/apps-run-$RUN_ID
WORKSPACE=$(mktemp -d "${TMPDIR:-/tmp}/pearos-apps-workspace.XXXXXX")
cleanup_workspace() {
    # SDK headers are copied from read-only Nix outputs; make the private copy
    # removable without changing the store or any pinned upstream checkout.
    chmod -R u+w -- "$WORKSPACE" 2>/dev/null || true
    rm -rf -- "$WORKSPACE"
    # RUN_OUT is this invocation's unpublished result set; logs remain under
    # LOG_DIR if the build fails, so partial Mach-O output is not retained.
    chmod -R u+w -- "$RUN_OUT" 2>/dev/null || true
    rm -rf -- "$RUN_OUT"
}
trap cleanup_workspace EXIT
mkdir -p "$RUN_OUT" "$WORKSPACE/apps"

# Keep the shared SDK overlay as a normal source-controlled header, not an
# inline build-script heredoc. Upstream app sources remain untouched.
install -D -m 0644 "$ROOT/scripts/lib/compat/Cocoa/Cocoa.h" \
    "$OUT/.obj/apps/include/Cocoa/Cocoa.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/Carbon/AppleEventsCompat.h" \
    "$OUT/.obj/apps/include/Carbon/AppleEventsCompat.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/AVFoundation/AVFoundation.h" \
    "$OUT/.obj/apps/include/AVFoundation/AVFoundation.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/AVKit/AVKit.h" \
    "$OUT/.obj/apps/include/AVKit/AVKit.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/CoreImage/CoreImage.h" \
    "$OUT/.obj/apps/include/CoreImage/CoreImage.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/Foundation/NSCache.h" \
    "$OUT/.obj/apps/include/Foundation/NSCache.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/ImageIO/ImageIO.h" \
    "$OUT/.obj/apps/include/ImageIO/ImageIO.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/OSAKit/OSAKit.h" \
    "$OUT/.obj/apps/include/OSAKit/OSAKit.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/UserNotifications/UserNotifications.h" \
    "$OUT/.obj/apps/include/UserNotifications/UserNotifications.h"

# A few SDK/libSystem header combinations omit the standard string prototypes
# used by BSD application sources despite their own <string.h> includes.
cat >"$OUT/.obj/apps/include/pearos-c-string-compat.h" <<'EOF'
#pragma once
#include <string.h>
extern char *strchr(const char *string, int character);
extern char *strcat(char *destination, const char *source);
EOF

link_repo() {
    local name=$1 path=$2
    [ -e "$path" ] || {
        echo "build-pearos-apps.sh: missing source dependency: $path" >&2
        return 1
    }
    ln -s "$path" "$WORKSPACE/$name"
}

# BSD recipes expect the sibling-repository layout documented upstream.
link_repo QuartzCore "$ROOT/third_party/pearOS-QuartzCore"
link_repo CoreText "$ROOT/third_party/pearOS-CoreText"
link_repo IOKit "$ROOT/third_party/pearOS-IOKit"
link_repo darwinator "$ROOT/third_party/pearOS-darwinator"
link_repo SkyLight "$ROOT/third_party/pearOS-SkyLight"
link_repo WindowServer "$ROOT/third_party/pearOS-WindowServer"
link_repo LaunchServices "$ROOT/third_party/pearOS-LaunchServices"
link_repo IconServices "$ROOT/third_party/pearOS-IconServices"

# Keep the SDK source isolated so cross-build-only header adjustments never
# mutate the checked-out upstream submodule.
cp -a "$ROOT/third_party/pearOS-SDK" "$WORKSPACE/SDK"
rm -f "$WORKSPACE/SDK/.git"
git -C "$WORKSPACE/SDK" apply --unidiff-zero \
    "$ROOT/patches/pearOS-apps/0044-sdk-security-header-fallback.patch"

# Recipes resolve their siblings relative to apps/<name>, and several generate
# object files beside their sources. Build against a private copy of the whole
# inventory so neither operation dirties the checked-out upstream source.
cp -a "$APP_SRC/." "$WORKSPACE/apps/"
# The submodule checkout's .git file points back into the parent repository;
# it is meaningless in this generated workspace and must not be propagated.
rm -f "$WORKSPACE/apps/.git"
while IFS= read -r patch || [ -n "$patch" ]; do
    case "$patch" in ''|\#*) continue ;; esac
    patch_path=$ROOT/patches/pearOS-apps/$patch
    [ -f "$patch_path" ] || {
        echo "build-pearos-apps.sh: patch series entry is missing: $patch_path" >&2
        exit 1
    }
    git -C "$WORKSPACE/apps" apply --unidiff-zero "$patch_path"
done < "$ROOT/patches/pearOS-apps/series"

SDK_WORK=${PEAROS_APP_SDK_WORK:-$WORKSPACE/sdk-work}
mkdir -p "$SDK_WORK/sdk/ravyn" "$SDK_WORK/sdk/stubs"
if [ ! -e "$SDK_WORK/sdk/usr" ]; then
    mkdir -p "$SDK_WORK/sdk"
    ln -s "$PEAROS_DARWIN_SDK/usr" "$SDK_WORK/sdk/usr"
fi
# These open headers are the ravynOS Foundation/CoreGraphics API surface used
# by the upstream BSD recipes; copying them lets those recipes apply their
# documented ABI corrections to private generated trees.
if [ ! -d "$SDK_WORK/sdk/ravyn/Foundation" ]; then
    cp -a "$PD_FOUNDATION/usr/include/Foundation" "$SDK_WORK/sdk/ravyn/"
fi
if [ ! -d "$SDK_WORK/sdk/ravyn/CoreGraphics" ]; then
    # PureDarwin's usr/include entry is a relative symlink into its framework;
    # dereference it because this private SDK overlay has a different root.
    cp -aL "$PD_COREGRAPHICS/usr/include/CoreGraphics" "$SDK_WORK/sdk/ravyn/"
fi
if [ ! -d "$SDK_WORK/sdk/ravyn/CoreText" ]; then
    # Make the pinned CoreText API surface available to every BSD recipe, not
    # just Control Center's app-specific include flags.
    cp -aL "$PD_CORETEXT/usr/include/CoreText" "$SDK_WORK/sdk/ravyn/"
fi
if [ ! -d "$SDK_WORK/sdk/ravyn/CoreFoundation" ]; then
    mkdir -p "$SDK_WORK/sdk/ravyn/CoreFoundation"
    cp -a "$PD_COREF/include/." "$SDK_WORK/sdk/ravyn/CoreFoundation/"
fi
if [ ! -e "$SDK_WORK/sdk/include-overlay/CoreFoundation" ] &&
    [ ! -L "$SDK_WORK/sdk/include-overlay/CoreFoundation" ]; then
    # Several upstream BSD C recipes use -nostdinc and expect the framework
    # umbrella header under usr/include. Keep this narrow overlay separate from
    # the SDK and expose only the public CoreFoundation header directory.
    mkdir -p "$SDK_WORK/sdk/include-overlay"
    ln -s ../ravyn/CoreFoundation \
        "$SDK_WORK/sdk/include-overlay/CoreFoundation"
elif [ ! -d "$SDK_WORK/sdk/include-overlay/CoreFoundation" ]; then
    echo "build-pearos-apps.sh: invalid CoreFoundation include overlay in $SDK_WORK" >&2
    exit 1
fi
if [ ! -e "$SDK_WORK/sdk/ravyn/AppKit" ]; then
    ln -s "$PD_APPKIT/usr/include/AppKit" "$SDK_WORK/sdk/ravyn/AppKit"
fi
IOKIT_HEADERS=$ROOT/third_party/PureDarwin/src/Libraries/IOKit/include/IOKit
if [ ! -d "$IOKIT_HEADERS" ]; then
    echo "build-pearos-apps.sh: missing pinned PureDarwin IOKit headers: $IOKIT_HEADERS" >&2
    exit 1
fi
if [ ! -d "$SDK_WORK/sdk/ravyn/IOKit" ]; then
    cp -a "$IOKIT_HEADERS" "$SDK_WORK/sdk/ravyn/"
fi
cp -a "$ROOT/third_party/PureDarwin/src/Libraries/IOKit/include/PDIOKitLib.h" \
    "$SDK_WORK/sdk/ravyn/"
chmod -R u+w "$SDK_WORK/sdk/ravyn"

BSD_TOOLS=$WORKSPACE/bsd-tools
mkdir -p "$BSD_TOOLS"
ln -s "$ROOT/scripts/pearos-bsd-clang.sh" "$BSD_TOOLS/clang"
ln -s "$ROOT/scripts/pearos-bsd-clang.sh" "$BSD_TOOLS/cc"
ln -s "$LD64_LLD" "$BSD_TOOLS/ld64.lld"
for utility in llvm-nm python3; do
    utility_path=$(command -v "$utility" || true)
    [ -z "$utility_path" ] || ln -s "$utility_path" "$BSD_TOOLS/$utility"
done

MAC_TOOLS=$WORKSPACE/mac-tools
mkdir -p "$MAC_TOOLS"
ln -s "$ROOT/scripts/darwin-app-clang.sh" "$MAC_TOOLS/clang"
ln -s "$ROOT/scripts/darwin-app-clang.sh" "$MAC_TOOLS/cc"

build_step() {
    local name=$1
    shift
    local log=$LOG_DIR/app-$name.log
    echo "==> app $name"
    if "$@" >"$log" 2>&1; then
        tail -12 "$log"
    else
        local status=$?
        echo "FAILED: app $name (exit $status); full log: $log" >&2
        tail -100 "$log" >&2
        return "$status"
    fi
}

has_macho_executable() {
    local root=$1 path type
    while IFS= read -r -d '' path; do
        type=$(file -b "$path" 2>/dev/null || true)
        case "$type" in
            'Mach-O 64-bit x86_64 '*) return 0 ;;
        esac
    done < <(
        if command -v fdfind >/dev/null 2>&1; then
            # Build outputs are commonly gitignored; fd otherwise prunes the
            # entire output directory and falsely reports an empty app bundle.
            fdfind --no-ignore --hidden -0 -t f . "$root"
        else
            find "$root" -type f -print0
        fi
    )
    return 1
}

app_count=0
for source in "$APP_SRC"/*; do
    [ -d "$source" ] || continue
    name=${source##*/}
    if [ -n "$ONLY_APP" ] && [ "$name" != "$ONLY_APP" ]; then
        continue
    fi
    recipe=$(recipe_for "$name")
    case "$recipe" in
        shared-only) continue ;;
        MISSING|Makefile:no-mac-target)
            echo "build-pearos-apps.sh: $name has no supported build recipe ($recipe)" >&2
            exit 1
            ;;
    esac

    app_source=$WORKSPACE/apps/$name
    app_out=$RUN_OUT/$name
    mkdir -p "$app_out"
    case "$recipe" in
        variant:*)
            variant=${recipe#variant:}
            build_step "$name" env \
                PATH="$MAC_TOOLS:$PATH" \
                PEAROS_ROOT="$ROOT" \
                PEAROS_HOST_CLANG="$HOST_CLANG" \
                PEAROS_DARWIN_SDK="$PEAROS_DARWIN_SDK" \
                PEAROS_PD_OUT="$PD_OUT" \
                WINDOWSERVER_OUT="$OUT" \
                LD64_LLD="$LD64_LLD" \
                ARCH=x86_64 CC="$ROOT/scripts/darwin-app-clang.sh" \
                sh "$WORKSPACE/apps/$variant/build.sh" "$app_out"
            ;;
        existing:*)
            existing=${recipe#existing:}
            [ -f "$OUT/$existing" ] || {
                echo "build-pearos-apps.sh: $name reuses $OUT/$existing; build the desktop apps first" >&2
                exit 1
            }
            install -m 0755 "$OUT/$existing" "$app_out/$existing"
            ;;
        existing-app:*)
            existing=${recipe#existing-app:}
            [ -f "$OUT/$existing" ] && [ -d "$OUT/$existing.app" ] || {
                echo "build-pearos-apps.sh: $name reuses $OUT/$existing and $OUT/$existing.app; build the desktop apps first" >&2
                exit 1
            }
            install -m 0755 "$OUT/$existing" "$app_out/$existing"
            cp -a "$OUT/$existing.app" "$app_out/"
            ;;
        nested:*)
            build_step "$name" env \
                PATH="$MAC_TOOLS:$PATH" \
                PEAROS_ROOT="$ROOT" \
                PEAROS_HOST_CLANG="$HOST_CLANG" \
                PEAROS_DARWIN_SDK="$PEAROS_DARWIN_SDK" \
                PEAROS_PD_OUT="$PD_OUT" \
                WINDOWSERVER_OUT="$OUT" \
                LD64_LLD="$LD64_LLD" \
                ARCHS='-arch x86_64' \
                sh "$app_source/session/build.sh" "$app_out"
            ;;
        build-bsd.sh)
            build_step "$name" env \
                PATH="$BSD_TOOLS:$PATH" \
                SDK_WORK="$SDK_WORK" \
                PEAROS_HOST_CLANG="$HOST_CLANG" \
                PEAROS_PD_CORETEXT="$PD_CORETEXT" \
                LD64_LLD="$LD64_LLD" \
                LLVM_NM=llvm-nm \
                sh "$app_source/build-bsd.sh" "$app_out"
            ;;
        build.sh)
            build_step "$name" env \
                PATH="$MAC_TOOLS:$PATH" \
                PEAROS_ROOT="$ROOT" \
                PEAROS_HOST_CLANG="$HOST_CLANG" \
                PEAROS_DARWIN_SDK="$PEAROS_DARWIN_SDK" \
                PEAROS_PD_OUT="$PD_OUT" \
                WINDOWSERVER_OUT="$OUT" \
                LD64_LLD="$LD64_LLD" \
                ARCH=x86_64 CC="$ROOT/scripts/darwin-app-clang.sh" \
                DARWIN_CC="$ROOT/scripts/darwin-app-clang.sh" \
                sh "$app_source/build.sh" "$app_out"
            ;;
        Makefile:mac)
            build_step "$name" env \
                PATH="$MAC_TOOLS:$PATH" \
                PEAROS_ROOT="$ROOT" \
                PEAROS_HOST_CLANG="$HOST_CLANG" \
                PEAROS_DARWIN_SDK="$PEAROS_DARWIN_SDK" \
                PEAROS_PD_OUT="$PD_OUT" \
                WINDOWSERVER_OUT="$OUT" \
                LD64_LLD="$LD64_LLD" \
                ARCH=x86_64 CC="$ROOT/scripts/darwin-app-clang.sh" \
                make -C "$app_source" mac
            # The small Makefile targets place their executable in the copied
            # source tree; collect those outputs without copying source files.
            for binary in "$app_source"/*-mac; do
                [ -f "$binary" ] || continue
                install -D -m 0755 "$binary" "$app_out/${binary##*/}"
            done
            ;;
    esac

    if ! has_macho_executable "$app_out"; then
        echo "build-pearos-apps.sh: $name recipe returned success without an x86_64 Mach-O output in $app_out" >&2
        exit 1
    fi
    app_count=$((app_count + 1))
done
if [ "$app_count" -eq 0 ]; then
    echo "build-pearos-apps.sh: no app targets were selected for building" >&2
    exit 1
fi

# Publish each successfully rebuilt target as a clean tree. Merging with cp -a
# leaves stale SDK symlinks/objects behind when an upstream recipe changes its
# output layout; only generated output for this target is replaced.
for built_app in "$RUN_OUT"/*; do
    [ -d "$built_app" ] || continue
    app_name=${built_app##*/}
    previous=$OUT/apps/$app_name
    if [ -e "$previous" ]; then
        chmod -R u+w -- "$previous" 2>/dev/null || true
        rm -rf -- "$previous"
    fi
    mkdir -p "$OUT/apps"
    cp -a "$built_app" "$previous"
done
echo "Built $app_count pearOS app targets."
echo "App outputs: $OUT/apps"
echo "Build logs: $LOG_DIR"
