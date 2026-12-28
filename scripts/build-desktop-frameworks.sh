#!/usr/bin/env bash
#
# Cross-build the pearOS CoreGraphics-facing desktop frameworks for x86_64.
# PureDarwin supplies the compatible CoreGraphics/CoreText/Onyx2D/Foundation
# binaries; the BSD QuartzCore and AppKit implementations are compiled here.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
APPKIT_SRC=$ROOT/third_party/pearOS-AppKit/decompiled/src
QUARTZCORE_SRC=$ROOT/third_party/pearOS-QuartzCore
COREUI_SRC=$ROOT/third_party/pearOS-CoreUI
WS_SRC=$ROOT/third_party/pearOS-WindowServer
PD_APPKIT_SRC=$ROOT/third_party/PureDarwin/src/Frameworks/AppKit
PD_TEXTKIT_SRC=$PD_APPKIT_SRC/NSTextView.subproj
APPKIT_HEADERS=$OUT/.obj/desktop-frameworks/include/AppKit
OBJ=$OUT/.obj/desktop-frameworks
TEXTKIT_INCLUDE=$OBJ/textkit/include/AppKit
TEXTKIT_SOURCE=$OBJ/textkit/source

if [ -z "${PEAROS_DARWIN_SDK:-}" ]; then
    echo "build-desktop-frameworks.sh: set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK" >&2
    exit 1
fi
SDK=$(cd "$PEAROS_DARWIN_SDK" && pwd)

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi
if [ -n "${PEAROS_USERLAND_TARBALL:-}" ]; then
    UNPACK=${PEAROS_PD_UNPACK:-$PD_OUT/unpacked}
    [ -d "$UNPACK" ] || {
        mkdir -p "$UNPACK"
        tar -xzf "$PEAROS_USERLAND_TARBALL" -C "$UNPACK"
    }
    PD_FOUNDATION=${PD_FOUNDATION:-$UNPACK}
    PD_COREGRAPHICS=${PD_COREGRAPHICS:-$UNPACK}
    PD_CORETEXT=${PD_CORETEXT:-$UNPACK}
    PD_ONYX2D=${PD_ONYX2D:-$UNPACK}
    PD_COREF=${PD_COREF:-$UNPACK}
    PD_LIBSYSTEM=${PD_LIBSYSTEM:-$UNPACK}
    PD_LIBOBJC=${PD_LIBOBJC:-$UNPACK}
fi

for name in FOUNDATION COREGRAPHICS CORETEXT ONYX2D COREF LIBSYSTEM LIBOBJC; do
    eval "path=\${PD_$name:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-desktop-frameworks.sh: missing PD_$name (run fetch-puredarwin-userland.sh)" >&2
        exit 1
    fi
done
CORETEXT=$PD_CORETEXT

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
compiler=("$CC")
# Cache individual translation units; always relink the selected objects.
if command -v ccache >/dev/null; then
    # ccache otherwise prefers XDG_RUNTIME_DIR, which is commonly a tiny
    # tmpfs (and can be smaller than a single preprocessed AppKit unit).
    # Honor an explicit ccache override, otherwise use the host's normal
    # temporary-filesystem location rather than a user runtime socket dir.
    export CCACHE_TEMPDIR=${CCACHE_TEMPDIR:-${TMPDIR:-/tmp}}
    compiler=(ccache "$CC")
fi
LD=$(find_darwin_ld64)

if [ "${PEAROS_BUILD_ONYX2D_FROM_SOURCE:-0}" = 1 ] ||
    { [ "${PEAROS_BUILD_COREGRAPHICS_FROM_SOURCE:-0}" = 1 ] &&
      [ -z "${PEAROS_ONYX2D_ROOT:-}" ]; }; then
    # Build the patched renderer into a separate prefix. Keep the cached
    # PureDarwin output untouched so the default build remains reproducible.
    # A source-built CoreGraphics must use this matching Onyx2D backend.
    ONYX2D_SOURCE_ROOT=$OUT/onyx2d-source
    PEAROS_PD_OUT=$PD_OUT PEAROS_DARWIN_SDK=$SDK \
        "$ROOT/scripts/build-onyx2d.sh" "$ONYX2D_SOURCE_ROOT"
    PD_ONYX2D=$ONYX2D_SOURCE_ROOT
elif [ -n "${PEAROS_ONYX2D_ROOT:-}" ]; then
    PD_ONYX2D=$PEAROS_ONYX2D_ROOT
fi

if [ "${PEAROS_BUILD_COREGRAPHICS_FROM_SOURCE:-0}" = 1 ]; then
    COREGRAPHICS_SOURCE_ROOT=$OUT/coregraphics-source
    PEAROS_PD_OUT=$PD_OUT PEAROS_DARWIN_SDK=$SDK PD_ONYX2D=$PD_ONYX2D \
        "$ROOT/scripts/build-coregraphics.sh" "$COREGRAPHICS_SOURCE_ROOT"
    PD_COREGRAPHICS=$COREGRAPHICS_SOURCE_ROOT
elif [ -n "${PEAROS_COREGRAPHICS_ROOT:-}" ]; then
    PD_COREGRAPHICS=$PEAROS_COREGRAPHICS_ROOT
fi

for required in "$APPKIT_SRC/NSApplication.m" "$QUARTZCORE_SRC/src/CALayer.m" \
    "$COREUI_SRC/car.c" "$WS_SRC/src/client.c" \
    "$PD_APPKIT_SRC/NSGlyphGenerator.m" \
    "$PD_TEXTKIT_SRC/NSLayoutManager.m" \
    "$PD_TEXTKIT_SRC/NSTypesetter.h" \
    "$PD_TEXTKIT_SRC/NSTextStorage.m" \
    "$PD_TEXTKIT_SRC/NSTextStorage_concrete.m" \
    "$PD_APPKIT_SRC/NSMutableAttributedString.m" \
    "$PD_TEXTKIT_SRC/NSTypesetter.m" \
    "$PD_TEXTKIT_SRC/NSTypesetter_concrete.m" \
    "$PD_TEXTKIT_SRC/NSBidiHelper.m" \
    "$PD_TEXTKIT_SRC/NSRulerMarker+NSTextExtensions.m" \
    "$PD_APPKIT_SRC/AppKitExport.h" "$PD_APPKIT_SRC/NSStringDrawing.h" \
    "$PD_APPKIT_SRC/NSAttributedString.h" \
    "$PD_APPKIT_SRC/NSMutableAttributedString.h" \
    "$PD_APPKIT_SRC/NSGraphicsContextFunctions.h" \
    "$PD_APPKIT_SRC/NSGraphics.h" "$PD_APPKIT_SRC/NSRaise.h" \
    "$PD_TEXTKIT_SRC/NSRangeArray.h" "$PD_TEXTKIT_SRC/NSRangeArray.m"; do
    [ -f "$required" ] || {
        echo "build-desktop-frameworks.sh: missing source $required" >&2
        exit 1
    }
done

FRAMEWORKS=$OUT/System/Library/Frameworks
QC_FRAMEWORK=$FRAMEWORKS/QuartzCore.framework
APPKIT_FRAMEWORK=$FRAMEWORKS/AppKit.framework
mkdir -p "$OBJ/quartzcore" "$OBJ/appkit" "$OBJ/coreui" "$APPKIT_HEADERS" \
    "$QC_FRAMEWORK/Versions/A/Headers" "$QC_FRAMEWORK/Versions/A/Resources" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers" "$APPKIT_FRAMEWORK/Versions/A/Resources"
# git's ceiling-directory environment variable must be absolute. A relative
# value can make git discover the parent repository and silently skip patches
# for this ignored generated source tree.
GIT_CEILING=$(cd "$OBJ" && pwd)
QC_PATCHED=$OBJ/quartzcore-source
APPKIT_PATCHED=$OBJ/appkit-source
rm -rf "$QC_PATCHED/src"
rm -rf "$QC_PATCHED/include"
rm -rf "$APPKIT_PATCHED/decompiled/src"
mkdir -p "$QC_PATCHED/src" "$QC_PATCHED/include" "$APPKIT_PATCHED/decompiled/src"
# Compile against a complete generated source mirror so quoted private-header
# includes resolve to the patched compatibility headers, not the pristine tree.
cp -R "$QUARTZCORE_SRC/src/." "$QC_PATCHED/src/"
cp -R "$QUARTZCORE_SRC/include/." "$QC_PATCHED/include/"
cp -R "$APPKIT_SRC/." "$APPKIT_PATCHED/decompiled/src/"
patch --silent --forward -p1 -d "$QC_PATCHED" \
    < "$ROOT/patches/quartzcore/0001-puredarwin-framework-compat.patch"
patch --silent --forward -p1 -d "$QC_PATCHED" \
    < "$ROOT/patches/quartzcore/0002-layer-commit-encoder.patch"
patch --silent --forward -p1 -d "$QC_PATCHED" \
    < "$ROOT/patches/quartzcore/0003-ca-context-publisher.patch"
git -C "$QC_PATCHED" init -q
git -C "$QC_PATCHED" add -f src/CAInternal.h src/CARender.m src/CAStreamEncoder.m src/CALayer.m src/CALayerPrivate.h
git -C "$QC_PATCHED" apply --3way \
    "$ROOT/patches/quartzcore/0004-shape-text-layer-publication.patch"
git -C "$QC_PATCHED" apply --3way \
    "$ROOT/patches/quartzcore/0005-sublayer-autoresize-old-size.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0002-puredarwin-coretext-objc.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0003-nsciimagerep-open-sdk.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0004-puredarwin-transform-path.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0005-open-backend-event-loop-and-bundle-info.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0006-mrc-compatible-nsapp-declaration.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0007-nsmenu-autoenable-items.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0008-nsmenuitem-presentation-properties.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0009-nsmenu-delegate-and-remove-all-items.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0010-nswindow-screen-initializer.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0011-nsview-autoresizing-mask.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0012-nsscrollview-draws-background.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0013-nsview-accessibility-label.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0014-nsview-drag-type-registration.patch"
# Do not let git skip paths inside the parent repository's ignored build tree.
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0015-open-backend-window-presentation-diagnostics.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0016-nested-view-coordinates.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0017-open-backend-render-timing.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0018-coalesce-display.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0019-window-controls.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0020-single-menu-popup-and-modal-stack.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0021-window-control-colors.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0022-open-backend-window-tracking-and-focus.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0023-open-layer-clipping.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0024-toolbar-items.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0025-open-string-bounding-rect.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0030-nssplitview-controller-layout.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0031-nsscreen-live-windowserver-bounds.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0032-open-window-display-serialization.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0033-responder-chain-and-flipped-pointer-events.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0034-modal-window-restores-key-window.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0035-right-click-context-menus.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0036-view-coordinate-conversion-and-application-key-events.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0037-textkit1-hit-testing.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0038-table-view-based-rows.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0039-clamp-window-frames-to-display.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0040-refresh-menubar-on-key-window.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0041-hidden-view-subtrees.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0042-corner-resize.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0043-open-backend-glass-slots.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0045-open-glass-geometry-refresh.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0046-event-exception-diagnostics.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0047-nsworkspace-iconservices-representations.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0049-table-cell-image-drawing.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0050-nscontrol-init-creates-cell.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0051-open-window-create-diagnostics.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0052-open-backend-click-count.patch"
# Appearance-aware palette and drawing (light/dark) for the shared AppKit
# drawing providers: NSColor semantic colors, window chrome, controls/text.
for appearance_patch in \
    0053-appearance-aware-colors \
    0054-light-theme-drawing \
    0055-window-chrome-and-toolbar \
    0056-nsworkspace-folder-icon-fallback \
    0057-sidebar-material \
    0058-clipview-mirrors-document-flip \
    0059-draw-clip-active-for-subviews \
    0060-content-layout-rect-chrome \
    0061-paragraph-style-in-draw-with-rect \
    0062-unified-title-subtitle-stacking \
    0063-light-theme-table-drawing \
    0064-fullsize-content-no-extra-titlebar \
    0065-scrollable-table-document-height \
    0066-mouse-click-arrival-timing \
    0069-menu-hover-submenus \
    0070-nsview-autoresizing-layout \
    0071-textfield-requested-typography \
    0072-nsworkspace-load-icon-provider \
    0073-unified-toolbar-titlebar-hit \
    0074-unified-traffic-light-inset \
    0076-table-header-appearance \
    0077-table-header-alignment-sort \
    0078-sidebar-reference-gradient \
    0079-title-reference-typography \
    0080-traffic-light-reference-geometry \
    0081-sidebar-rounded-bands \
    0082-sidebar-content-inside-material \
    0083-search-field-editable \
    0084-sidebar-subtle-shadow \
    0085-window-reference-corner-radius; do
    if [ -f "$ROOT/patches/appkit/$appearance_patch.patch" ]; then
        patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
            < "$ROOT/patches/appkit/$appearance_patch.patch"
    fi
done
# The generated source mirror is not a Git checkout; apply the Git-generated
# patch there without discovering the enclosing project repository.
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0086-positioned-subview-order.patch" \
    "$ROOT/patches/appkit/0087-fixed-table-header.patch" \
    "$ROOT/patches/appkit/0088-popup-menu-delegate-lifecycle.patch" \
    "$ROOT/patches/appkit/0089-workspace-document-artwork.patch" \
    "$ROOT/patches/appkit/0090-pear-system-menu.patch" \
    "$ROOT/patches/appkit/0091-source-list-table-rendering.patch" \
    "$ROOT/patches/appkit/0092-view-layout-pass.patch" \
    "$ROOT/patches/appkit/0093-rect-fill-operation.patch" \
    "$ROOT/patches/appkit/0094-view-subview-redraw.patch" \
    "$ROOT/patches/appkit/0095-window-shadow-control.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0096-button-artwork-and-field-edits.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0097-popup-title-clipping.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0100-workspace-selective-icns-icons.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0101-scroll-overflowing-popup-menus.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0102-clip-table-paint-to-viewport.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0103-workspace-open.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0104-popup-and-slider-tracking.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0106-key-input.patch"
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0108-dynamic-system-colors.patch"
git -C "$APPKIT_PATCHED" init -q
git -C "$APPKIT_PATCHED" add decompiled/src/OpenDocument.m
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply --3way \
    "$ROOT/patches/appkit/0109-document-file-wrapper.patch"
# Preserve flipped and scrolled ancestors when mapping text-view clicks.
git -C "$APPKIT_PATCHED" add decompiled/src/OpenText.m
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply --3way \
    "$ROOT/patches/appkit/0110-textview-hit-coordinates.patch"
# Position the insertion caret from the selected glyph's container bounds.
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0111-textview-caret-bounds.patch"
# Keep shared text-editor selection and deletion on character boundaries.
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0112-textview-selection-navigation.patch"
# Route search-field input through the shared text editor.
git -C "$APPKIT_PATCHED" add decompiled/src/OpenBackend.m
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply --3way \
    "$ROOT/patches/appkit/0113-search-field-editor.patch"
# Trace the source and key windows when context-menu actions are dispatched.
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply --3way \
    "$ROOT/patches/appkit/0114-context-menu-routing-diagnostics.patch"
# Synchronize the source window's key state before building context menus.
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply --3way \
    "$ROOT/patches/appkit/0115-context-menu-source-key.patch"
# Identify the last completed AppKit launch stage when an application stalls.
git -C "$APPKIT_PATCHED" add decompiled/src/OpenBackend.m
GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$APPKIT_PATCHED" apply --3way \
    "$ROOT/patches/appkit/0116-launch-stage-diagnostics.patch"
# The selected BSD AppKit checkout has a minimal NSTypesetter declaration, but
# the PureDarwin TextKit 1 implementation and its ABI patch require the matching
# full public interface. Copy it only into the generated source mirror; keep the
# upstream AppKit checkout untouched.
cp "$PD_TEXTKIT_SRC/NSTypesetter.h" \
    "$APPKIT_PATCHED/decompiled/src/NSTypesetter.h"
patch --silent --forward --fuzz=0 -p0 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0026-nstypesetter-writing-direction-abi.patch"

# Framework headers use <AppKit/...> includes; stage the pinned BSD headers
# without modifying the upstream submodule checkout.
for header in "$APPKIT_SRC"/*.h; do
    [ -f "$header" ] || continue
    if [ "${header##*/}" = NSApplication.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSApplication.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSApplication.h"
    elif [ "${header##*/}" = NSMenu.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSMenu.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSMenu.h"
    elif [ "${header##*/}" = NSMenuItem.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSMenuItem.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSMenuItem.h"
    elif [ "${header##*/}" = NSWindow.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSWindow.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSWindow.h"
    elif [ "${header##*/}" = NSView.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSView.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSView.h"
    else
        ln -sfn "$header" "$APPKIT_HEADERS/${header##*/}"
    fi
    cp -f "$header" "$APPKIT_FRAMEWORK/Versions/A/Headers/"
done
# The BSD AppKit source set has a TextKit 2 surface but does not provide the
# classic TextKit 1 storage/layout classes used by TextEdit. Keep the upstream
# PureDarwin headers in a separate include overlay so these implementations and
# clients share one ABI declaration without following BSD-header symlinks.
mkdir -p "$TEXTKIT_INCLUDE"
for header in NSLayoutManager.h NSTextStorage.h NSTypesetter.h; do
    cp "$PD_TEXTKIT_SRC/$header" "$TEXTKIT_INCLUDE/$header"
done
patch --silent --forward --fuzz=0 -p0 -d "$TEXTKIT_INCLUDE" \
    < "$ROOT/patches/appkit/0027-puredarwin-nstypesetter-writing-direction-abi.patch"
for header in NSLayoutManager.h NSTextStorage.h NSTypesetter.h; do
    cp "$TEXTKIT_INCLUDE/$header" "$APPKIT_FRAMEWORK/Versions/A/Headers/$header"
done
cp "$PD_TEXTKIT_SRC/NSTextTab.h" "$TEXTKIT_INCLUDE/NSTextTab.h"
cp "$PD_APPKIT_SRC/NSGlyphGenerator.h" "$TEXTKIT_INCLUDE/NSGlyphGenerator.h"
cp "$PD_APPKIT_SRC/NSGlyphGenerator.h" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers/NSGlyphGenerator.h"
cp "$PD_APPKIT_SRC/NSAttributedString.h" \
    "$TEXTKIT_INCLUDE/NSAttributedString.h"
cp "$PD_APPKIT_SRC/NSAttributedString.h" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers/NSAttributedString.h"
cp "$PD_APPKIT_SRC/NSGlassEffectView.h" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers/NSGlassEffectView.h"
cp "$PD_APPKIT_SRC/NSGlassEffectView.h" \
    "$APPKIT_HEADERS/NSGlassEffectView.h"
for header in AppKitExport.h NSStringDrawing.h NSMutableAttributedString.h \
    NSGraphicsContextFunctions.h NSGraphics.h NSRaise.h; do
    cp "$PD_APPKIT_SRC/$header" "$TEXTKIT_INCLUDE/$header"
    cp "$PD_APPKIT_SRC/$header" "$APPKIT_FRAMEWORK/Versions/A/Headers/$header"
done
# PureDarwin's Auto Layout anchors and constraint solver are the shared
# provider for clients such as Activity Monitor's table cells. Copy only
# those units into a generated tree and bridge their imports to the BSD
# AppKit headers used by this framework; upstream checkouts stay untouched.
APPKIT_LAYOUT_SOURCE=$OBJ/layout-source
mkdir -p "$APPKIT_LAYOUT_SOURCE"
cp "$PD_APPKIT_SRC/NSLayoutAnchor.h" "$PD_APPKIT_SRC/NSLayoutAnchor.m" \
    "$PD_APPKIT_SRC/NSLayoutConstraint.h" "$PD_APPKIT_SRC/NSLayoutConstraint.m" \
    "$APPKIT_LAYOUT_SOURCE/"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_LAYOUT_SOURCE" \
    < "$ROOT/patches/appkit/0048-puredarwin-autolayout-bridge.patch"
for header in NSLayoutAnchor.h NSLayoutConstraint.h; do
    cp "$APPKIT_LAYOUT_SOURCE/$header" "$TEXTKIT_INCLUDE/$header"
    cp "$APPKIT_LAYOUT_SOURCE/$header" "$APPKIT_FRAMEWORK/Versions/A/Headers/$header"
done
cp "$PD_TEXTKIT_SRC/NSRangeArray.h" "$TEXTKIT_INCLUDE/NSRangeArray.h"
cp "$PD_TEXTKIT_SRC/NSRangeArray.h" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers/NSRangeArray.h"
mkdir -p "$TEXTKIT_SOURCE"
cp "$PD_TEXTKIT_SRC/NSLayoutManager.m" \
    "$PD_TEXTKIT_SRC/NSTypesetter.m" \
    "$PD_TEXTKIT_SRC/NSRulerMarker+NSTextExtensions.m" \
    "$PD_TEXTKIT_SRC/NSRulerMarker+NSTextExtensions.h" "$TEXTKIT_SOURCE/"
patch --silent --forward --fuzz=0 -p0 -d "$TEXTKIT_SOURCE" \
    < "$ROOT/patches/appkit/0028-textkit-ruler-headers-without-umbrella.patch"
patch --silent --forward --fuzz=0 -p0 -d "$TEXTKIT_SOURCE" \
    < "$ROOT/patches/appkit/0029-textkit-typesetter-writing-direction-abi.patch"
cp "$ROOT/src/display/include/AppKit/AppKit.h" "$APPKIT_FRAMEWORK/Versions/A/Headers/"
cp "$ROOT/src/display/include/AppKit/NSCompatibility.h" \
    "$ROOT/src/display/include/AppKit/NSGeometry.h" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers/"

BASE_FLAGS=(
    --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5
    -isysroot "$SDK" -O2 -fobjc-arc -fblocks -fobjc-exceptions
    -Wno-availability -Wno-nullability-completeness
    -Wno-everything
    -DPEAROS_CORETEXT_OBJC_TYPES=1 -DPEAROS_COREGRAPHICS_OBJC_TYPES=1
    -DCORETEXT_INSIDE_BUILD=1
    -include "$ROOT/src/display/compat/puredarwin_availability.h"
    -I"$ROOT/scripts/lib/compat"
    -I"$ROOT/third_party/PureDarwin/src/Frameworks/OpenGL/include"
    -I"$OBJ/textkit/include"
    -I"$APPKIT_PATCHED/decompiled/src" -I"$APPKIT_SRC"
    -I"$OUT/.obj/desktop-frameworks/include"
    -I"$ROOT/src/display/include" -I"$ROOT/src/display"
    -I"$ROOT/third_party/pearOS-QuartzCore/include"
    -I"$QUARTZCORE_SRC/src" -I"$WS_SRC/include" -I"$WS_SRC/src"
    -I"$ROOT/third_party/pearOS-SkyLight/include"
    -I"$COREUI_SRC" -I"$COREUI_SRC/lzfse"
    -I"$PD_FOUNDATION/usr/include" -I"$PD_COREGRAPHICS/usr/include"
    -I"$CORETEXT/usr/include" -I"$PD_ONYX2D/usr/include"
    -F"$PD_FOUNDATION/System/Library/Frameworks"
    -F"$PD_COREGRAPHICS/System/Library/Frameworks"
    -F"$CORETEXT/System/Library/Frameworks"
    -F"$PD_ONYX2D/System/Library/Frameworks"
)
APPKIT_SOURCE_FLAGS=(
    -I"$ROOT/third_party/PureDarwin/src/Frameworks"
    -I"$ROOT/third_party/PureDarwin/src/Libraries/CoreServices/include"
)
TEXTKIT_SOURCE_FLAGS=(
    -I"$OBJ/textkit/include"
    # Keep TextKit's selected classes ahead of the upstream header tree, but
    # resolve the rest of AppKit through the BSD headers that match the classes
    # already compiled into this framework. Mixing PureDarwin's historical
    # NSView/NSText declarations with pearOS's current AppKit headers creates
    # duplicate Objective-C interfaces and enum definitions in TextKit units.
    -I"$OUT/.obj/desktop-frameworks/include"
    -I"$ROOT/third_party/PureDarwin/src/Frameworks"
)
LINK_FLAGS=(
    -arch x86_64 -dylib -platform_version macos 26.5 26.5
    -undefined dynamic_lookup -syslibroot "$SDK"
    -L"$PD_COREGRAPHICS/usr/lib" -L"$CORETEXT/usr/lib"
    -L"$PD_ONYX2D/usr/lib" -L"$PD_FOUNDATION/usr/lib"
    -L"$PD_COREF/usr/lib" -L"$PD_LIBSYSTEM/usr/lib/system"
    -L"$SDK/usr/lib"
    -lCoreGraphics -lCoreText -lOnyx2D -lFoundation -lCoreFoundation
    "$PD_LIBOBJC/usr/lib/libobjc.A.dylib"
    "$PD_LIBSYSTEM/usr/lib/libSystem.B.dylib"
)

LOG=$OBJ/build.log
: > "$LOG"

compile_quartzcore() {
    local source base object
    local -a objects=()
    for source in "$QC_PATCHED"/src/*.m "$QC_PATCHED"/src/*.c; do
        [ -f "$source" ] || continue
        base=${source##*/}
        object=$OBJ/quartzcore/${base%.*}.o
        echo "==> QuartzCore $base"
        "${compiler[@]}" "${BASE_FLAGS[@]}" -I"$QC_PATCHED/include" \
            -c "$source" -o "$object" >>"$LOG" 2>&1
        objects+=("$object")
    done
    "$LD" "${LINK_FLAGS[@]}" \
        -install_name /System/Library/Frameworks/QuartzCore.framework/Versions/A/QuartzCore \
        "${objects[@]}" -o "$QC_FRAMEWORK/Versions/A/QuartzCore" >>"$LOG" 2>&1
    if llvm-nm -u "$QC_FRAMEWORK/Versions/A/QuartzCore" |
        grep -Eq '^_CG(Color|Image|Path)GetTypeID$'; then
        echo "build-desktop-frameworks.sh: QuartzCore retained CoreFoundation type-ID imports for Objective-C graphics objects" >&2
        exit 1
    fi
    cp -R "$QC_PATCHED/include/." "$QC_FRAMEWORK/Versions/A/Headers/"
    ln -sfn A "$QC_FRAMEWORK/Versions/Current"
    ln -sfn Versions/Current/QuartzCore "$QC_FRAMEWORK/QuartzCore"
    ln -sfn Versions/Current/Headers "$QC_FRAMEWORK/Headers"
    ln -sfn Versions/Current/Resources "$QC_FRAMEWORK/Resources"
}

compile_coreui() {
    local source base object
    local -a objects=()
    for source in "$COREUI_SRC"/car.c "$COREUI_SRC"/bvg.c \
        "$COREUI_SRC"/bitmap.c "$COREUI_SRC"/lzfse/*.c; do
        [ -f "$source" ] || continue
        base=${source##*/}
        object=$OBJ/coreui/${base%.*}.o
        "${compiler[@]}" --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5 \
            -isysroot "$SDK" -O2 -fno-stack-protector -I"$COREUI_SRC" \
            -I"$COREUI_SRC/lzfse" -c "$source" -o "$object" >>"$LOG" 2>&1
        objects+=("$object")
    done
    COREUI_OBJECTS=("${objects[@]}")
}

compile_appkit() {
    local name source object
    local -a objects=()
    local -a sources=("$APPKIT_PATCHED/decompiled/src"/*.m)
    for source in "${sources[@]}"; do
        [ -f "$source" ] || continue
        name=${source##*/}
        name=${name%.m}
        if [ "$name" = NSTypesetter ]; then
            # The local source only implements preference properties; the
            # PureDarwin typesetter below supplies the layout engine used by
            # the matching NSLayoutManager implementation.
            echo "==> AppKit replacing incomplete NSTypesetter.m with TextKit implementation"
            continue
        fi
        if [ "$name" = NSATSTypesetter ]; then
            # PureDarwin's concrete TextKit implementation defines the same
            # NSATSTypesetter class and supplies the actual layout engine.
            echo "==> AppKit replacing placeholder NSATSTypesetter.m with TextKit implementation"
            continue
        fi
        if [ "$name" = NSSliderAccessoryBehavior ]; then
            # NSSliderAccessory.m contains the current combined implementation
            # of NSSliderAccessory and NSSliderAccessoryBehavior; the older
            # standalone file defines the same Objective-C class a second time.
            echo "==> AppKit skipping duplicate NSSliderAccessoryBehavior.m"
            continue
        fi
        if [ "$name" = NSFont ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSFont.m
        elif [ "$name" = NSCIImageRep ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSCIImageRep.m
        elif [ "$name" = NSBezierPath ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSBezierPath.m
        elif [ "$name" = OpenBackend ]; then
            source=$APPKIT_PATCHED/decompiled/src/OpenBackend.m
        elif [ "$name" = NSMenu ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSMenu.m
        elif [ "$name" = NSMenuItem ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSMenuItem.m
        elif [ "$name" = NSWindow ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSWindow.m
        elif [ "$name" = NSView ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSView.m
        elif [ "$name" = OpenDocument ]; then
            source=$OBJ/appkit/OpenDocument.m
            cp "$APPKIT_PATCHED/decompiled/src/OpenDocument.m" "$source"
            patch --silent --forward -p0 -d "$OBJ/appkit" \
                < "$ROOT/patches/appkit/0001-use-foundation-filewrapper-write-api.patch"
        fi
        object=$OBJ/appkit/$name.o
        echo "==> AppKit $name.m"
        "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
            -I"$QUARTZCORE_SRC/include" \
            -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
            -c "$source" -o "$object" >>"$LOG" 2>&1
        objects+=("$object")
    done
    local textkit_source textkit_name
    local -a textkit_sources=(
        "$PD_APPKIT_SRC/NSGlyphGenerator.m"
        # TextStorage calls this AppKit category during editing; keep the
        # upstream font/paragraph attribute normalization available to TextEdit.
        "$PD_APPKIT_SRC/NSMutableAttributedString.m"
        "$ROOT/src/display/appkit_textkit_attributes.m"
        "$ROOT/src/display/appkit_textkit_font.m"
        "$TEXTKIT_SOURCE/NSLayoutManager.m"
        "$PD_TEXTKIT_SRC/NSTextStorage.m"
        "$PD_TEXTKIT_SRC/NSTextStorage_concrete.m"
        "$TEXTKIT_SOURCE/NSTypesetter.m"
        "$PD_TEXTKIT_SRC/NSTypesetter_concrete.m"
        "$PD_TEXTKIT_SRC/NSBidiHelper.m"
        "$PD_TEXTKIT_SRC/NSRangeArray.m"
        "$TEXTKIT_SOURCE/NSRulerMarker+NSTextExtensions.m"
    )
    for textkit_source in "${textkit_sources[@]}"; do
        textkit_name=${textkit_source##*/}
        echo "==> AppKit PureDarwin TextKit $textkit_name"
        "${compiler[@]}" "${TEXTKIT_SOURCE_FLAGS[@]}" \
            "${BASE_FLAGS[@]}" \
            -fno-objc-arc \
            -include "$ROOT/src/display/compat/puredarwin_textkit_types.h" \
            -include "$ROOT/src/display/compat/puredarwin_textkit_api.h" \
            -I"$PD_APPKIT_SRC" -I"$PD_TEXTKIT_SRC" \
            -c "$textkit_source" \
            -o "$OBJ/appkit/pd-${textkit_name%.*}.o" >>"$LOG" 2>&1
        objects+=("$OBJ/appkit/pd-${textkit_name%.*}.o")
    done
    # Use PureDarwin's existing anchor/constraint implementation as the shared
    # AppKit layout provider. Without it, table cells that set imageView/text
    # positions through public layout anchors silently render at zero size.
    local layout_source layout_name
    local -a layout_sources=(
        "$APPKIT_LAYOUT_SOURCE/NSLayoutAnchor.m"
        "$APPKIT_LAYOUT_SOURCE/NSLayoutConstraint.m"
    )
    for layout_source in "${layout_sources[@]}"; do
        layout_name=${layout_source##*/}
        echo "==> AppKit PureDarwin $layout_name"
        "${compiler[@]}" "${TEXTKIT_SOURCE_FLAGS[@]}" "${BASE_FLAGS[@]}" \
            -fno-objc-arc \
            -c "$layout_source" \
            -o "$OBJ/appkit/pd-${layout_name%.m}.o" >>"$LOG" 2>&1
        objects+=("$OBJ/appkit/pd-${layout_name%.m}.o")
    done
    # PureDarwin supplies the public glass view/container API. Keep it as a
    # separate MRC translation unit. Patch the generated copy to publish real
    # WindowServer glass slots rather than treating a translucent fill as glass.
    local glass_source=$OBJ/appkit/glass-source
    mkdir -p "$glass_source"
    cp "$PD_APPKIT_SRC/NSGlassEffectView.m" "$glass_source/NSGlassEffectView.m"
    patch --silent --forward --fuzz=0 -p1 -d "$glass_source" \
        < "$ROOT/patches/appkit/0044-puredarwin-nsglass-windowserver-slots.patch"
    echo "==> AppKit PureDarwin NSGlassEffectView.m"
    "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
        -fno-objc-arc -I"$APPKIT_HEADERS" \
        -include "$ROOT/src/display/compat/puredarwin_glass_types.h" \
        -c "$glass_source/NSGlassEffectView.m" \
        -o "$OBJ/appkit/pd-NSGlassEffectView.o" >>"$LOG" 2>&1
    objects+=("$OBJ/appkit/pd-NSGlassEffectView.o")
    # The BSD client is the transport adapter used by the AppKit open backend.
    # Apply the shared transport patch to generated copies: the WindowServer
    # connection is used from several AppKit threads, so request/reply
    # exchanges must be serialised and oversized replies must not leave the
    # stream framing misaligned.
    local ws_source base ws_source_root=$WS_SRC
    local ws_patch_dir=$OBJ/ws-source
    rm -rf "$ws_patch_dir"
    mkdir -p "$ws_patch_dir/src"
    cp "$WS_SRC/src/client.c" "$WS_SRC/src/ipc.c" "$ws_patch_dir/src/"
    patch --silent --forward --fuzz=0 -p1 -d "$ws_patch_dir" \
        < "$ROOT/patches/windowserver/0007-client-serialize-transport.patch"
    GIT_CEILING_DIRECTORIES="$GIT_CEILING" git -C "$ws_patch_dir" apply \
        "$ROOT/patches/windowserver/0010-client-partial-flush.patch"
    for base in client ipc buffer evrec region compositor_sw; do
        ws_source=$WS_SRC/src/$base.c
        if [ -f "$ws_patch_dir/src/$base.c" ]; then
            ws_source=$ws_patch_dir/src/$base.c
        fi
        echo "==> AppKit WindowServer client $base.c"
        "${compiler[@]}" --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5 \
            -isysroot "$SDK" -O2 -fno-stack-protector \
            -D_DEFAULT_SOURCE -D_BSD_SOURCE \
            -I"$WS_SRC/include" -I"$WS_SRC/src" \
            -I"$ROOT/third_party/pearOS-SkyLight/include" \
            -c "$ws_source" -o "$OBJ/appkit/ws-$base.o" >>"$LOG" 2>&1
        objects+=("$OBJ/appkit/ws-$base.o")
    done
    "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
        -c "$ROOT/src/display/appkit_compat.m" \
        -o "$OBJ/appkit/appkit-compat.o" >>"$LOG" 2>&1
    "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
        -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
        -c "$ROOT/src/display/appkit_textcontainer_compat.m" \
        -o "$OBJ/appkit/appkit-textcontainer-compat.o" >>"$LOG" 2>&1
    "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
        -I"$APPKIT_PATCHED/decompiled/src" \
        -c "$ROOT/src/display/appkit_event_monitors.m" \
        -o "$OBJ/appkit/appkit-event-monitors.o" >>"$LOG" 2>&1
    "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
        -I"$APPKIT_PATCHED/decompiled/src" \
        -I"$QUARTZCORE_SRC/include" \
        -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
        -c "$ROOT/src/display/appkit_terminal_compat.m" \
        -o "$OBJ/appkit/appkit-terminal-compat.o" >>"$LOG" 2>&1
    local appkit_extra=()
    for extra in appkit_window_api appkit_launchservices \
        appkit_outline_compat appkit_browser_compat \
        appkit_toolbar_compat appkit_filehandle_compat \
        pear_theme appkit_appearance appkit_window_chrome; do
        if [ -f "$ROOT/src/display/$extra.m" ]; then
            echo "==> AppKit compatibility $extra.m"
            "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
                -I"$APPKIT_PATCHED/decompiled/src" \
                -I"$QUARTZCORE_SRC/include" \
                -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
                -c "$ROOT/src/display/$extra.m" \
                -o "$OBJ/appkit/$extra.o" >>"$LOG" 2>&1
            objects+=("$OBJ/appkit/$extra.o")
        fi
    done
    if [ -f "$ROOT/src/display/pear_dock_client.m" ]; then
        echo "==> AppKit Dock client pear_dock_client.m"
        "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
            -I"$APPKIT_PATCHED/decompiled/src" \
            -I"$QUARTZCORE_SRC/include" \
            -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
            -c "$ROOT/src/display/pear_dock_client.m" \
            -o "$OBJ/appkit/pear_dock_client.o" >>"$LOG" 2>&1
        objects+=("$OBJ/appkit/pear_dock_client.o")
    elif [ -f "$ROOT/src/display/pear_dock_client.c" ]; then
        echo "==> AppKit Dock client pear_dock_client.c"
        "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
            -I"$APPKIT_PATCHED/decompiled/src" \
            -I"$QUARTZCORE_SRC/include" \
            -c "$ROOT/src/display/pear_dock_client.c" \
            -o "$OBJ/appkit/pear_dock_client.o" >>"$LOG" 2>&1
        objects+=("$OBJ/appkit/pear_dock_client.o")
    fi
    objects+=("$OBJ/appkit/appkit-compat.o" \
        "$OBJ/appkit/appkit-textcontainer-compat.o" \
        "$OBJ/appkit/appkit-event-monitors.o" \
        "$OBJ/appkit/appkit-terminal-compat.o" "${COREUI_OBJECTS[@]}")
    "$LD" "${LINK_FLAGS[@]}" \
        -install_name /System/Library/Frameworks/AppKit.framework/Versions/A/AppKit \
        "${objects[@]}" -o "$APPKIT_FRAMEWORK/Versions/A/AppKit" >>"$LOG" 2>&1
    if llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
        grep -Eq '^(__NSAddKeyValueDependency|__NSViewValidateRect|_NS(Font|ForegroundColor|ParagraphStyle)AttributeInDictionary|_NSCurrentGraphicsPort|_NSConvertGlyphsToPackedGlyphs|_NS(Attachment|SpellingState|StrikethroughColor|UnderlineColor)AttributeName|_OBJC_CLASS_\$_NSRangeArray)$'; then
        echo "build-desktop-frameworks.sh: AppKit has unresolved local compatibility helpers" >&2
        exit 1
    fi
    if llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
        grep -Eq '^_OBJC_(CLASS|METACLASS)_\$_NSActionCell$'; then
        echo "build-desktop-frameworks.sh: NSActionCell superclass was not linked into AppKit" >&2
        exit 1
    fi
    if llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" | grep -q '^_ws_'; then
        echo "build-desktop-frameworks.sh: WindowServer client transport has unresolved ws_* imports" >&2
        llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" | grep '^_ws_' >&2
        exit 1
    fi
    for symbol in _NSFrameRectWithWidth _NSStrikethroughStyleAttributeName \
        _NSDocumentTypeDocumentAttribute _NSPlainTextDocumentType \
        _NSHTMLTextDocumentType _NSRTFTextDocumentType _NSRTFDTextDocumentType \
        _NSCharacterEncodingDocumentAttribute _NSStrokeWidthAttributeName \
        _NSFontTraitsAttribute _NSFontWeightTrait _NSObservedObjectKey \
        _NSObservedKeyPathKey _NSOptionsKey _NSImageNameApplicationIcon \
        _NSImageNameCaution _NSImageNameNetwork \
        _NSCollectionElementKindSectionHeader _NSSharingServiceNameComposeEmail \
        _NSTableViewSelectionDidChangeNotification \
        _NSViewFrameDidChangeNotification _NSWindowDidBecomeKeyNotification \
        _NSWindowDidResignKeyNotification _NSUpdateDynamicServices _NSRectClip \
        _NSPasteboardTypePNG _NSPasteboardTypeRTF _NSPasteboardTypeRTFD; do
        if ! llvm-nm -g --defined-only "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
            awk -v symbol="$symbol" '$NF == symbol { found = 1 } END { exit !found }'; then
            echo "build-desktop-frameworks.sh: AppKit is missing $symbol" >&2
            exit 1
        fi
    done
    # Finder calls this struct-returning selector on NSString. A zero-context
    # patch previously attached it to NSView and compiled without warning.
    for method in 'boundingRectWithSize:options:attributes:' \
        'drawWithRect:options:attributes:' 'localizedCaseInsensitiveContainsString:'; do
        if ! llvm-nm -a "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
            rg -F -- "-[NSString(OpenDrawing) $method]" >/dev/null; then
            echo "build-desktop-frameworks.sh: NSString drawing implementation missing: $method" >&2
            exit 1
        fi
    done
    for selector in '-[NSImage initWithCGImage:size:]' \
        '+[NSRunningApplication runningApplicationWithProcessIdentifier:]' \
        '-[NSRunningApplication icon]' '-[NSWorkspace iconForFile:]' \
        '-[NSWorkspace iconForFileType:]'; do
        if ! llvm-nm -a "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
            rg -F -- "$selector" >/dev/null; then
            echo "build-desktop-frameworks.sh: shared icon API implementation missing: $selector" >&2
            exit 1
        fi
    done
    for class_symbol in '_OBJC_CLASS_$_NSLayoutManager' \
        '_OBJC_CLASS_$_NSTextStorage' '_OBJC_CLASS_$_NSTypesetter' \
        '_OBJC_CLASS_$_NSGlyphGenerator'; do
        if ! llvm-nm -g --defined-only "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
            awk -v symbol="$class_symbol" '$NF == symbol { found = 1 } END { exit !found }'; then
            echo "build-desktop-frameworks.sh: TextKit implementation missing $class_symbol" >&2
            exit 1
        fi
    done
    ln -sfn A "$APPKIT_FRAMEWORK/Versions/Current"
    ln -sfn Versions/Current/AppKit "$APPKIT_FRAMEWORK/AppKit"
    ln -sfn Versions/Current/Headers "$APPKIT_FRAMEWORK/Headers"
    ln -sfn Versions/Current/Resources "$APPKIT_FRAMEWORK/Resources"
}

compile_smoke() {
	local object=$OBJ/appkit/appkit-smoke.o
	local output=$OUT/appkit-smoke
    echo "==> AppKit GUI smoke application"
    "${compiler[@]}" "${BASE_FLAGS[@]}" "${APPKIT_SOURCE_FLAGS[@]}" \
        -I"$QUARTZCORE_SRC/include" \
        -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
        -c "$ROOT/src/display/appkit_smoke.m" -o "$object" >>"$LOG" 2>&1
    "$LD" -arch x86_64 -platform_version macos 26.5 26.5 \
        -syslibroot "$SDK" -F"$FRAMEWORKS" \
        -F"$PD_FOUNDATION/System/Library/Frameworks" \
        -F"$PD_COREGRAPHICS/System/Library/Frameworks" \
        -F"$CORETEXT/System/Library/Frameworks" \
        -L"$PD_FOUNDATION/usr/lib" -L"$PD_COREGRAPHICS/usr/lib" \
        -L"$CORETEXT/usr/lib" -L"$PD_ONYX2D/usr/lib" -L"$PD_COREF/usr/lib" \
        -L"$PD_LIBOBJC/usr/lib" -L"$PD_LIBSYSTEM/usr/lib" \
        -L"$PD_LIBSYSTEM/usr/lib/system" -L"$SDK/usr/lib" \
        "$object" -framework AppKit \
        -framework QuartzCore -framework CoreGraphics -framework Foundation \
        -lCoreFoundation "$PD_LIBOBJC/usr/lib/libobjc.A.dylib" \
        "$PD_LIBSYSTEM/usr/lib/libSystem.B.dylib" \
        -o "$output" >>"$LOG" 2>&1
	file "$output"
}

compile_quartzcore
compile_coreui
compile_appkit
compile_smoke
file "$QC_FRAMEWORK/Versions/A/QuartzCore" "$APPKIT_FRAMEWORK/Versions/A/AppKit"
