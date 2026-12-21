/*
 * NSGlyph is part of PureDarwin's AppKit NSFont header, but the selected
 * pearOS SDK header surface has not published that typedef yet. TextKit's
 * glyph storage ABI uses an unsigned 32-bit glyph value on x86-64.
 */
#ifndef PEAROS_PUREDARWIN_TEXTKIT_TYPES_H
#define PEAROS_PUREDARWIN_TEXTKIT_TYPES_H

typedef unsigned int NSGlyph;

/*
 * PureDarwin's historical headers rely on the full AppKit umbrella having
 * introduced these names first. TextKit's selected header sequence starts at
 * NSGlyphGenerator, so declare the framework-owned forward types explicitly.
 */
@class NSGraphicsContext, NSParagraphStyle, NSRulerMarker, NSRulerView;
@class NSView, NSWindow;
@protocol NSAnimatablePropertyContainer;

#endif /* PEAROS_PUREDARWIN_TEXTKIT_TYPES_H */
