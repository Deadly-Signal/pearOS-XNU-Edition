/* SPDX-License-Identifier: MIT
 * Window chrome properties for the open AppKit window backend.
 *
 * The open backend's OpenAttributes category only stored a background color
 * when an application set one and never redrew the window; this file owns the
 * appearance-aware default background, explicit background storage, and the
 * small window chrome queries the toolbar/sidebar layout needs.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSView.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include "pear_theme.h"
#include "OpenBackend.h"

/* Defined in appkit_toolbar_compat.m: height of the unified/toolbar chrome
 * reserved at the top of the content view (0 when the window has no toolbar). */
extern CGFloat PearToolbarHeightForWindow(NSWindow *window);

/* Semantic color provided by OpenColors.m (not declared in the pinned header). */
@interface NSColor (PearWindowChromeColors)
+ (NSColor *)windowBackgroundColor;
@end

static const void *kPearWindowBackgroundColorKey = &kPearWindowBackgroundColorKey;

@implementation NSWindow (PearWindowChrome)

/* The color explicitly assigned by the application, or nil when it still uses
 * the default.  OpenBackend asks for this so an explicit clearColor keeps the
 * WindowServer material visible while an unset background becomes light white
 * or dark grey. */
- (NSColor *)_pearExplicitBackgroundColor
{
    id color = objc_getAssociatedObject(self, kPearWindowBackgroundColorKey);
    return [color isKindOfClass:[NSColor class]] ? color : nil;
}

- (NSColor *)backgroundColor
{
    NSColor *explicitColor = [self _pearExplicitBackgroundColor];
    if (explicitColor) return explicitColor;
    return [NSColor windowBackgroundColor];
}

- (void)setBackgroundColor:(NSColor *)color
{
    if (color)
        objc_setAssociatedObject(self, kPearWindowBackgroundColorKey, color,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    else
        objc_setAssociatedObject(self, kPearWindowBackgroundColorKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    OpenWindowDisplay(self);
}

- (void)pearLayoutWindowToolbar
{
    /* Defined in appkit_toolbar_compat.m. */
    extern void PearLayoutWindowToolbar(NSWindow *window);
    PearLayoutWindowToolbar(self);
}

@end
