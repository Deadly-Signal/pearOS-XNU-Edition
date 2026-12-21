/*
 * TextKit attribute helpers adapted from PureDarwin AppKit's
 * NSAttributedString.m, Copyright (c) 2006-2009 Christopher J. W. Lloyd.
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
#import <AppKit/NSAttributedString.h>
#import <AppKit/NSFont.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSParagraphStyle.h>

/* These additional keys are supplied by PureDarwin's attributed-string
 * implementation, while the common keys are owned by the BSD backend. */
NSString *const NSAttachmentAttributeName = @"NSAttachmentAttributeName";
NSString *const NSSpellingStateAttributeName = @"NSSpellingStateAttributeName";
NSString *const NSStrikethroughColorAttributeName = @"NSStrikethroughColorAttributeName";
NSString *const NSUnderlineColorAttributeName = @"NSUnderlineColorAttributeName";

CGContextRef NSCurrentGraphicsPort(void) {
    return [[NSGraphicsContext currentContext] CGContext];
}

/* PureDarwin NSFont's native-short packing excludes control and null glyphs. */
int NSConvertGlyphsToPackedGlyphs(NSGlyph *glyphs, int length,
                                 NSMultibyteGlyphPacking packing, char *output) {
    CGGlyph *packed = (CGGlyph *)output;
    int count = 0;
    (void)packing;
    for (int i = 0; i < length; i++) {
        if (glyphs[i] != NSNullGlyph && glyphs[i] != NSControlGlyph)
            packed[count++] = glyphs[i];
    }
    return count * 2;
}

/* The BSD backend owns the attribute constants; reuse those rather than
 * compiling PureDarwin's entire NSAttributedString category a second time. */
NSFont *NSFontAttributeInDictionary(NSDictionary *dictionary) {
    NSFont *font = [dictionary objectForKey:NSFontAttributeName];
    if (font != nil && ![font isKindOfClass:[NSFont class]] &&
        [font respondsToSelector:@selector(copyName)] &&
        [font respondsToSelector:@selector(pointSize)]) {
        NSString *name = [(id)font performSelector:@selector(copyName)];
        CGFloat size = [font pointSize];
        font = [NSFont fontWithName:name size:size];
        [name release];
    }
    if (font == nil)
        font = [NSFont fontWithName:@"Inter-Regular" size:12.0];
    return font;
}

NSColor *NSForegroundColorAttributeInDictionary(NSDictionary *dictionary) {
    NSColor *color = [dictionary objectForKey:NSForegroundColorAttributeName];
    return color != nil ? color : [NSColor blackColor];
}

NSParagraphStyle *NSParagraphStyleAttributeInDictionary(NSDictionary *dictionary) {
    NSParagraphStyle *style = [dictionary objectForKey:NSParagraphStyleAttributeName];
    return style != nil ? style : [NSParagraphStyle defaultParagraphStyle];
}
