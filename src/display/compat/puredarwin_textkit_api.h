/*
 * Compile-time declarations required by PureDarwin TextKit 1 when it is
 * linked into pearOS's newer AppKit implementation. Runtime classes and
 * implementations remain supplied by the corresponding AppKit sources.
 */
#ifndef PEAROS_PUREDARWIN_TEXTKIT_API_H
#define PEAROS_PUREDARWIN_TEXTKIT_API_H

#import <AppKit/AppKitExport.h>
#import <AppKit/NSBezierPath.h>
#import <AppKit/NSFont.h>
#import <AppKit/NSTextAttachment.h>
#import <AppKit/NSTextContainer.h>
#import <AppKit/NSTextTab.h>
#import <AppKit/NSTextView.h>

enum {
	NSNullGlyph = 0,
	NSControlGlyph = 0xFFFFFF,
};

typedef enum {
	NSNativeShortGlyphPacking,
} NSMultibyteGlyphPacking;

typedef enum {
	NSLineSweepUp,
	NSLineSweepDown,
	NSLineSweepLeft,
	NSLineSweepRight,
} NSLineSweepDirection;

typedef enum {
	NSLineDoesntMove,
	NSLineMovesUp,
	NSLineMovesDown,
	NSLineMovesLeft,
	NSLineMovesRight,
} NSLineMovementDirection;

/* Keep legacy TextKit names mapped to pearOS's public path-style values. */
#define NSRoundLineCapStyle NSLineCapStyleRound
#define NSSquareLineCapStyle NSLineCapStyleSquare
#define NSLeftTextAlignment NSTextAlignmentLeft
#define NSRightTextAlignment NSTextAlignmentRight
#define NSCenterTextAlignment NSTextAlignmentCenter
#define NSJustifiedTextAlignment NSTextAlignmentJustified
#define NSNaturalTextAlignment NSTextAlignmentNatural

enum {
	NSAttachmentCharacter = 0xFFFC,
};

/*
 * These are established PureDarwin NSFont selectors used by TextKit 1. They
 * are not in pearOS's intentionally smaller public NSFont header yet.
 */
@interface NSFont (PearPureDarwinTextKit)
- (NSSize)advancementForGlyph:(NSGlyph)glyph;
- (CGFloat)defaultLineHeightForFont;
- (NSPoint)positionOfGlyph:(NSGlyph)current
            precededByGlyph:(NSGlyph)previous
                  isNominal:(BOOL *)isNominal;
- (unsigned)getGlyphs:(NSGlyph *)glyphs
        forCharacters:(unichar *)characters
               length:(unsigned)length;
- (void)getAdvancements:(NSSize *)advancements
              forGlyphs:(const NSGlyph *)glyphs
                  count:(unsigned)count;
@end

@interface NSTextView (PearPureDarwinTextKit)
- (NSPoint)textContainerOrigin;
@end

@interface NSTextContainer (PearPureDarwinTextKit)
- (NSSize)containerSize;
- (void)setContainerSize:(NSSize)size;
- (NSRect)lineFragmentRectForProposedRect:(NSRect)proposed
                            sweepDirection:(NSLineSweepDirection)sweep
                         movementDirection:(NSLineMovementDirection)movement
                              remainingRect:(NSRectPointer)remaining;
@end

@protocol NSTextAttachmentCell <NSObject>
- (NSSize)cellSize;
@end

#endif /* PEAROS_PUREDARWIN_TEXTKIT_API_H */
