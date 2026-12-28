#!/usr/bin/env bash
#
# Build the core pearOS BSD Dock, Cocoa Finder, TopBar and Terminal for the
# source-built Darwin GUI stack. The unified userland build adds the other
# pinned application targets afterward; Dock skips any bundle absent at launch.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
APP_SRC=$ROOT/third_party/pearOS-apps
SDK=${PEAROS_DARWIN_SDK:?set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK}
SDK=$(cd "$SDK" && pwd)
VERSION=${PEAROS_DARWIN_MIN_VERSION:-26.5}

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi

for name in LIBSYSTEM LIBOBJC COREF FOUNDATION COREGRAPHICS CORETEXT ONYX2D; do
    eval "path=\${PD_$name:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-desktop-apps.sh: missing PD_$name (fetch the PureDarwin userland first)" >&2
        exit 1
    fi
done

if [ -n "${PEAROS_ONYX2D_ROOT:-}" ]; then
    PD_ONYX2D=$PEAROS_ONYX2D_ROOT
fi
if [ -n "${PEAROS_COREGRAPHICS_ROOT:-}" ]; then
    PD_COREGRAPHICS=$PEAROS_COREGRAPHICS_ROOT
else
    PD_COREGRAPHICS=$OUT/coregraphics-source
fi
# An implicit int return truncates the socket tap source pointer on x86_64.
if ! rg -q CGEventTapCreateRunLoopSource "$PD_COREGRAPHICS/usr/include/CoreGraphics/CGEvent.h"; then
    echo "Build the CoreGraphics overlay with socket event taps first" >&2
    exit 1
fi
if [ -z "${PD_CORETEXT:-}" ]; then
    PD_CORETEXT=$PD_COREGRAPHICS
fi

for required in \
    "$APP_SRC/dock-cocoa/main.m" \
    "$APP_SRC/finder-cocoa/main.m" \
    "$APP_SRC/topbar/TopBar.m" \
    "$APP_SRC/terminal/src/main.m" \
    "$OUT/System/Library/Frameworks/AppKit.framework/Versions/A/AppKit" \
    "$OUT/System/Library/Frameworks/QuartzCore.framework/Versions/A/QuartzCore" \
    "$OUT/System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices" \
    "$OUT/System/Library/Frameworks/ImageIO.framework/Versions/A/ImageIO" \
    "$OUT/System/Library/Frameworks/UniformTypeIdentifiers.framework/Versions/A/UniformTypeIdentifiers"; do
    if [ ! -e "$required" ]; then
        echo "build-desktop-apps.sh: missing $required; build the desktop frameworks and dependencies first" >&2
        exit 1
    fi
done

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)
RES=$("$CC" -print-resource-dir)/include

FRAMEWORKS=$OUT/System/Library/Frameworks
COREGRAPHICS_FRAMEWORKS=$PD_COREGRAPHICS/System/Library/Frameworks
CORETEXT_FRAMEWORKS=$PD_CORETEXT/System/Library/Frameworks
ONYX2D_FRAMEWORKS=$PD_ONYX2D/System/Library/Frameworks
FOUNDATION_FRAMEWORKS=$PD_FOUNDATION/System/Library/Frameworks
COREF_FRAMEWORKS=$PD_COREF/System/Library/Frameworks
OBJ=$OUT/.obj/desktop-apps
LOG=$OBJ/build.log

mkdir -p "$OBJ/dock" "$OBJ/finder" "$OBJ/terminal" "$OBJ/topbar"
: > "$LOG"

# Apply the port in a private tree, including Finder's quoted compat headers.
overlay=$ROOT/patches/pearOS-apps/0018-darwin-window-and-finder.patch
worktree=$(mktemp -d "${TMPDIR:-/tmp}/pearos-apps.XXXXXX")
trap 'rm -rf "$worktree"' EXIT
cp -R "$APP_SRC/dock-cocoa" "$APP_SRC/finder-cocoa" "$worktree/"
git -C "$worktree" init -q
git -C "$worktree" add finder-cocoa/FCFileOps.m finder-cocoa/FCEntry.m dock-cocoa/DockHover.m dock-cocoa/DockController.m dock-cocoa/DockModel.m dock-cocoa/DockPrefs.m dock-cocoa/DockView.m
for component in terminal controlcenter-cocoa topbar; do
    ln -s "$APP_SRC/$component" "$worktree/$component"
done
if ! git -C "$worktree" apply --reverse --check "$overlay" 2>/dev/null; then
    git -C "$worktree" apply "$overlay"
fi
git -C "$worktree" apply --3way "$ROOT/patches/pearOS-apps/0076-dock-hover-and-magnification.patch"
git -C "$worktree" apply --3way "$ROOT/patches/pearOS-apps/0077-dock-magnify-quality-and-bar.patch"
git -C "$worktree" apply --3way "$ROOT/patches/pearOS-apps/0117-dock-apply-running-snapshot.patch"
APP_SRC=$worktree

BASE_FLAGS=(
    --target=x86_64-apple-macosx"$VERSION" "-mmacosx-version-min=$VERSION"
    -isysroot "$SDK" -O2 -fblocks -fobjc-exceptions
    -Wno-everything -Wno-availability -Wno-nullability-completeness
    -DPEAROS_CORETEXT_OBJC_TYPES=1 -DPEAROS_COREGRAPHICS_OBJC_TYPES=1
    -DCORETEXT_INSIDE_BUILD=1
    -isystem "$RES"
    -I"$ROOT/src/display/include"
    -I"$ROOT/src/display/compat"
    -I"$APP_SRC"
    -I"$ROOT/third_party/pearOS-QuartzCore/include"
    -I"$PD_LIBSYSTEM/usr/include"
    -I"$ROOT/third_party/PureDarwin/src/Libraries/XPC/notify"
    -I"$PD_COREF/usr/include"
    -I"$PD_FOUNDATION/usr/include"
    -I"$PD_COREGRAPHICS/usr/include"
    -I"$PD_CORETEXT/usr/include"
    -I"$PD_ONYX2D/usr/include"
    -I"$ROOT/third_party/PureDarwin/src/Libraries/CoreServices/include"
    -I"$ROOT/third_party/PureDarwin/src/Frameworks/ImageIO"
    -F"$FRAMEWORKS"
    -F"$COREGRAPHICS_FRAMEWORKS"
    -F"$CORETEXT_FRAMEWORKS"
    -F"$ONYX2D_FRAMEWORKS"
    -F"$FOUNDATION_FRAMEWORKS"
    -F"$COREF_FRAMEWORKS"
)

LINK_FLAGS=(
    -arch x86_64 -platform_version macos "$VERSION" "$VERSION"
    -syslibroot "$SDK" -undefined dynamic_lookup
    -F"$FRAMEWORKS"
    -F"$COREGRAPHICS_FRAMEWORKS"
    -F"$CORETEXT_FRAMEWORKS"
    -F"$ONYX2D_FRAMEWORKS"
    -F"$FOUNDATION_FRAMEWORKS"
    -F"$COREF_FRAMEWORKS"
    -L"$PD_LIBSYSTEM/usr/lib"
    -L"$PD_LIBSYSTEM/usr/lib/system"
    -L"$PD_LIBOBJC/usr/lib"
    -L"$PD_COREF/usr/lib"
    -L"$PD_FOUNDATION/usr/lib"
    -L"$PD_COREGRAPHICS/usr/lib"
    -L"$PD_CORETEXT/usr/lib"
    -L"$PD_ONYX2D/usr/lib"
    -L"$SDK/usr/lib"
)
RUNTIME_LIBS=(
    "$PD_LIBOBJC/usr/lib/libobjc.A.dylib"
    "$PD_LIBSYSTEM/usr/lib/libSystem.B.dylib"
)

compile_dock() {
    # Keep the Dock-only changes separate from Finder's shared icon source.
    local src=$APP_SRC/dock-cocoa work=$worktree/dock-build
    cp -R "$src" "$work"
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0019-dock-release-skylight-regions.patch"
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0024-dock-local-png-icons.patch"
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0026-dock-prefer-bundled-png-icons.patch"
    # Decode local icon artwork once at the tile's pixel size. The previous
    # pass held 1024 px CGImages in every Dock/CALayer tile, which made each
    # software composite of the Dock rescale a megapixel image in emulation.
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0065-dock-decode-icons-at-tile-size.patch"
    # Reuse decoded thumbnails across Dock layer rebuilds on app launch/quit.
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0066-dock-cache-decoded-icons.patch"
    # Coalesce all tile icon commits into a single compositor flush per batch.
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0067-dock-batch-icon-applies.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0005-dock-use-staged-pearos-wallpaper.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0013-dock-log-loaded-wallpaper.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0017-dock-startup-stage-diagnostics.patch"
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0014-dock-log-tile-centres.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0015-dock-startup-diagnostics.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0006-dock-type-nsnumber-port-values.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0007-dock-bridge-puredarwin-ctfont-release.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0008-dock-type-nsnumber-space-identifiers.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0009-dock-use-socket-event-tap-source.patch"
    patch --silent --forward -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0025-dock-redraw-layer-updates.patch"
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0046-dock-backing-damage.patch"
    patch --silent --forward --fuzz=0 -p2 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0047-dock-alea-byte-search.patch"
    patch --batch --silent --forward --fuzz=0 -p2 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0048-dock-darwin-client.patch"
    patch --batch --silent --forward --fuzz=0 -p2 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0063-dock-ca-context-binding.patch"
    # Quit through the AppKit notify channel and open Trash/folders in Finder.
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0068-dock-quit-trash-folder-actions.patch"
    patch --silent --forward --fuzz=0 -p1 -d "$work" \
        < "$ROOT/patches/pearOS-apps/0069-dock-menu-image-backed-text.patch"

    local -a names=(
        main DockPrefs DockServices DockServer DockAlea DockNotify DockWindow
        SkyLightAPI DockModel DockView DockIcons DockWallpaper DockController
        DockInput DockMenu DockActions DockMinimize DockFullScreen DockRunning
        DockHover DockMagnify DockBounce
    )
    local -a objects=()
    local name
    for name in "${names[@]}"; do
        echo "==> Dock $name.m"
        "$CC" "${BASE_FLAGS[@]}" -fobjc-arc \
            -I"$ROOT/third_party/PureDarwin/src/Frameworks" \
            -I"$work" \
            -include "$ROOT/src/display/compat/pearos-dock-compat.h" \
            -c "$work/$name.m" -o "$OBJ/dock/$name.o" >>"$LOG" 2>&1 || {
                echo "build-desktop-apps.sh: Dock failed compiling $name.m; see $LOG" >&2
                return 1
            }
        objects+=("$OBJ/dock/$name.o")
    done
    for name in dock_fit layout/dock_layout; do
        local base=${name##*/}
        echo "==> Dock $name.c"
        "$CC" "${BASE_FLAGS[@]}" -std=gnu11 -I"$src" \
            -c "$src/$name.c" -o "$OBJ/dock/$base.o" >>"$LOG" 2>&1 || {
                echo "build-desktop-apps.sh: Dock failed compiling $name.c; see $LOG" >&2
                return 1
            }
        objects+=("$OBJ/dock/$base.o")
    done
    echo "==> link Dock.app"
    "$LD" "${LINK_FLAGS[@]}" "${objects[@]}" \
        -framework Foundation -framework CoreFoundation \
        -framework CoreGraphics -framework CoreText -framework QuartzCore \
        -framework ImageIO -framework CoreServices \
        "${RUNTIME_LIBS[@]}" -o "$OUT/Dock"
    mkdir -p "$OUT/Dock.app/Contents/MacOS" "$OUT/Dock.app/Contents/Resources"
    cp "$OUT/Dock" "$OUT/Dock.app/Contents/MacOS/Dock"
    cp "$src/Info.plist" "$OUT/Dock.app/Contents/Info.plist"
    cp -R "$src/Resources/en.lproj" "$OUT/Dock.app/Contents/Resources/"
    cp "$ROOT/scripts/lib/pearos-dock-default.plist" \
        "$OUT/Dock.app/Contents/Resources/default.plist"
    # Keep the standalone build products in sync too (the staging pass copies
    # $WINDOWSERVER_OUT/Dock.app, not the apps/ mirror).
    if [ -d "$OUT/apps/dock-cocoa/Dock.app" ]; then
        cp "$ROOT/scripts/lib/pearos-dock-default.plist" \
            "$OUT/apps/dock-cocoa/Dock.app/Contents/Resources/default.plist"
    fi
}

compile_finder() {
    local src=$APP_SRC/finder-cocoa
    local patched_main=$OBJ/finder/main.m
    local -a sources=("$src"/*.m)
    local -a objects=()
    local source name object
    patch --batch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0049-finder-browser-layout.patch"
    patch --batch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0050-finder-populated-folder-diagnostics.patch"
    patch --batch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0051-finder-icon-grid-layout.patch"
    # Foundation now owns the bookmark option enums; retain Finder's method
    # compatibility declarations without redefining SDK-provided option types.
    patch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0052-finder-use-sdk-bookmark-options.patch"
    patch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0059-finder-recents-empty-state.patch"
    patch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0070-finder-reference-window-geometry.patch"
    patch --silent --forward --fuzz=0 -p2 -d "$src" \
        < "$ROOT/patches/pearOS-apps/0071-finder-sidebar-reference-alignment.patch"
    git -C "$src/.." apply --3way \
        "$ROOT/patches/pearOS-apps/0072-finder-viewtree-optional-probes.patch" \
        "$ROOT/patches/pearOS-apps/0073-finder-delimited-icons-and-tracing.patch"
    git -C "$src/.." apply \
        "$ROOT/patches/pearOS-apps/0107-folder-scroll-clip.patch"
    cp "$src/main.m" "$patched_main"
    patch --silent --forward -p1 -d "$OBJ/finder" \
        < "$ROOT/patches/pearOS-apps/0010-finder-log-desktop-ready.patch"
    cp "$src/FCHeapWatch.m" "$OBJ/finder/FCHeapWatch.m"
    patch --silent --forward -p1 -d "$OBJ/finder" \
        < "$ROOT/patches/pearOS-apps/0012-finder-optional-malloc-zone-check.patch"
    # Dock applies its local PNG/ICNS fallback patches and stays AppKit-free.
    # Finder builds the same helper with AppKit available, so apply the shared
    # workspace fallback only to this independent source copy.
    local icon_src=$OBJ/finder-icon-src
    mkdir -p "$icon_src/dock-cocoa"
    cp "$APP_SRC/dock-cocoa/DockIcons.m" "$icon_src/dock-cocoa/DockIcons.m"
    patch --silent --forward --fuzz=0 -p1 -d "$icon_src" \
        < "$ROOT/patches/pearOS-apps/0064-dock-icons-appkit-fallback.patch"
    for source in "${sources[@]}"; do
        name=${source##*/}
        if [ "$name" = main.m ]; then
            source=$patched_main
        elif [ "$name" = FCHeapWatch.m ]; then
            source=$OBJ/finder/FCHeapWatch.m
        fi
        object=$OBJ/finder/${name%.m}.o
        echo "==> Finder $name"
        "$CC" "${BASE_FLAGS[@]}" -fobjc-arc \
            -DFC_OPEN_HEADERS -DPEAROS_PUREDARWIN_OPEN_HEADERS=1 \
            -I"$src" -I"$src/compat" \
            -I"$APP_SRC/controlcenter-cocoa" \
            -I"$APP_SRC/controlcenter-cocoa/compat" \
            -I"$APP_SRC/dock-cocoa" \
            -c "$source" -o "$object" >>"$LOG" 2>&1 || {
                echo "build-desktop-apps.sh: Finder failed compiling $name; see $LOG" >&2
                return 1
            }
        objects+=("$object")
    done
    for source in "$icon_src/dock-cocoa/DockIcons.m" \
        "$APP_SRC/controlcenter-cocoa/CCSymbols.m"; do
        name=${source##*/}
        object=$OBJ/finder/${name%.m}.o
        echo "==> Finder shared icon source $name"
        "$CC" "${BASE_FLAGS[@]}" -fobjc-arc \
            -I"$APP_SRC/dock-cocoa" \
            -I"$APP_SRC/controlcenter-cocoa" \
            -I"$APP_SRC/controlcenter-cocoa/compat" \
            -c "$source" -o "$object" >>"$LOG" 2>&1 || {
                echo "build-desktop-apps.sh: Finder failed compiling $name; see $LOG" >&2
                return 1
            }
        objects+=("$object")
    done
    echo "==> link Finder.app"
    "$LD" "${LINK_FLAGS[@]}" "${objects[@]}" \
        -framework AppKit -framework Foundation -framework CoreFoundation \
        -framework CoreGraphics -framework CoreText -framework QuartzCore \
        -framework ImageIO -framework CoreServices -framework UniformTypeIdentifiers \
        "${RUNTIME_LIBS[@]}" -o "$OUT/Finder"
    mkdir -p "$OUT/Finder.app/Contents/MacOS"
    cp "$OUT/Finder" "$OUT/Finder.app/Contents/MacOS/Finder"
    cp "$src/Info.plist" "$OUT/Finder.app/Contents/Info.plist"
}

compile_terminal() {
    local src=$APP_SRC/terminal/src
    local patched_profiles=$OBJ/terminal/Profiles.inc
    local patched_profile_source=$OBJ/terminal/TermProfile.m
    local patched_main=$OBJ/terminal/main.m
    local patched_view=$OBJ/terminal/TermView.m
    local patched_pty=$OBJ/terminal/pty.c
    local -a objc_sources=(
        TermView.m TermWindow.m TermProfile.m TermSettings.m
        TermInspector.m main.m
    )
    local -a objects=()
    local name
    mkdir -p "$OBJ/terminal"
    cp "$src/Profiles.inc" "$patched_profiles"
    cp "$src/TermProfile.m" "$patched_profile_source"
    local patch_target
    patch_target=$(realpath --relative-to="$ROOT" "$OBJ/terminal")
    git apply --no-index --unsafe-paths --directory="$patch_target" \
        "$ROOT/patches/pearOS-apps/0068-terminal-clear-dark-default-72x24.patch"
    cp "$src/main.m" "$patched_main"
    git apply --no-index --unsafe-paths --directory="$patch_target" \
        "$ROOT/patches/pearOS-apps/0011-terminal-log-window-ready.patch"
    cp "$src/TermView.m" "$patched_view"
    cp "$src/pty.c" "$patched_pty"
    patch --silent --forward -p1 -d "$OBJ/terminal" \
        < "$ROOT/patches/pearOS-apps/0016-terminal-log-first-pty-key.patch"
    git apply --no-index --unsafe-paths --directory="$patch_target" \
        "$ROOT/patches/pearOS-apps/0033-terminal-log-resolved-font-and-first-glyph.patch"
    patch --silent --forward --fuzz=0 -p1 -d "$OBJ/terminal" \
        < "$ROOT/patches/pearOS-apps/0030-terminal-darwin-pty.patch"
    # Trace the actual BSD Terminal sources after applying the Darwin PTY port.
    local window_src=$src/TermWindow.m
    if [[ ${PEAROS_TERMINAL_TRACE:-0} == 1 ]]; then
        local trace_src=$worktree/terminal-launch
        mkdir -p "$trace_src"
        cp "$window_src" "$patched_main" "$patched_pty" "$trace_src/"
        git -C "$trace_src" add -f TermWindow.m main.m pty.c
        git -C "$worktree" apply --3way --directory=terminal-launch \
            "$ROOT/patches/pearOS-apps/0086-terminal-launch-stages.patch"
        patched_pty=$trace_src/pty.c
        patched_main=$trace_src/main.m
        window_src=$trace_src/TermWindow.m
    fi
    for name in vt.c pty.c; do
        echo "==> Terminal $name"
        local source=$src/$name
        if [ "$name" = pty.c ]; then
            source=$patched_pty
        fi
        "$CC" "${BASE_FLAGS[@]}" -std=gnu11 \
            -I"$src" -c "$source" -o "$OBJ/terminal/${name%.*}.o" \
            >>"$LOG" 2>&1 || {
                echo "build-desktop-apps.sh: Terminal failed compiling $name; see $LOG" >&2
                return 1
            }
        objects+=("$OBJ/terminal/${name%.*}.o")
    done
    for name in "${objc_sources[@]}"; do
        local source=$src/$name
        if [ "$name" = main.m ]; then
            source=$patched_main
        elif [ "$name" = TermView.m ]; then
            source=$patched_view
        elif [ "$name" = TermWindow.m ]; then
            source=$window_src
        elif [ "$name" = TermProfile.m ]; then
            source=$patched_profile_source
        fi
        echo "==> Terminal $name"
        "$CC" "${BASE_FLAGS[@]}" -fno-objc-arc \
            -I"$src" -include "$ROOT/src/display/compat/pearos-appkit-public.h" \
            -c "$source" -o "$OBJ/terminal/${name%.m}.o" \
            >>"$LOG" 2>&1 || {
                echo "build-desktop-apps.sh: Terminal failed compiling $name; see $LOG" >&2
                return 1
            }
        objects+=("$OBJ/terminal/${name%.m}.o")
    done
    echo "==> link Terminal.app"
    "$LD" "${LINK_FLAGS[@]}" "${objects[@]}" \
        -framework AppKit -framework Foundation -framework CoreFoundation \
        -framework CoreGraphics -framework CoreText -framework QuartzCore \
        "${RUNTIME_LIBS[@]}" -o "$OUT/Terminal"
    mkdir -p "$OUT/Terminal.app/Contents/MacOS"
    cp "$OUT/Terminal" "$OUT/Terminal.app/Contents/MacOS/Terminal"
    cp "$ROOT/scripts/lib/pearos-terminal-info.plist" \
        "$OUT/Terminal.app/Contents/Info.plist"
}

compile_topbar() {
    # AppKit supplies the active application's menus to SkyLight. The BSD
    # fallback agent supplies status items independently of the active app.
    cp "$APP_SRC/topbar/TopBar.m" "$OBJ/topbar/"
    patch --silent --forward --fuzz=0 -p1 -d "$OBJ/topbar" \
        < "$ROOT/patches/pearOS-apps/0031-topbar-darwin-status.patch"
    # Apply the Applications host overlay to a private, indexed source tree.
    local topbar_tree
    topbar_tree="$worktree/topbar-port"
    mkdir -p "$topbar_tree/topbar"
    cp "$OBJ/topbar/TopBar.m" "$APP_SRC/topbar/Applications.m" "$topbar_tree/topbar/"
    git -C "$topbar_tree" init -q
    git -C "$topbar_tree" add topbar/TopBar.m topbar/Applications.m
    git -C "$topbar_tree" apply --3way "$ROOT/patches/pearOS-apps/0079-spotlight-applications-panel.patch"
    git -C "$topbar_tree" apply --3way "$ROOT/patches/pearOS-apps/0082-applications-icon-size.patch"
    echo "==> TopBar status clock"
    "$CC" "${BASE_FLAGS[@]}" -fobjc-arc -DPEAROS_CLOCK_ONLY=1 \
        -include "$ROOT/src/display/compat/pearos-appkit-public.h" \
        -c "$topbar_tree/topbar/TopBar.m" -o "$OBJ/topbar/TopBar.o" >>"$LOG" 2>&1 || {
            echo "build-desktop-apps.sh: TopBar failed compiling; see $LOG" >&2
            return 1
        }
    "$CC" -I"${PD_APPKIT:?PureDarwin AppKit headers are required}/usr/include" "${BASE_FLAGS[@]}" -fobjc-arc \
        -I"$ROOT/third_party/PureDarwin/src/Frameworks" \
        -include CoreText/CoreText.h \
        -c "$topbar_tree/topbar/Applications.m" -o "$OBJ/topbar/Applications.o" >>"$LOG" 2>&1 || {
            echo "build-desktop-apps.sh: Applications failed compiling; see $LOG" >&2
            return 1
        }
    "$LD" "${LINK_FLAGS[@]}" "$OBJ/topbar/TopBar.o" \
        -framework AppKit -framework Foundation -framework CoreFoundation \
        -framework CoreGraphics "${RUNTIME_LIBS[@]}" -o "$OUT/TopBar"
}

compile_topbar
compile_dock
compile_finder
compile_terminal
# Use the interpreter that owns the host Cairo and artwork dependencies.
"${PEAROS_ICON_PYTHON:-python3}" "$ROOT/scripts/build-desktop-icons.py" "$OUT"

file "$OUT/Dock" "$OUT/Finder" "$OUT/Terminal" "$OUT/TopBar"
echo "Desktop app build complete: Dock.app, Finder.app, Terminal.app, TopBar"
