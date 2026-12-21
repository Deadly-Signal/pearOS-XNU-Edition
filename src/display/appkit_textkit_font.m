/*
 * Adapted from PureDarwin AppKit NSFont.m:
 * Copyright (c) 2006-2007 Christopher J. W. Lloyd <cjwl@objc.net>
 * Copyright (c) 2022-2024 Zoe Knox <zoe@ravynsoft.com>
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to
 * deal in the Software without restriction, including without limitation the
 * rights to use, copy, modify, merge, publish, distribute, sublicense, and/or
 * sell copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to inclusion of this notice and permission.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO MERCHANTABILITY, FITNESS FOR A
 * PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 * COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
 * WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
 * IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
#import "compat/puredarwin_textkit_types.h"
#import "compat/puredarwin_textkit_api.h"
#import <AppKit/NSGraphicsContext.h>
#import <CoreText/CoreText.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>

/* PureDarwin distinguishes the internal line gap from public leading for
 * substitute fonts. TextKit must use the same metric as CoreText's lines. */
extern CGFloat CTFontGetLineGapInternal(CTFontRef font);

@protocol PearTextKitCTFontPosition
- (CGPoint)positionOfGlyph:(CGGlyph)current
           precededByGlyph:(CGGlyph)previous
                 isNominal:(BOOL *)isNominal;
@end

@implementation NSFont (PearPureDarwinTextKit)

- (unsigned)getGlyphs:(NSGlyph *)glyphs
        forCharacters:(unichar *)characters
               length:(unsigned)length
{
    if (length == 0)
        return 0;
    if (!glyphs || !characters || (size_t)length > SIZE_MAX / sizeof(CGGlyph))
        return 0;

    /* Map the entire UTF-16 input at once, including surrogate pairs. */
    CGGlyph *mapped = malloc((size_t)length * sizeof(*mapped));
    if (!mapped)
        return 0;
    CTFontGetGlyphsForCharacters(self.CTFont, characters, mapped, length);
    for (unsigned i = 0; i < length; i++) {
        unichar c = characters[i];
        glyphs[i] = (c < ' ' || (c >= 0x7f && c <= 0x9f) ||
                     c == 0x200b || c == 0x2028 || c == 0x2029)
                        ? NSControlGlyph : mapped[i];
    }
    free(mapped);
    return length;
}

- (CGFloat)defaultLineHeightForFont
{
    CTFontRef font = self.CTFont;
    return round(CTFontGetAscent(font)) + round(fabs(CTFontGetDescent(font))) +
           round(CTFontGetLineGapInternal(font));
}

- (NSSize)advancementForGlyph:(NSGlyph)glyph
{
    CGGlyph cgGlyph = (CGGlyph)glyph;
    CGSize advance = CGSizeZero;
    CTFontGetAdvancesForGlyphs(self.CTFont, kCTFontOrientationDefault,
                               &cgGlyph, &advance, 1);
    return NSMakeSize(advance.width, advance.height);
}

- (NSPoint)positionOfGlyph:(NSGlyph)current
            precededByGlyph:(NSGlyph)previous
                  isNominal:(BOOL *)isNominal
{
    /* PureDarwin's KTFont implements this positioning, including its
     * previous-glyph-zero behavior. Supply storage for optional callers. */
    BOOL ignored = NO;
    CGPoint point = [(id<PearTextKitCTFontPosition>)self.CTFont
        positionOfGlyph:(CGGlyph)current precededByGlyph:(CGGlyph)previous
        isNominal:isNominal ? isNominal : &ignored];
    return NSMakePoint(point.x, point.y);
}

- (void)getAdvancements:(NSSize *)advancements
              forGlyphs:(const NSGlyph *)glyphs
                  count:(unsigned)count
{
    /* NSGlyph and CGGlyph have different widths. Convert individually rather
     * than casting the input or using an unbounded stack array. */
    for (unsigned i = 0; i < count; i++)
        advancements[i] = [self advancementForGlyph:glyphs[i]];
}

- (void)setInContext:(NSGraphicsContext *)context
{
    CGContextRef cgContext = [context CGContext];
    if (!cgContext)
        return;
    CGFontRef font = CTFontCopyGraphicsFont(self.CTFont, NULL);
    if (!font)
        return;
    CGContextSetFont(cgContext, font);
    CGFontRelease(font);
    CGContextSetFontSize(cgContext, self.pointSize);
    CGContextSetTextMatrix(cgContext, [context isFlipped]
        ? CGAffineTransformMake(1, 0, 0, -1, 0, 0)
        : CGAffineTransformIdentity);
}

- (void)set
{
    [self setInContext:[NSGraphicsContext currentContext]];
}

@end
