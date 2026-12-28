/* SPDX-License-Identifier: MIT
 * Shared NSToolbar presentation for the open AppKit window backend.
 *
 * NSToolbar models its identifiers and delegate-created items but the open
 * NSWindow has no titlebar view hierarchy of its own.  This compatibility
 * layer owns the toolbar host installed in the content view:
 *   - item ordering including fixed and flexible spaces (leading group,
 *     centred middle group, trailing group),
 *   - native views supplied by the application (NSSegmentedControl,
 *     NSSearchField/NSSearchToolbarItem, image buttons) and image-only
 *     NSToolbarItem / NSToolbarItemGroup / NSMenuToolbarItem items,
 *   - the unified title + toolbar chrome (title/subtitle drawn here, traffic
 *     lights drawn on top by OpenBackend) and the item row for plain titled
 *     windows with a toolbar,
 *   - appearance-aware background and ink (light/dark).
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSToolbar.h>
#import <AppKit/NSToolbarItem.h>
#import <AppKit/NSToolbarItemGroup.h>
#import <AppKit/NSButton.h>
#import <AppKit/NSPopUpButton.h>
#import <AppKit/NSSegmentedControl.h>
#import <AppKit/NSSearchField.h>
@interface NSImage (PearToolbarSymbolAPI)
+ (nullable instancetype)imageWithSystemSymbolName:(NSString *)name
                         accessibilityDescription:(nullable NSString *)description;
@end
#import <AppKit/NSSearchToolbarItem.h>
#import <AppKit/NSImage.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>
#include "pear_theme.h"

extern void OpenWindowDisplay(NSWindow *window);
/* Drawing selectors provided by appkit_window_api.m on the open AppKit
 * classes (not declared in the pinned decompiled headers). */
@interface NSBezierPath (PearToolbarPath)
- (void)fill;
- (void)stroke;
@end
@interface NSColor (PearToolbarColor)
- (void)setFill;
- (void)setStroke;
@end
extern NSMenuItem *PopupMenu(NSMenu *menu, CGFloat x, CGFloat y);
extern void OpenSendAction(SEL action, id target, id sender);

/* Geometry shared with OpenBackend / appkit_window_chrome: a window with a
 * toolbar uses a 44 pt item row; unified windows merge a 32 pt title row
 * above the item row (76 pt total, owned by this host). */
#define PEAR_TITLE_ROW_HEIGHT   32.0
#define PEAR_ITEM_ROW_HEIGHT    44.0
/* Unified windows use a single 52 pt chrome row containing the traffic lights,
 * the title/subtitle at the left and the toolbar items (matching the pearOS
 * reference and the 52 pt content insets applications hard-code). */
#define PEAR_UNIFIED_HEIGHT     52.0
#define PEAR_TOOLBAR_HEIGHT     44.0
#define PEAR_ITEM_HEIGHT        36.0
#define PEAR_CONTROL_HEIGHT     36.0
#define PEAR_FIXED_SPACE        17.5
#define PEAR_ITEM_GAP           16.0
#define PEAR_EDGE_MARGIN        8.0

/* NSWindow toolbarStyle values (appkit_window_api.m stores the NSInteger). */
enum { PearToolbarStyleUnified = 3, PearToolbarStyleUnifiedCompact = 4 };

static const void *kPearToolbarHostKey = &kPearToolbarHostKey;
static const void *kPearToolbarButtonItemKey = &kPearToolbarButtonItemKey;
static const void *kPearToolbarButtonIndexKey = &kPearToolbarButtonIndexKey;
static const void *kPearToolbarItemsReadyKey = &kPearToolbarItemsReadyKey;
static const void *kPearToolbarWidthKey = &kPearToolbarWidthKey;
static const void *kPearToolbarFlexItemKey = &kPearToolbarFlexItemKey;
static const void *kPearSegmentHoverKey = &kPearSegmentHoverKey;

static id PearToolbarValue(id object, SEL selector)
{
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static CGFloat PearToolbarTextWidth(NSString *text)
{
    if (![text length]) return 0;
    NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:13] };
    return [text sizeWithAttributes:attrs].width;
}

static BOOL PearToolbarItemIsFlexibleSpace(NSToolbarItem *item)
{
    NSString *ident = item.itemIdentifier ?: @"";
    return [ident containsString:@"FlexibleSpaceItemIdentifier"] ||
           [ident isEqualToString:@"NSToolbarFlexibleSpaceItem"] ||
           [ident isEqualToString:@"NSToolbarFlexibleSpaceItemIdentifier"];
}

static BOOL PearToolbarItemIsFixedSpace(NSToolbarItem *item)
{
    NSString *ident = item.itemIdentifier ?: @"";
    if (PearToolbarItemIsFlexibleSpace(item)) return NO;
    return [ident containsString:@"SpaceItemIdentifier"] ||
           [ident isEqualToString:@"NSToolbarSpaceItem"] ||
           [ident isEqualToString:@"NSToolbarSpaceItemIdentifier"] ||
           [ident containsString:@"SidebarTrackingSeparator"];
}

static BOOL PearToolbarWindowIsUnified(NSWindow *window)
{
    if (!window) return NO;
    if (([window styleMask] & (1u << 15)) != 0) return YES; /* FullSizeContentView */
    NSInteger style = 0;
    if ([window respondsToSelector:@selector(toolbarStyle)])
        style = ((NSInteger (*)(id, SEL))objc_msgSend)(window, @selector(toolbarStyle));
    return style == PearToolbarStyleUnified || style == PearToolbarStyleUnifiedCompact;
}

static NSToolbar *PearToolbarOfWindow(NSWindow *window)
{
    if (!window) return nil;
    id toolbar = PearToolbarValue(window, @selector(toolbar));
    return [toolbar isKindOfClass:[NSToolbar class]] ? toolbar : nil;
}

/* Height of the window chrome owned by the toolbar for a window:
 * 0 without a toolbar, 76 for unified full-size content windows (title row +
 * item row), 44 for a plain titlebar window whose toolbar sits below it. */
CGFloat PearToolbarHeightForWindow(NSWindow *window)
{
    if (!PearToolbarOfWindow(window)) return 0;
    return PearToolbarWindowIsUnified(window) ? PEAR_UNIFIED_HEIGHT : PEAR_TOOLBAR_HEIGHT;
}

/* Horizontal origin of the unified window title, in window coordinates.
 * Finder's sidebar-delimited toolbar starts right of the sidebar with the
 * navigational Back/Forward group, and the title follows those arrows (as in
 * the pearOS reference).  Other unified windows keep the title beside the
 * traffic lights.  The backend draws the title at this x and the host draws
 * the subtitle there. */
static const void *kPearTitleOriginKey = &kPearTitleOriginKey;
CGFloat PearToolbarTitleOriginX(NSWindow *window)
{
    NSNumber *stored = window ? objc_getAssociatedObject(window, kPearTitleOriginKey) : nil;
    return stored ? stored.doubleValue : 108.0;
}

/* Width of the leading sidebar pane when the window hosts an
 * NSSplitViewController with a sidebar item; 0 for ordinary windows. */
static CGFloat PearToolbarSidebarWidth(NSWindow *window)
{
    id vc = PearToolbarValue(window, @selector(contentViewController));
    id items = vc ? PearToolbarValue(vc, @selector(splitViewItems)) : nil;
    if ([items isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)items) {
            if (![item respondsToSelector:@selector(behavior)]) continue;
            NSInteger behavior = ((NSInteger (*)(id, SEL))objc_msgSend)(item, @selector(behavior));
            if (behavior != 1) continue; /* NSSplitViewItemBehaviorSidebar */
            id itemVC = PearToolbarValue(item, @selector(viewController));
            NSView *pane = itemVC ? (NSView *)PearToolbarValue(itemVC, @selector(view)) : nil;
            if ([pane isKindOfClass:[NSView class]] && pane.frame.size.width > 1)
                return pane.frame.size.width;
        }
    }
    return 0;
}

/* ------------------------------------------------------------- image drawing */

@interface NSImage (PearToolbarDrawing)
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect
         operation:(NSInteger)op fraction:(CGFloat)fraction;
@end

/* Draw an NSImage centred in a box, honouring the glyph's aspect ratio and
 * never scaling it above its natural point size. */
static void PearToolbarDrawImage(NSImage *image, CGRect box, CGFloat alpha)
{
    if (!image) return;
    CGSize size = image.size;
    if (!isfinite(size.width) || !isfinite(size.height) ||
        size.width <= 0 || size.height <= 0)
        return;
    CGFloat side = MIN(box.size.width, box.size.height);
    CGFloat scale = MIN(side / size.width, side / size.height);
    if (scale > 1.0) scale = 1.0;
    CGFloat w = size.width * scale, h = size.height * scale;
    CGRect destination = CGRectMake(round(box.origin.x + (box.size.width - w) / 2.0),
                                    round(box.origin.y + (box.size.height - h) / 2.0),
                                    w, h);
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    CGContextSaveGState(cg);
    if (alpha < 0.999) CGContextSetAlpha(cg, alpha);
    [image drawInRect:destination fromRect:CGRectZero operation:2 fraction:1];
    CGContextRestoreGState(cg);
}

/* ---------------------------------------------------------- toolbar buttons */

/* A toolbar button renders an item image (or its title as a fallback)
 * centred on the toolbar host, with a soft selected/pressed capsule and
 * appearance-aware ink.  Subclassing NSButton keeps hit testing and
 * target/action wiring the same as the rest of the open backend. */
@interface PearToolbarButton : NSButton
@property (nonatomic, strong) NSImage *pearImage;
@property (nonatomic, copy) NSString *pearTitle;
@property (nonatomic) BOOL pearEnabled;
@property (nonatomic) BOOL pearHovered;
@property (nonatomic) BOOL pearSelected;
@property (nonatomic) BOOL pearPopsMenu;
@property (nonatomic) BOOL pearShowsChevron;
@property (nonatomic, weak) id pearInvokeTarget;
@property (nonatomic) SEL pearInvokeSelector;
@property (nonatomic, strong) id pearInvokeArgument;
@property (nonatomic, strong) id pearItem;
@property (nonatomic, strong) id pearGroup;
@property (nonatomic, strong) id pearVisualGroup;
@property (nonatomic) NSInteger pearIndex;
@end

@implementation PearToolbarButton {
    BOOL _pearPressed;
    BOOL _pearHovered;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        _pearEnabled = YES;
        _pearIndex = -1;
    }
    return self;
}

- (BOOL)acceptsFirstResponder { return NO; }

- (NSImage *)_pearCurrentImage
{
    /* Query the item first so an app that re-inks a symbol when the
     * appearance changes (Finder) is reflected without reinstalling.
     * Pop-up toolbar items carry their glyph on the hidden title item of
     * the pop-up's menu (Finder's Group By / Action), which is updated by
     * -refreshToolbarInk after the toolbar is installed. */
    if (_pearItem) {
        id image = PearToolbarValue(_pearItem, @selector(image));
        if ([image isKindOfClass:[NSImage class]]) return image;
        id view = PearToolbarValue(_pearItem, @selector(view));
        image = PearToolbarValue(view, @selector(image));
        if ([image isKindOfClass:[NSImage class]]) return image;
        if (view && [view respondsToSelector:@selector(menu)]) {
            NSMenu *menu = [view menu];
            NSMenuItem *first = menu.itemArray.firstObject;
            if (first && [first.image isKindOfClass:[NSImage class]])
                return first.image;
        }
    }
    return _pearImage;
}

- (void)drawRect:(NSRect)dirty
{
    (void)dirty;
    NSRect b = self.bounds;
    BOOL dark = PearThemeIsDark();
    if (_pearSelected || _pearPressed) {
        /* segmented toolbar groups: light grey capsule (230), translucent in dark */
        NSBezierPath *capsule = [NSBezierPath bezierPathWithRoundedRect:CGRectInset(b, 2, 4)
                                                                xRadius:14 yRadius:14];
        if (dark) {
            CGFloat a = _pearPressed ? 0.24 : 0.18;
            [[NSColor colorWithCalibratedWhite:1 alpha:a] setFill];
        } else {
            if (_pearPressed) [[NSColor colorWithCalibratedWhite:0.82 alpha:1] setFill];
            else [[NSColor colorWithCalibratedWhite:230.0 / 255.0 alpha:1] setFill];
        }
        [capsule fill];
    } else if (_pearHovered) {
        NSBezierPath *capsule = [NSBezierPath bezierPathWithRoundedRect:CGRectInset(b, 2, 2)
                                                                xRadius:12 yRadius:12];
        if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.08] setFill];
        else [[NSColor colorWithCalibratedWhite:0 alpha:0.05] setFill];
        [capsule fill];
    }
    CGFloat alpha = _pearEnabled ? 1.0 : 0.30;
    NSImage *image = [self _pearCurrentImage];
    if (image) {
        CGRect box = CGRectInset(b, 7, 7);
        if (_pearShowsChevron) {
            /* Group By's arrowPosition 2 puts a small disclosure chevron
             * beside its glyph, matching the pearOS Finder reference. */
            box.size.width -= 10;
            PearToolbarDrawImage(image, box, alpha);
            NSImage *chevron = [NSImage imageWithSystemSymbolName:@"chevron.down"
                                           accessibilityDescription:nil];
            if (chevron) {
                CGRect chevronBox = CGRectMake(CGRectGetMaxX(box) + 1,
                                               CGRectGetMinY(b) + (b.size.height - 11) / 2.0,
                                               10, 11);
                PearToolbarDrawImage(chevron, chevronBox, alpha * 0.75);
            }
        } else {
            PearToolbarDrawImage(image, box, alpha);
        }
        return;
    }
    NSString *title = _pearTitle ?: @"";
    if (!title.length) return;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13],
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:(dark ? 1 : 0) alpha:alpha * 0.85]
    };
    CGSize ts = [title sizeWithAttributes:attrs];
    [title drawAtPoint:CGPointMake(round(b.origin.x + (b.size.width - ts.width) / 2.0),
                                   round(b.origin.y + (b.size.height - ts.height) / 2.0))
        withAttributes:attrs];
}

- (void)mouseDown:(NSEvent *)event
{
    (void)event;
    _pearPressed = YES;
    [self display];
}

- (void)mouseUp:(NSEvent *)event
{
    _pearPressed = NO;
    [self display];
    CGPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
    if (CGRectContainsPoint(self.bounds, p) && _pearEnabled && [self action])
        [[self target] performSelector:[self action] withObject:self];
}

- (void)mouseEntered:(NSEvent *)event
{
    (void)event;
    _pearHovered = YES;
    [self display];
}

- (void)mouseExited:(NSEvent *)event
{
    (void)event;
    _pearHovered = NO;
    [self display];
}

- (void)setEnabled:(BOOL)enabled
{
    [super setEnabled:enabled];
    _pearEnabled = enabled;
    [self display];
}

@end

/* Only controls assigned the same visual group share a bezel. Applications
 * can therefore pair adjacent image buttons without merging unrelated items. */
static BOOL PearToolbarButtonsShareGroup(NSView *left, NSView *right)
{
    if (![left isKindOfClass:[PearToolbarButton class]] ||
        ![right isKindOfClass:[PearToolbarButton class]]) return NO;
    id group = [(PearToolbarButton *)left pearVisualGroup];
    return group && group == [(PearToolbarButton *)right pearVisualGroup];
}

/* The four-way select-one view switcher in Finder has 2 pt of horizontal
 * breathing room inside its bezel; momentary navigation groups remain snug. */
static CGFloat PearToolbarGroupPadding(NSView *view)
{
    if (![view isKindOfClass:[PearToolbarButton class]]) return 0;
    id group = [(PearToolbarButton *)view pearGroup];
    if (!group || ![group respondsToSelector:@selector(selectionMode)]) return 0;
    NSInteger mode = ((NSInteger (*)(id, SEL))objc_msgSend)(group, @selector(selectionMode));
    id items = PearToolbarValue(group, @selector(subitems));
    return mode == 0 && [items isKindOfClass:[NSArray class]] &&
           [(NSArray *)items count] > 2 ? 2.0 : 0.0;
}

static void PearToolbarDrawCapsule(NSRect frame, BOOL dark);

/* -------------------------------------------------- NSSegmentedControl view */

/* The open AppKit NSSegmentedControl stores its segments but has no drawing
 * or mouse handling of its own; toolbar hosts add the application's control
 * directly, so give it the light/dark capsule look here. */
static CGFloat PearSegmentedSegmentWidth(NSSegmentedControl *control, NSInteger index)
{
    CGFloat width = [control widthForSegment:index];
    if (width > 0) return width;
    NSString *label = [control labelForSegment:index] ?: @"";
    if (label.length) return ceil(PearToolbarTextWidth(label)) + 24.0;
    SEL imageSel = @selector(imageForSegment:);
    if ([control respondsToSelector:imageSel]) {
        id image = ((id (*)(id, SEL, NSInteger))objc_msgSend)(control, imageSel, index);
        if ([image isKindOfClass:[NSImage class]]) return 36.0;
    }
    return 28.0;
}

static CGFloat PearSegmentedControlWidth(NSSegmentedControl *control)
{
    NSInteger count = [control segmentCount];
    if (count <= 0) return 0;
    CGFloat total = 2.0;
    for (NSInteger i = 0; i < count; i++) total += PearSegmentedSegmentWidth(control, i);
    return total;
}

@implementation NSSegmentedControl (PearToolbarDrawing)

- (void)drawRect:(NSRect)dirty
{
    (void)dirty;
    NSRect b = self.bounds;
    NSInteger count = [self segmentCount];
    if (count <= 0) return;
    BOOL dark = PearThemeIsDark();
    /* The toolbar paints the bezel outside the child view's frame clip. */
    if (![self.superview isKindOfClass:NSClassFromString(@"PearToolbarHost")])
        PearToolbarDrawCapsule(b, dark);

    NSInteger selected = [self selectedSegment];
    CGFloat x = 1.0;
    for (NSInteger i = 0; i < count; i++) {
        CGFloat width = PearSegmentedSegmentWidth(self, i);
        NSRect seg = NSMakeRect(x, 1.0, width, b.size.height - 2.0);
        BOOL enabled = YES;
        SEL enabledSel = @selector(isEnabledForSegment:);
        if ([self respondsToSelector:enabledSel])
            enabled = ((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(self, enabledSel, i) != NO;
        NSInteger hovered = [objc_getAssociatedObject(self, kPearSegmentHoverKey) integerValue] - 1;
        if (i == selected || (enabled && i == hovered)) {
            NSRect selectedFrame = CGRectInset(seg, 1, 1);
            CGFloat radius = MIN(16.0, selectedFrame.size.height / 2.0);
            NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:selectedFrame
                                                                 xRadius:radius
                                                                 yRadius:radius];
            if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:(i == selected ? 0.20 : 0.08)] setFill];
            else [[NSColor colorWithCalibratedWhite:0 alpha:(i == selected ? 0.10 : 0.05)] setFill];
            [pill fill];
        }
        if (i > 0) {
            [[NSColor colorWithCalibratedWhite:(dark ? 1 : 0)
                                          alpha:(dark ? 0.12 : 0.06)] setFill];
            NSRectFill(NSMakeRect(round(x), 8, 1, MAX(0, b.size.height - 16)));
        }
        CGFloat alpha = enabled ? 0.88 : 0.32;
        NSColor *ink = [NSColor colorWithCalibratedWhite:(dark ? 1 : 0) alpha:alpha];
        id image = nil;
        SEL imageSel = @selector(imageForSegment:);
        if ([self respondsToSelector:imageSel])
            image = ((id (*)(id, SEL, NSInteger))objc_msgSend)(self, imageSel, i);
        if ([image isKindOfClass:[NSImage class]]) {
            PearToolbarDrawImage(image, CGRectInset(seg, 5, 5), alpha);
        } else {
            NSString *label = [self labelForSegment:i] ?: @"";
            if (label.length) {
                NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:13],
                                         NSForegroundColorAttributeName: ink };
                CGSize ts = [label sizeWithAttributes:attrs];
                [label drawAtPoint:CGPointMake(round(seg.origin.x + (seg.size.width - ts.width) / 2.0),
                                               round(seg.origin.y + (seg.size.height - ts.height) / 2.0))
                    withAttributes:attrs];
            }
        }
        x += width;
    }
}

- (void)pearToolbarHoverAtPoint:(NSPoint)point
{
    NSInteger hit = -1;
    CGFloat x = 1.0;
    if (CGRectContainsPoint(self.bounds, point)) {
        for (NSInteger i = 0; i < self.segmentCount; i++) {
            CGFloat width = PearSegmentedSegmentWidth(self, i);
            if (point.x >= x && point.x < x + width) { hit = i; break; }
            x += width;
        }
    }
    NSNumber *old = objc_getAssociatedObject(self, kPearSegmentHoverKey);
    if (old.integerValue == hit + 1) return;
    objc_setAssociatedObject(self, kPearSegmentHoverKey, @(hit + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event
{
    NSInteger count = [self segmentCount];
    if (count <= 0) return;
    CGPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
    if (!CGRectContainsPoint(self.bounds, p)) return;
    CGFloat x = 1.0;
    NSInteger hit = -1;
    for (NSInteger i = 0; i < count; i++) {
        CGFloat width = PearSegmentedSegmentWidth(self, i);
        if (p.x >= x && p.x < x + width) { hit = i; break; }
        x += width;
    }
    if (hit < 0) return;
    SEL enabledSel = @selector(isEnabledForSegment:);
    if ([self respondsToSelector:enabledSel] &&
        !((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(self, enabledSel, hit))
        return;
    /* trackingMode is an NSInteger enum, not an object. */
    SEL trackingSel = @selector(trackingMode);
    NSInteger mode = [self respondsToSelector:trackingSel]
        ? ((NSInteger (*)(id, SEL))objc_msgSend)(self, trackingSel) : 0;
    NSInteger previousSegment = -1;
    BOOL restoreSegment = NO;
    if (mode == 0) {
        [self setSelectedSegment:hit];                          /* select one */
    } else if (mode == 1) {                                     /* select any */
        SEL selectedAt = @selector(isSelectedForSegment:);
        BOOL on = [self respondsToSelector:selectedAt] &&
            ((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(self, selectedAt, hit) != NO;
        SEL setSeg = @selector(setSelected:forSegment:);
        if ([self respondsToSelector:setSeg])
            ((void (*)(id, SEL, BOOL, NSInteger))objc_msgSend)(self, setSeg, !on, hit);
    } else {
        /* Momentary segmented controls must expose the hit segment to their
         * action, but must restore the previous visual state afterwards. */
        previousSegment = [self selectedSegment];
        restoreSegment = YES;
        [self setSelectedSegment:hit];
    }
    [self setNeedsDisplay:YES];
    id target = PearToolbarValue(self, @selector(target));
    SEL action = nil;
    if ([self respondsToSelector:@selector(action)])
        action = ((SEL (*)(id, SEL))objc_msgSend)(self, @selector(action));
    @try {
        if (target && action && [target respondsToSelector:action])
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, self);
    } @finally {
        if (restoreSegment) {
            [self setSelectedSegment:previousSegment];
            [self setNeedsDisplay:YES];
        }
    }
}

@end

/* ---------------------------------------------------------------- the host */

/* Shared raised bezel for a toolbar control cluster. The shadow and hairline
 * are intentionally low contrast so the capsule reads on a white title row. */
static void PearToolbarDrawCapsule(NSRect frame, BOOL dark)
{
    if (frame.size.height < 36.0) {
        frame.origin.y -= (36.0 - frame.size.height) / 2.0;
        frame.size.height = 36.0;
    }
    NSBezierPath *bezel = [NSBezierPath bezierPathWithRoundedRect:
                           CGRectInset(frame, 0.5, 0.0)
                                                       xRadius:18 yRadius:18];
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    CGColorRef shadow = CGColorCreateGenericRGB(0, 0, 0, dark ? 0.13 : 0.09);
    if (cg && shadow) {
        CGContextSaveGState(cg);
        CGContextSetShadowWithColor(cg, CGSizeMake(0, -3), 10.0, shadow);
    }
    if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.09] setFill];
    else [[NSColor colorWithCalibratedWhite:1 alpha:1.0] setFill];
    [bezel fill];
    if (cg && shadow) CGContextRestoreGState(cg);
    if (shadow) CGColorRelease(shadow);
    if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.12] setStroke];
    /* Reference capsules have no hairline outline; their soft shadow and
     * white fill provide the separation from the titlebar. */
    if (dark) {
        bezel.lineWidth = 0.75;
        [bezel stroke];
    }
}

@interface PearToolbarHost : NSView
@property (nonatomic, weak) NSWindow *pearWindow;
@property (nonatomic, strong) NSToolbar *toolbar;
@property (nonatomic) BOOL pearUnified;
- (void)reloadToolbarItems;
- (void)layoutToolbarItems;
- (void)activateToolbarItem:(id)sender;
- (void)expandSearchField:(NSView *)field;
- (void)pearCancelSearch:(id)sender;
@end

static void PearInvokeToolbarItem(id item, NSInteger index)
{
    if (!item) return;
    id target = PearToolbarValue(item, @selector(target));
    SEL action = NULL;
    if ([item respondsToSelector:@selector(action)])
        action = ((SEL (*)(id, SEL))objc_msgSend)(item, @selector(action));
    if (target && action && [target respondsToSelector:action]) {
        ((void (*)(id, SEL, id))objc_msgSend)(target, action, item);
        return;
    }

    /* Some toolbar delegates attach the target/action to a view item (not the
     * NSToolbarItem). Preserve that action when presenting a shared button. */
    NSView *view = PearToolbarValue(item, @selector(view));
    SEL setSegment = @selector(setSelectedSegment:);
    if (index >= 0 && [view respondsToSelector:setSegment])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(view, setSegment, index);
    target = PearToolbarValue(view, @selector(target));
    if ([view respondsToSelector:@selector(action)])
        action = ((SEL (*)(id, SEL))objc_msgSend)(view, @selector(action));
    if (target && action && [target respondsToSelector:action])
        ((void (*)(id, SEL, id))objc_msgSend)(target, action, view);
}

/* Screen coordinates (bottom-left origin) of a view inside a window, using the
 * frame chain to the content view plus the open backend's window frame. */
static CGPoint PearToolbarScreenOriginForView(NSView *view, NSWindow *window)
{
    CGPoint origin = CGPointZero;
    NSView *v = view;
    while (v) {
        CGRect f = v.frame;
        origin.x += f.origin.x;
        origin.y += f.origin.y;
        if ([v isKindOfClass:[NSWindow class]]) break;
        NSView *superview = [v superview];
        if (!superview) break;
        v = superview;
    }
    CGRect wf = CGRectZero;
    if (window && [window respondsToSelector:@selector(_openFrame)])
        wf = ((CGRect (*)(id, SEL))objc_msgSend)(window, @selector(_openFrame));
    return CGPointMake(wf.origin.x + origin.x, wf.origin.y + origin.y);
}

@implementation PearToolbarHost {
    NSMutableArray<NSView *> *_toolbarControls;
    /* Layout elements in toolbar order: an NSArray of NSView (a group of
     * adjacent controls) or an NSNumber (0 fixed space, 1 flexible space). */
    NSMutableArray *_elements;
    /* Per-element flag: this group holds the window's leading navigational
     * items (Finder's Back/Forward), which the title follows. */
    NSMutableIndexSet *_navigationalGroups;
    BOOL _pearUnified;
}
@synthesize pearUnified = _pearUnified;
@synthesize pearWindow = _pearWindow;

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        _toolbarControls = [NSMutableArray array];
        _elements = [NSMutableArray array];
        _navigationalGroups = [NSMutableIndexSet indexSet];
    }
    return self;
}

- (BOOL)isFlipped { return NO; }

- (void)setToolbar:(NSToolbar *)toolbar
{
    if (_toolbar == toolbar) return;
    _toolbar = toolbar;
    [self reloadToolbarItems];
}

/* Width of an application-supplied control: native segmented/search/popup
 * sizing, or a stable default for the shared image button. */
- (CGFloat)_widthForView:(NSView *)view item:(NSToolbarItem *)item
{
    NSNumber *stored = objc_getAssociatedObject(view, kPearToolbarWidthKey);
    if (stored) return [stored doubleValue];
    CGFloat width = 0;
    if ([view isKindOfClass:[NSSegmentedControl class]]) {
        width = PearSegmentedControlWidth((NSSegmentedControl *)view);
    } else if ([view isKindOfClass:[NSSearchField class]] ||
               [view isKindOfClass:[NSTextField class]]) {
        width = view.frame.size.width;
        if (width <= 1 && item) {
            /* preferredWidthForSearchField is a CGFloat property: reading it
             * through the id-returning helper would retain garbage. */
            SEL preferredSel = @selector(preferredWidthForSearchField);
            if ([item respondsToSelector:preferredSel])
                width = ((CGFloat (*)(id, SEL))objc_msgSend)(item, preferredSel);
        }
        if (width <= 1) width = 180;
    } else if ([view isKindOfClass:[NSButton class]]) {
        width = view.frame.size.width > 1 ? view.frame.size.width : 36;
    } else {
        width = view.frame.size.width > 1 ? view.frame.size.width : 36;
    }
    if (width < 20) width = 20;
    width = ceil(width);
    objc_setAssociatedObject(view, kPearToolbarWidthKey, @(width),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return width;
}

- (void)_addControlView:(NSView *)view width:(CGFloat)width
{
    objc_setAssociatedObject(view, kPearToolbarWidthKey, @(ceil(width)),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [_toolbarControls addObject:view];
}

- (PearToolbarButton *)_newButtonForItem:(NSToolbarItem *)item
                                  index:(NSInteger)index
                                  title:(NSString *)title
                                  width:(CGFloat)width
                                  group:(id)group
{
    PearToolbarButton *button = [[PearToolbarButton alloc] initWithFrame:NSZeroRect];
    button.pearItem = item;
    button.pearGroup = group;
    button.pearVisualGroup = group;
    button.pearIndex = index;
    button.pearTitle = title ?: item.label ?: @"";
    BOOL enabled = item ? item.isEnabled : YES;
    if (group && index >= 0) {
        id subitems = PearToolbarValue(group, @selector(subitems));
        if ([subitems isKindOfClass:[NSArray class]] &&
            index < (NSInteger)[(NSArray *)subitems count]) {
            NSToolbarItem *sub = subitems[(NSUInteger)index];
            enabled = sub.isEnabled;
            if (sub.label.length) button.pearTitle = sub.label;
            id subimage = PearToolbarValue(sub, @selector(image));
            if ([subimage isKindOfClass:[NSImage class]]) button.pearImage = subimage;
            button.pearItem = sub;
        }
    }
    if (item && index >= 0 && !group) {
        NSView *view = PearToolbarValue(item, @selector(view));
        SEL segmentEnabled = @selector(isEnabledForSegment:);
        if ([view respondsToSelector:segmentEnabled])
            enabled = enabled && ((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(view, segmentEnabled, index);
    }
    if (!button.pearImage) {
        id image = item ? PearToolbarValue(item, @selector(image)) : nil;
        if ([image isKindOfClass:[NSImage class]]) button.pearImage = image;
    }
    if (!button.pearImage && item) {
        /* Group By / Action toolbar pop-ups carry their glyph on the hidden
         * title item of the item's menu; the app may re-ink it after install. */
        id view = PearToolbarValue(item, @selector(view));
        if (view && [view respondsToSelector:@selector(menu)]) {
            NSMenuItem *first = [[view menu] itemArray].firstObject;
            if ([first.image isKindOfClass:[NSImage class]]) button.pearImage = first.image;
            id cell = PearToolbarValue(view, @selector(cell));
            SEL arrowSelector = NSSelectorFromString(@"arrowPosition");
            NSInteger arrow = [cell respondsToSelector:arrowSelector]
                ? ((NSInteger (*)(id, SEL))objc_msgSend)(cell, arrowSelector) : 0;
            button.pearShowsChevron = (arrow == 2);
        }
    }
    button.pearEnabled = enabled;
    button.enabled = enabled;
    button.target = self;
    button.action = @selector(activateToolbarItem:);
    objc_setAssociatedObject(button, kPearToolbarButtonItemKey, item ?: (id)[NSNull null],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(button, kPearToolbarButtonIndexKey, @(index),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self _addControlView:button width:width];
    return button;
}

- (void)_appendGroup:(NSMutableArray<NSView *> *)group
{
    if (group.count) {
        [_elements addObject:[group copy]];
        [group removeAllObjects];
    }
}

- (void)_appendSpace:(NSInteger)kind
{
    [_elements addObject:@(kind)];
}

/* A toolbar that fails to build must never take down the host application:
 * log the failure (name + reason) and leave whatever controls were built. */
- (void)reloadToolbarItems
{
    @try {
        [self _pearReloadToolbarItems];
    } @catch (NSException *exception) {
        NSLog(@"pear-toolbar: reloadToolbarItems failed: %@ %@", exception.name, exception.reason);
    }
}

- (void)_pearReloadToolbarItems
{
    for (NSView *view in _toolbarControls) [view removeFromSuperview];
    [_toolbarControls removeAllObjects];
    [_elements removeAllObjects];
    [_navigationalGroups removeAllIndexes];
    if (!_toolbar) return;

    id rawItems = PearToolbarValue(_toolbar, @selector(items));
    NSArray<NSToolbarItem *> *items = [rawItems isKindOfClass:[NSArray class]]
        ? rawItems : @[];
    NSMutableArray<NSView *> *group = [NSMutableArray array];
    BOOL groupNavigational = NO;
    /* Adjacent application-supplied image buttons share a capsule through the
     * following menu button; standalone toolbar items retain independent caps. */
    id appButtonCluster = nil;

    for (NSToolbarItem *item in items) {
        BOOL navigational = [item respondsToSelector:@selector(isNavigational)] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isNavigational));
        if (group.count && navigational != groupNavigational) {
            if (groupNavigational) [_navigationalGroups addIndex:_elements.count];
            [self _appendGroup:group];
            appButtonCluster = nil;
        }
        if (!group.count) groupNavigational = navigational;
        if (PearToolbarItemIsFlexibleSpace(item) || PearToolbarItemIsFixedSpace(item)) {
            if (group.count && groupNavigational)
                [_navigationalGroups addIndex:_elements.count];
            [self _appendGroup:group];
            [self _appendSpace:PearToolbarItemIsFlexibleSpace(item) ? 1 : 0];
            appButtonCluster = nil;
            continue;
        }

        NSView *view = item.view;
        Class groupClass = NSClassFromString(@"NSToolbarItemGroup");
        if (groupClass && [item isKindOfClass:groupClass]) {
            appButtonCluster = nil;
            NSArray *subitems = PearToolbarValue(item, @selector(subitems));
            NSInteger count = (NSInteger)[subitems count];
            if (count > 0) {
                for (NSInteger index = 0; index < count; index++) {
                    NSToolbarItem *subitem = subitems[(NSUInteger)index];
                    NSString *title = subitem.label ?: @"";
                    if ([title hasPrefix:@"as "]) title = [title substringFromIndex:3];
                    PearToolbarButton *button = [self _newButtonForItem:item
                                                                  index:index
                                                                  title:title
                                                                  width:36
                                                                  group:item];
                    /* Group selection state drives the capsule. */
                    if ([item respondsToSelector:@selector(selectedIndex)])
                        button.pearSelected = (((NSInteger (*)(id, SEL))objc_msgSend)(item, @selector(selectedIndex)) == index);
                    [group addObject:button];
                }
                continue;
            }
        }

        Class searchClass = NSClassFromString(@"NSSearchToolbarItem");
        if (searchClass && [item isKindOfClass:searchClass]) {
            appButtonCluster = nil;
            view = PearToolbarValue(item, @selector(searchField));
            if (view) {
                /* Keep the field's native editor transparent; the toolbar
                 * host draws the shared raised capsule behind it. */
                if ([view respondsToSelector:@selector(setBezeled:)])
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(view, @selector(setBezeled:), NO);
                id placeholder = PearToolbarValue(view, @selector(placeholderString));
                if (![placeholder isKindOfClass:[NSString class]] || ![placeholder length]) {
                    if ([view respondsToSelector:@selector(setPlaceholderString:)])
                        ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(setPlaceholderString:),
                                                             item.label.length ? item.label : @"Search");
                }
                /* NSSearchToolbarItem collapses to a magnifier button when
                 * the window leaves no room for the expanded field (Finder's
                 * 920 pt window shows the icon, per the pearOS reference). */
                CGFloat windowWidth = _pearWindow ? [[_pearWindow contentView] bounds].size.width : 0;
                if (windowWidth > 0 && windowWidth < 1100.0) {
                    PearToolbarButton *button = [self _newButtonForItem:item index:-1
                                                                  title:@"" width:36 group:nil];
                    button.pearImage = [NSImage imageWithSystemSymbolName:@"magnifyingglass"
                                                 accessibilityDescription:@"Search"];
                    button.pearInvokeTarget = self;
                    button.pearInvokeSelector = @selector(expandSearchField:);
                    button.pearInvokeArgument = view;
                    [group addObject:button];
                } else {
                    CGFloat width = [self _widthForView:view item:item];
                    [self _addControlView:view width:width];
                    [group addObject:view];
                }
                continue;
            }
        }

        Class popupClass = NSClassFromString(@"NSPopUpButton");
        Class menuItemClass = NSClassFromString(@"NSMenuToolbarItem");
        if (menuItemClass && [item isKindOfClass:menuItemClass]) {
            /* Pull-down menu toolbar item: a button with its image that pops
             * up the item's menu below itself. */
            PearToolbarButton *button = [self _newButtonForItem:item index:-1
                                                           title:item.label width:36 group:nil];
            button.pearVisualGroup = appButtonCluster;
            button.pearPopsMenu = YES;
            id menu = PearToolbarValue(item, @selector(menu));
            if ([menu isKindOfClass:[NSMenu class]]) {
                for (NSMenuItem *mi in [menu itemArray]) {
                    if (mi.image && (mi.isHidden || [mi.title length] == 0)) {
                        button.pearImage = mi.image;
                        break;
                    }
                }
            }
            [group addObject:button];
            appButtonCluster = nil;
            continue;
        }
        if (view && popupClass && [view isKindOfClass:popupClass]) {
            /* The menu lives on the pop-up cell in this AppKit. */
            id menu = PearToolbarValue(view, @selector(menu));
            if (![menu isKindOfClass:[NSMenu class]]) {
                id cell = PearToolbarValue(view, @selector(cell));
                menu = PearToolbarValue(cell, @selector(menu));
            }
            if ([menu isKindOfClass:[NSMenu class]]) {
                /* A pull-down pop-up carrying a menu: present it with a shared
                 * image button that opens the menu (the open NSPopUpButton has
                 * no menu tracking of its own). */
                id cell = PearToolbarValue(view, @selector(cell));
                SEL arrowSelector = NSSelectorFromString(@"arrowPosition");
                NSInteger arrow = [cell respondsToSelector:arrowSelector]
                    ? ((NSInteger (*)(id, SEL))objc_msgSend)(cell, arrowSelector) : 0;
                CGFloat popupWidth = arrow == 2 ? 46.0 : 36.0;
                PearToolbarButton *button = [self _newButtonForItem:item index:-1
                                                              title:item.label width:popupWidth group:nil];
                button.pearVisualGroup = appButtonCluster;
                button.pearPopsMenu = YES;
                button.pearShowsChevron = (arrow == 2);
                /* The glyph rides on the menu's hidden title item (Finder's
                 * Group/Action), on the pop-up itself, or on its cell; accept
                 * the first image found anywhere. */
                if (!button.pearImage) {
                    /* Prefer the hidden/empty title item's glyph; fall back to
                     * any item image (some backends drop the hidden flag). */
                    for (NSMenuItem *mi in [menu itemArray]) {
                        id miImage = PearToolbarValue(mi, @selector(image));
                        if ([miImage isKindOfClass:[NSImage class]] &&
                            (mi.isHidden || ![mi.title length])) {
                            button.pearImage = miImage;
                            break;
                        }
                    }
                    if (!button.pearImage) {
                        for (NSMenuItem *mi in [menu itemArray]) {
                            id miImage = PearToolbarValue(mi, @selector(image));
                            if ([miImage isKindOfClass:[NSImage class]]) {
                                button.pearImage = miImage;
                                break;
                            }
                        }
                    }
                }
                if (!button.pearImage) {
                    id viewImage = PearToolbarValue(view, @selector(image));
                    if (![viewImage isKindOfClass:[NSImage class]]) {
                        id cell = PearToolbarValue(view, @selector(cell));
                        viewImage = PearToolbarValue(cell, @selector(image));
                    }
                    if ([viewImage isKindOfClass:[NSImage class]])
                        button.pearImage = viewImage;
                }
                if (!button.pearImage && item.label.length) {
                    /* No glyph anywhere: the button draws its label, so give
                     * it the label's width instead of letting the text spill
                     * over its neighbours (Action over the search field). */
                    CGFloat fit = MAX(36.0, ceil(PearToolbarTextWidth(item.label)) + 20.0);
                    [self _addControlView:button width:fit];
                }
                [group addObject:button];
                appButtonCluster = nil;
                continue;
            }
        }
        if (view && [view isKindOfClass:[NSButton class]]) {
            if ([view isKindOfClass:[NSPopUpButton class]]) {
                /* an item-less pop-up: keep the native view */
            } else {
                NSButton *button = (NSButton *)view;
                id image = PearToolbarValue(button, @selector(image));
                if ([image isKindOfClass:[NSImage class]] && !button.title.length) {
                    /* Preserve the application's target/action on its view,
                     * while presenting image-only items in the shared bezel. */
                    PearToolbarButton *presenter = [self _newButtonForItem:item
                                                                      index:-1
                                                                      title:@""
                                                                      width:36
                                                                      group:nil];
                    presenter.pearImage = image;
                    presenter.pearEnabled = item.isEnabled && button.isEnabled;
                    if (!appButtonCluster) appButtonCluster = [NSObject new];
                    presenter.pearVisualGroup = appButtonCluster;
                    [group addObject:presenter];
                    continue;
                }
                appButtonCluster = nil;
                if (!button.title.length && item.label.length && !image)
                    button.title = item.label;
            }
            [self _addControlView:view width:[self _widthForView:view item:item]];
            [group addObject:view];
            continue;
        }
        if (view && ([view isKindOfClass:[NSSegmentedControl class]] ||
                     [view isKindOfClass:[NSSearchField class]] ||
                     [view isKindOfClass:[NSTextField class]])) {
            appButtonCluster = nil;
            if ([view isKindOfClass:[NSSearchField class]]) {
                if ([view respondsToSelector:@selector(setBezeled:)])
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(view, @selector(setBezeled:), NO);
            }
            [self _addControlView:view width:[self _widthForView:view item:item]];
            [group addObject:view];
            continue;
        }
        if (view && [view isKindOfClass:[NSView class]]) {
            appButtonCluster = nil;
            /* Any other application-provided view keeps its natural size. */
            [self _addControlView:view width:[self _widthForView:view item:item]];
            [group addObject:view];
            continue;
        }
        if (view && [view respondsToSelector:@selector(segmentCount)]) {
            appButtonCluster = nil;
            NSInteger count = ((NSInteger (*)(id, SEL))objc_msgSend)(view, @selector(segmentCount));
            for (NSInteger index = 0; index < count; index++) {
                PearToolbarButton *button = [self _newButtonForItem:item
                                                              index:index
                                                              title:(index == 0 ? @"Back" : @"Forward")
                                                               width:36 group:nil];
                [group addObject:button];
            }
            continue;
        }

        /* Image-only toolbar item: a button that draws the item's image (or
         * its label as a fallback). */
        id image = PearToolbarValue(item, @selector(image));
        NSString *label = item.label ?: @"";
        appButtonCluster = nil;
        CGFloat width = [image isKindOfClass:[NSImage class]] ? 36 :
            MAX(36.0, ceil(PearToolbarTextWidth(label)) + 20.0);
        PearToolbarButton *button = [self _newButtonForItem:item index:-1
                                                      title:label width:width group:nil];
        [group addObject:button];
    }
    if (group.count && groupNavigational)
        [_navigationalGroups addIndex:_elements.count];
    [self _appendGroup:group];

    for (NSView *view in _toolbarControls) {
        if (view.superview != self) [self addSubview:view];
    }
    [self layoutToolbarItems];
}

/* Replace the collapsed control before focusing: an unattached search field
 * cannot receive mouse or keyboard input. Keep the same item and field alive. */
- (void)expandSearchField:(NSView *)field
{
    for (NSUInteger i = 0; i < _elements.count; i++) {
        id element = _elements[i];
        if (![element isKindOfClass:[NSArray class]]) continue;
        NSMutableArray *group = [element mutableCopy];
        for (NSUInteger j = 0; j < group.count; j++) {
            id candidate = group[j];
            if (![candidate isKindOfClass:[PearToolbarButton class]] ||
                [(PearToolbarButton *)candidate pearInvokeArgument] != field) continue;
            NSToolbarItem *item = [(PearToolbarButton *)candidate pearItem];
            CGFloat width = [self _widthForView:field item:item];
            [candidate removeFromSuperview];
            [_toolbarControls removeObjectIdenticalTo:candidate];
            [self _addControlView:field width:width];
            group[j] = field;
            _elements[i] = group;
            [self addSubview:field];
            [self layoutToolbarItems];
            [_pearWindow makeFirstResponder:field];
            [self setNeedsDisplay:YES];
            return;
        }
    }
}

/* Escape is routed to the toolbar host by the search-field implementation.
 * Restore the compact magnifier in-place so the toolbar item remains the
 * owner of the field and subsequent searches can expand it again. */
- (void)pearCancelSearch:(id)sender
{
    NSView *field = [sender isKindOfClass:[NSSearchField class]] ? sender : nil;
    if (!field) {
        for (id element in _elements) {
            if (![element isKindOfClass:[NSArray class]]) continue;
            for (id candidate in (NSArray *)element) {
                if ([candidate isKindOfClass:[NSSearchField class]]) {
                    field = candidate;
                    break;
                }
            }
            if (field) break;
        }
    }
    if (!field) return;

    for (NSUInteger i = 0; i < _elements.count; i++) {
        id element = _elements[i];
        if (![element isKindOfClass:[NSArray class]]) continue;
        NSMutableArray *group = [element mutableCopy];
        for (NSUInteger j = 0; j < group.count; j++) {
            if (group[j] != field) continue;
            NSToolbarItem *item = nil;
            id rawItems = PearToolbarValue(_toolbar, @selector(items));
            if ([rawItems isKindOfClass:[NSArray class]]) {
                for (NSToolbarItem *candidate in (NSArray *)rawItems) {
                    if (PearToolbarValue(candidate, @selector(searchField)) == field) {
                        item = candidate;
                        break;
                    }
                }
            }
            PearToolbarButton *button = [self _newButtonForItem:item index:-1
                                                           title:@"" width:36 group:nil];
            button.pearImage = [NSImage imageWithSystemSymbolName:@"magnifyingglass"
                                         accessibilityDescription:@"Search"];
            button.pearInvokeTarget = self;
            button.pearInvokeSelector = @selector(expandSearchField:);
            button.pearInvokeArgument = field;
            [field removeFromSuperview];
            [_toolbarControls removeObjectIdenticalTo:field];
            group[j] = button;
            _elements[i] = group;
            [self addSubview:button];
            if (_pearWindow && [_pearWindow firstResponder] == field)
                [_pearWindow makeFirstResponder:nil];
            [self layoutToolbarItems];
            [self setNeedsDisplay:YES];
            return;
        }
    }
}

- (NSView *)hitTest:(NSPoint)point
{
    NSView *hit = [super hitTest:point];
    /* The toolbar is an overlay: its empty background can cover controls
     * such as System Settings' sidebar search visually without owning them. */
    return hit == self ? nil : hit;
}

/* WindowServer sends pointer motion in window coordinates, including over
 * empty toolbar chrome. Keep highlights tied to the actual control hit. */
- (void)pearUpdateHover:(NSValue *)windowPoint
{
    CGPoint point = windowPoint.pointValue;
    for (NSView *control in _toolbarControls) {
        CGPoint local = [control convertPoint:point fromView:nil];
        BOOL inside = CGRectContainsPoint(control.bounds, local);
        if ([control isKindOfClass:[PearToolbarButton class]]) {
            PearToolbarButton *button = (PearToolbarButton *)control;
            BOOL hover = inside && button.pearEnabled;
            if (button.pearHovered != hover) {
                button.pearHovered = hover;
                [button setNeedsDisplay:YES];
            }
        } else if ([control isKindOfClass:[NSSegmentedControl class]]) {
            [(NSSegmentedControl *)control pearToolbarHoverAtPoint:local];
        }
    }
}

- (void)layoutToolbarItems
{
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    if (width <= 0 || _elements.count == 0) return;

    /* Measure every element: group width or space kind. */
    NSUInteger count = _elements.count;
    CGFloat widths[count];
    NSInteger kinds[count]; /* 2 = group, 0/1 = space */
    CGFloat total = 0;
    NSInteger flex = 0;
    for (NSUInteger i = 0; i < count; i++) {
        id el = _elements[i];
        if ([el isKindOfClass:[NSArray class]]) {
            NSArray<NSView *> *views = el;
            CGFloat w = 0;
            for (NSUInteger k = 0; k < views.count; k++) {
                NSView *v = views[k];
                if (k == 0 || !PearToolbarButtonsShareGroup(views[k - 1], v))
                    w += PearToolbarGroupPadding(v);
                NSNumber *stored = objc_getAssociatedObject(v, kPearToolbarWidthKey);
                w += stored ? [stored doubleValue] : 36.0;
                if (k + 1 < views.count &&
                    !PearToolbarButtonsShareGroup(v, views[k + 1])) {
                    w += PearToolbarGroupPadding(v);
                    w += PEAR_ITEM_GAP;
                } else if (k + 1 == views.count) {
                    w += PearToolbarGroupPadding(v);
                }
            }
            widths[i] = w;
            kinds[i] = 2;
            total += w;
        } else {
            NSInteger kind = [el integerValue];
            kinds[i] = kind;
            widths[i] = kind == 1 ? 0 : PEAR_FIXED_SPACE;
            if (kind == 1) flex++;
            else total += PEAR_FIXED_SPACE;
        }
    }
    /* Unified chrome geometry.  A split-view window with a sidebar places
     * its leading toolbar items right of the sidebar material; when the
     * toolbar starts with navigational items (Finder's Back/Forward), the
     * title follows them and the remaining groups are right-aligned.  Other
     * unified windows keep the title beside the inset traffic lights. */
    BOOL hasNav = _navigationalGroups.count > 0;
    CGFloat baseMargin = PEAR_EDGE_MARGIN;
    CGFloat leadingContentEnd = PEAR_EDGE_MARGIN;
    CGFloat titleOrigin = 108.0;
    if (_pearUnified && _pearWindow) {
        id rawTitle = PearToolbarValue(_pearWindow, @selector(title));
        id rawSubtitle = PearToolbarValue(_pearWindow, @selector(subtitle));
        CGFloat block = 0;
        if ([rawTitle isKindOfClass:[NSString class]] && [rawTitle length]) {
            NSDictionary *titleAttrs = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:15] };
            block = MAX(block, [(NSString *)rawTitle sizeWithAttributes:titleAttrs].width);
        }
        if ([rawSubtitle isKindOfClass:[NSString class]] && [rawSubtitle length]) {
            NSDictionary *subAttrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:11] };
            block = MAX(block, [(NSString *)rawSubtitle sizeWithAttributes:subAttrs].width);
        }
        CGFloat sidebarWidth = PearToolbarSidebarWidth(_pearWindow);
        /* Navigation begins after the sidebar pane with a 16 pt gutter,
         * matching the reference's measured gap between the inset material
         * and the leading capsule. */
        baseMargin = sidebarWidth > 1 ? sidebarWidth + 16.0 : PEAR_EDGE_MARGIN;
        if (hasNav) {
            NSUInteger lastNav = _navigationalGroups.lastIndex;
            CGFloat navWidth = 0;
            for (NSUInteger i = 0; i <= lastNav && i < count; i++) {
                if (kinds[i] == 2) navWidth += widths[i];
                else if (kinds[i] == 0) navWidth += PEAR_FIXED_SPACE;
            }
            titleOrigin = baseMargin + navWidth + 11.0;
            leadingContentEnd = MAX(baseMargin, titleOrigin + ceil(block) + 12.0);
        } else {
            titleOrigin = 108.0;
            baseMargin = MAX(baseMargin, titleOrigin + ceil(block) + 12.0);
            leadingContentEnd = baseMargin;
        }
    }
    objc_setAssociatedObject(_pearWindow, kPearTitleOriginKey, @(titleOrigin),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat leftMargin = hasNav ? baseMargin : leadingContentEnd;
    CGFloat available, leftover, flexShare = 0, navWidthForLayout = 0;
    if (hasNav && _pearUnified) {
        NSUInteger lastNav = _navigationalGroups.lastIndex;
        for (NSUInteger i = 0; i <= lastNav && i < count; i++) {
            if (kinds[i] == 2) navWidthForLayout += widths[i];
            else if (kinds[i] == 0) navWidthForLayout += PEAR_FIXED_SPACE;
        }
        CGFloat restWidth = total - navWidthForLayout;
        CGFloat rightRoom = width - PEAR_EDGE_MARGIN - leadingContentEnd;
        leftover = MAX(0.0, rightRoom - restWidth);
        flexShare = flex > 0 ? floor(leftover / flex) : 0;
    } else {
        available = width - leftMargin - PEAR_EDGE_MARGIN;
        leftover = available - total;
        if (leftover < 0) leftover = 0;
        flexShare = flex > 0 ? floor(leftover / flex) : 0;
    }
    /* Without flexible spaces, spare width before the trailing group pushes
     * that last group to the right edge (Finder's fixed-space toolbar). */
    CGFloat trailingExtra = 0;
    CGFloat navGap = 0;
    NSInteger extraBeforeGroupIndex = -1;
    if (flex == 0 && leftover > 0 && count >= 2) {
        if (hasNav && _pearUnified) {
            NSUInteger lastNav = _navigationalGroups.lastIndex;
            for (NSUInteger i = lastNav + 1; i < count; i++) {
                if (kinds[i] == 2) { extraBeforeGroupIndex = (NSInteger)i; break; }
            }
            if (extraBeforeGroupIndex >= 0) navGap = leftover;
        } else {
            NSInteger lastSpace = -1;
            for (NSUInteger i = count; i-- > 0;) {
                if (kinds[i] == 0) { lastSpace = (NSInteger)i; break; }
                if (kinds[i] == 2) break;
            }
            if (lastSpace >= 0) trailingExtra = leftover;
        }
    }

    /* Finder / Activity Monitor layout: [group A] flex [group B] flex [group C]
     * centres the middle group in the bar and pushes the trailing group to the
     * right edge; otherwise flexible spaces share the leftover evenly. */
    CGFloat leadingFlex = -1, trailingFlex = -1;
    BOOL centreMiddle = NO;
    if (flex == 2) {
        /* Locate first group, middle group and last group with the two flex
         * spaces between them. */
        NSInteger firstGroup = -1, middleGroup = -1, lastGroup = -1;
        NSInteger seenGroups = 0, seenFlex = 0;
        for (NSUInteger i = 0; i < count; i++) {
            if (kinds[i] == 2) {
                if (seenGroups == 0) firstGroup = (NSInteger)i;
                else if (seenGroups == 1) middleGroup = (NSInteger)i;
                else if (seenGroups == 2) lastGroup = (NSInteger)i;
                seenGroups++;
            } else if (kinds[i] == 1) {
                seenFlex++;
                if (seenFlex == 1 && leadingFlex < 0) leadingFlex = (NSInteger)i;
                else if (seenFlex == 2) trailingFlex = (NSInteger)i;
            }
        }
        if (seenGroups == 3) {
            (void)firstGroup; (void)middleGroup; (void)lastGroup;
            /* Desired gap before the middle group and before the last group. */
            NSInteger beforeMiddle = -1, afterMiddle = -1;
            NSInteger groupsSeen = 0;
            for (NSUInteger i = 0; i < count; i++) {
                if (kinds[i] == 2) groupsSeen++;
                else if (kinds[i] == 1) {
                    if (groupsSeen == 1) beforeMiddle = (NSInteger)i;
                    else if (groupsSeen == 2) afterMiddle = (NSInteger)i;
                }
            }
            if (beforeMiddle >= 0 && afterMiddle >= 0) {
                /* widths of the three groups */
                CGFloat w0 = widths[firstGroup], w1 = widths[middleGroup];
                CGFloat leadingFixed = 0, betweenFixed = 0;
                for (NSInteger i = 0; i < beforeMiddle; i++)
                    if (kinds[i] == 0) leadingFixed += PEAR_FIXED_SPACE;
                for (NSInteger i = beforeMiddle + 1; i < afterMiddle; i++)
                    if (kinds[i] == 0) betweenFixed += PEAR_FIXED_SPACE;
                CGFloat desiredLeading = (width - w1) / 2.0 - (leftMargin + w0);
                CGFloat desiredTrailing = (width - PEAR_EDGE_MARGIN - widths[lastGroup]) -
                    ((width + w1) / 2.0);
                if (desiredLeading >= 0 && desiredTrailing >= 0) {
                    leadingFlex = MAX(0, desiredLeading - leadingFixed);
                    trailingFlex = MAX(0, desiredTrailing - betweenFixed);
                    centreMiddle = YES;
                }
            }
        }
    }

    NSInteger extraSpaceIndex = -1;
    if (trailingExtra > 0) {
        for (NSUInteger i = count; i-- > 0;) {
            if (kinds[i] == 0) { extraSpaceIndex = (NSInteger)i; break; }
            if (kinds[i] == 2) break;
        }
    }
    if (navGap > 0 && extraBeforeGroupIndex >= 0)
        extraSpaceIndex = -1;
    CGFloat x = leftMargin;
    NSInteger flexSeen = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (kinds[i] == 0) {
            x += PEAR_FIXED_SPACE;
            if ((NSInteger)i == extraSpaceIndex) x += trailingExtra;
            continue;
        }
        if (kinds[i] == 1) {
            flexSeen++;
            if (centreMiddle && flex == 2) {
                if (flexSeen == 1) x += leadingFlex;
                else x += MAX(0, (width - PEAR_EDGE_MARGIN - widths[count - 1]) - x);
            } else {
                x += flexShare;
            }
            continue;
        }
        /* The title follows navigation but is not an element in this array.
         * Reserve its space even when an expanded search leaves no flex gap. */
        if (hasNav && _pearUnified && i > _navigationalGroups.lastIndex)
            x = MAX(x, leadingContentEnd);
        if ((NSInteger)i == extraBeforeGroupIndex) {
            /* A newly expanded search field may consume the spare width.
             * Never right-align the trailing items back across the title. */
            x = MAX(leadingContentEnd,
                    width - PEAR_EDGE_MARGIN - (total - navWidthForLayout));
        }
        NSArray<NSView *> *views = _elements[i];
        for (NSUInteger k = 0; k < views.count; k++) {
            NSView *v = views[k];
            if (k == 0 || !PearToolbarButtonsShareGroup(views[k - 1], v))
                x += PearToolbarGroupPadding(v);
            NSNumber *stored = objc_getAssociatedObject(v, kPearToolbarWidthKey);
            CGFloat w = stored ? [stored doubleValue] : 36.0;
            CGFloat h = PEAR_ITEM_HEIGHT;
            if ([v isKindOfClass:[NSSearchField class]] ||
                [v isKindOfClass:[NSTextField class]] ||
                [v isKindOfClass:[NSSegmentedControl class]])
                h = PEAR_CONTROL_HEIGHT;
            /* The search field is elastic (Finder collapses it to a magnifier
             * on narrow windows): never let it run past the right margin and
             * over the preceding controls.  The stored preferred width is
             * kept, so a wider window restores it on the next layout. */
            if ([v isKindOfClass:[NSSearchField class]]) {
                CGFloat remaining = width - PEAR_EDGE_MARGIN - x;
                if (w > remaining) w = MAX(20.0, remaining);
            }
            /* Unified chrome has one shared title/control centerline. Using
             * the ordinary 44 pt row inside its 52 pt host lowers controls
             * by four pixels relative to the title and traffic lights. */
            /* The unified host extends below the chrome to contain capsule
             * shadows. Keep the controls centered in the original chrome row. */
            CGFloat shadowInset = _pearUnified ? 32.0 : 0.0;
            CGFloat rowHeight = _pearUnified ? MAX(0.0, height - shadowInset)
                                              : MIN(PEAR_ITEM_ROW_HEIGHT, height);
            CGFloat y = shadowInset + floor((rowHeight - h) / 2.0);
            [v setFrame:NSMakeRect(round(x), y, w, h)];
            x += w;
            if (k + 1 < views.count &&
                !PearToolbarButtonsShareGroup(v, views[k + 1])) {
                x += PearToolbarGroupPadding(v);
                x += PEAR_ITEM_GAP;
            } else if (k + 1 == views.count) {
                x += PearToolbarGroupPadding(v);
            }
        }
    }
}

- (void)setFrame:(NSRect)newFrame
{
    BOOL changed = !CGRectEqualToRect(self.frame, newFrame);
    [super setFrame:newFrame];
    if (changed) [self layoutToolbarItems];
}

- (void)drawRect:(NSRect)dirty
{
    (void)dirty;
    NSRect b = self.bounds;
    BOOL dark = PearThemeIsDark();
    if (!_pearUnified) {
        /* Plain titled window with a toolbar below its title bar: the host is
         * only the item row, so it paints its own strip. */
        if (dark) {
            [[NSColor colorWithCalibratedWhite:0.12 alpha:0.96] setFill];
            NSRectFill(b);
        } else {
            /* Very light chrome blending into the white content.  No bottom
             * rule: the reference toolbars blend straight into the content
             * below (the host height still reserves the same spacing). */
            [[NSColor colorWithCalibratedWhite:249.0 / 255.0 alpha:1.0] setFill];
            NSRectFill(b);
        }
    } else {
        /* Unified window: the title row overlays the window background (white
         * in light, 30 grey in dark) and an inset sidebar material, so keep the
         * host transparent and draw no separator under the toolbar — the
         * reference (Finder and Activity Monitor) has no rule there, and the
         * 52 pt chrome height already provides the spacing to the content. */
    }

    /* Fixed/flexible spaces delimit the visual groups. A run may contain
     * several independent items (for example Share, Tags and Action); keep
     * their individual hit targets while painting one continuous capsule. */
    for (id element in _elements) {
        if (![element isKindOfClass:[NSArray class]]) continue;
        NSArray<NSView *> *views = element;
        for (NSUInteger i = 0; i < views.count;) {
            NSView *first = views[i];
            if (![first isKindOfClass:[PearToolbarButton class]]) {
                /* Plain search fields have no outer shadow. Expanded search
                 * items can still opt into a raised bezel. */
                if (([first isKindOfClass:[NSSearchField class]] &&
                     [(NSSearchField *)first isBezeled]) ||
                    [first isKindOfClass:[NSSegmentedControl class]]) {
                    NSRect frame = first.frame;
                    PearToolbarDrawCapsule(frame, dark);
                }
                i++;
                continue;
            }
            NSUInteger end = i;
            while (end + 1 < views.count &&
                   PearToolbarButtonsShareGroup(views[end], views[end + 1]))
                end++;
            NSRect frame = NSUnionRect(first.frame, views[end].frame);
            CGFloat groupPadding = PearToolbarGroupPadding(first);
            frame.origin.x -= groupPadding;
            frame.size.width += groupPadding * 2.0;
            PearToolbarDrawCapsule(frame, dark);
            if ([(PearToolbarButton *)first pearGroup]) {
                [[NSColor colorWithCalibratedWhite:(dark ? 1 : 0)
                                              alpha:(dark ? 0.12 : 0.06)] setFill];
                for (NSUInteger k = i; k < end; k++) {
                    CGFloat dividerX = NSMaxX(views[k].frame);
                    NSRectFill(NSMakeRect(round(dividerX), frame.origin.y + 8,
                                          1, MAX(0, frame.size.height - 16)));
                }
            }
            i = end + 1;
        }
    }

    if (!_pearUnified || !_pearWindow) return;
    /* Unified chrome: the backend owns both the title and the optional
     * subtitle (OpenDrawTitleText) so the two lines are laid out as one
     * vertically centred block; the host must not draw the subtitle here or
     * it overlaps the centred title. */
    NSString *title = @"";
    id rawTitle = PearToolbarValue(_pearWindow, @selector(title));
    if ([rawTitle isKindOfClass:[NSString class]]) title = rawTitle;

    /* titleVisibility is an NSInteger enum (1 == hidden), not an object. */
    SEL titleVisSel = @selector(titleVisibility);
    BOOL titleHidden = [_pearWindow respondsToSelector:titleVisSel] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(_pearWindow, titleVisSel) == 1;
    if (titleHidden || !title.length) return;
}

- (void)activateToolbarItem:(id)sender
{
    id item = objc_getAssociatedObject(sender, kPearToolbarButtonItemKey);
    if ([item isKindOfClass:[NSNull class]]) item = nil;
    NSInteger index = [objc_getAssociatedObject(sender, kPearToolbarButtonIndexKey) integerValue];

    if ([sender isKindOfClass:[PearToolbarButton class]]) {
        PearToolbarButton *pb = (PearToolbarButton *)sender;
        if (pb.pearInvokeTarget && pb.pearInvokeSelector &&
            [pb.pearInvokeTarget respondsToSelector:pb.pearInvokeSelector]) {
            ((void (*)(id, SEL, id))objc_msgSend)(pb.pearInvokeTarget,
                                                  pb.pearInvokeSelector,
                                                  pb.pearInvokeArgument);
            return;
        }
    }
    if ([sender isKindOfClass:[PearToolbarButton class]] && [(PearToolbarButton *)sender pearPopsMenu]) {
        NSMenu *menu = PearToolbarValue(item, @selector(menu));
        if (![menu isKindOfClass:[NSMenu class]]) menu = nil;
        if (menu) {
            CGPoint screen = PearToolbarScreenOriginForView(sender, _pearWindow);
            NSMenuItem *chosen = PopupMenu(menu, screen.x, screen.y - 2.0);
            if (chosen) OpenSendAction([chosen action], [chosen target], chosen);
        }
        return;
    }

    if ([sender isKindOfClass:[PearToolbarButton class]] && index >= 0) {
        id group = [(PearToolbarButton *)sender pearGroup];
        SEL selectionModeSel = @selector(selectionMode);
        NSInteger selectionMode = group && [group respondsToSelector:selectionModeSel]
            ? ((NSInteger (*)(id, SEL))objc_msgSend)(group, selectionModeSel) : -1;
        BOOL momentary =
            selectionMode == NSToolbarItemGroupSelectionModeMomentary;
        if (group && [group respondsToSelector:@selector(setSelectedIndex:)]) {
            if (momentary) {
                /* NSToolbarItemGroup intentionally ignores selectedIndex in
                 * momentary mode. Temporarily expose the invoked index to the
                 * delegate, then restore momentary mode (which clears it). */
                SEL setMode = @selector(setSelectionMode:);
                if ([group respondsToSelector:setMode])
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(
                        group, setMode, NSToolbarItemGroupSelectionModeSelectOne);
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(group,
                                                             @selector(setSelectedIndex:),
                                                             index);
            } else {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(group,
                                                             @selector(setSelectedIndex:),
                                                             index);
            }
        }
        if (!momentary) {
            /* Reflect persistent select-one/select-any state in siblings.
             * Momentary items are deliberately never left selected. */
            id parent = group ?: item;
            for (NSView *v in _toolbarControls) {
                if (![v isKindOfClass:[PearToolbarButton class]]) continue;
                PearToolbarButton *b = (PearToolbarButton *)v;
                if (b.pearGroup != parent) continue;
                b.pearSelected = (b.pearIndex == index);
                [b setNeedsDisplay:YES];
            }
        }
        /* NSToolbarItemGroup owns the target/action for its subitems. The
         * callback sender must be the parent group so navigation actions read
         * the temporary selectedIndex from the group itself. */
        id actionItem = group ?: item;
        @try {
            PearInvokeToolbarItem(actionItem, index);
        } @finally {
            if (momentary) {
                SEL setMode = @selector(setSelectionMode:);
                if ([group respondsToSelector:setMode])
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(
                        group, setMode, NSToolbarItemGroupSelectionModeMomentary);
                for (NSView *v in _toolbarControls) {
                    if (![v isKindOfClass:[PearToolbarButton class]]) continue;
                    PearToolbarButton *b = (PearToolbarButton *)v;
                    if (b.pearGroup != group) continue;
                    b.pearSelected = NO;
                    [b setNeedsDisplay:YES];
                }
            }
        }
        [self setNeedsDisplay:YES];
        return;
    }
    PearInvokeToolbarItem(item, index);
    [self setNeedsDisplay:YES];
}

@end

static void PearBuildToolbarItems(NSToolbar *toolbar)
{
    if (!toolbar || [objc_getAssociatedObject(toolbar, kPearToolbarItemsReadyKey) boolValue])
        return;
    SEL itemsSelector = @selector(items);
    NSArray *items = [toolbar respondsToSelector:itemsSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(toolbar, itemsSelector) : @[];
    id delegate = PearToolbarValue(toolbar, @selector(delegate));
    SEL defaultsSelector = @selector(toolbarDefaultItemIdentifiers:);
    if (items.count == 0 && [delegate respondsToSelector:defaultsSelector]) {
        NSArray *identifiers = ((id (*)(id, SEL, id))objc_msgSend)(
            delegate, defaultsSelector, toolbar);
        SEL insertSelector = @selector(insertItemWithItemIdentifier:atIndex:);
        for (NSString *identifier in identifiers) {
            if ([toolbar respondsToSelector:insertSelector])
                ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(
                    toolbar, insertSelector, identifier, (NSInteger)items.count);
            items = [toolbar respondsToSelector:itemsSelector]
                ? ((id (*)(id, SEL))objc_msgSend)(toolbar, itemsSelector) : @[];
        }
    }
    objc_setAssociatedObject(toolbar, kPearToolbarItemsReadyKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void PearLayoutWindowToolbarInner(NSWindow *window);
static void PearInstallWindowToolbarInner(NSWindow *window);

/* Position the host at the top of the content view for the current chrome
 * height without rebuilding items (called on every install / resize). */
void PearLayoutWindowToolbar(NSWindow *window)
{
    if (!window) return;
    @try {
        PearLayoutWindowToolbarInner(window);
    } @catch (NSException *exception) {
        NSLog(@"pear-toolbar: layout failed for %@: %@ %@",
              [window class], exception.name, exception.reason);
    }
}

static void PearLayoutWindowToolbarInner(NSWindow *window)
{
    if (!window) return;
    PearToolbarHost *host = objc_getAssociatedObject(window, kPearToolbarHostKey);
    NSView *content = PearToolbarValue(window, @selector(contentView));
    if (!host || !content) return;
    BOOL unified = PearToolbarWindowIsUnified(window);
    host.pearUnified = unified;
    CGFloat chrome = unified ? PEAR_UNIFIED_HEIGHT : PEAR_TOOLBAR_HEIGHT;
    CGFloat boundsHeight = content.bounds.size.height;
    /* Preserve room below the unified row for the capsule's blurred shadow;
     * otherwise the host's rectangular view clip cuts it off at the row edge. */
    CGFloat shadowInset = unified ? 32.0 : 0.0;
    CGFloat height = MIN(chrome + shadowInset, MAX(0.0, boundsHeight));
    CGFloat y = boundsHeight - height;
    CGRect frame = NSMakeRect(0, y, content.bounds.size.width, height);
    if (!CGRectEqualToRect(host.frame, frame))
        [host setFrame:frame];
    else
        [host layoutToolbarItems];
    /* NSSplitViewController can append or re-append its pane views after the
     * toolbar is installed. OpenBackend hit-tests subviews in reverse order,
     * so a full-height pane above this host would consume clicks in the
     * toolbar region. Keep the chrome host last (frontmost) after pane layout. */
    NSArray<NSView *> *subviews = content.subviews;
    if (host.superview == content && subviews.lastObject != host)
        [content addSubview:host];
    [host setNeedsDisplay:YES];
}

void PearInstallWindowToolbar(NSWindow *window)
{
    if (!window) return;
    @try {
        PearInstallWindowToolbarInner(window);
    } @catch (NSException *exception) {
        NSLog(@"pear-toolbar: install failed for %@: %@ %@",
              [window class], exception.name, exception.reason);
    }
}

static void PearInstallWindowToolbarInner(NSWindow *window)
{
    if (!window) return;
    NSToolbar *toolbar = PearToolbarOfWindow(window);
    NSView *content = PearToolbarValue(window, @selector(contentView));
    PearToolbarHost *host = objc_getAssociatedObject(window, kPearToolbarHostKey);
    if (!toolbar || !content) {
        [host removeFromSuperview];
        return;
    }

    PearBuildToolbarItems(toolbar);
    if (!host) {
        host = [[PearToolbarHost alloc] initWithFrame:NSZeroRect];
        objc_setAssociatedObject(window, kPearToolbarHostKey, host,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    host.pearWindow = window;
    host.pearUnified = PearToolbarWindowIsUnified(window);
    if (host.toolbar != toolbar)
        host.toolbar = toolbar;
    else
        [host reloadToolbarItems];
    if (host.superview != content) {
        [host removeFromSuperview];
        [content addSubview:host];
    }
    PearLayoutWindowToolbar(window);
    OpenWindowDisplay(window);
}
