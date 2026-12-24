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
#define PEAR_ITEM_HEIGHT        32.0
#define PEAR_CONTROL_HEIGHT     28.0
#define PEAR_FIXED_SPACE        8.0
#define PEAR_ITEM_GAP           4.0
#define PEAR_EDGE_MARGIN        12.0

/* NSWindow toolbarStyle values (appkit_window_api.m stores the NSInteger). */
enum { PearToolbarStyleUnified = 3, PearToolbarStyleUnifiedCompact = 4 };

static const void *kPearToolbarHostKey = &kPearToolbarHostKey;
static const void *kPearToolbarButtonItemKey = &kPearToolbarButtonItemKey;
static const void *kPearToolbarButtonIndexKey = &kPearToolbarButtonIndexKey;
static const void *kPearToolbarItemsReadyKey = &kPearToolbarItemsReadyKey;
static const void *kPearToolbarWidthKey = &kPearToolbarWidthKey;
static const void *kPearToolbarFlexItemKey = &kPearToolbarFlexItemKey;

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
    return stored ? stored.doubleValue : 82.0;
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
@property (nonatomic) BOOL pearSelected;
@property (nonatomic) BOOL pearPopsMenu;
@property (nonatomic) BOOL pearShowsChevron;
@property (nonatomic, weak) id pearInvokeTarget;
@property (nonatomic) SEL pearInvokeSelector;
@property (nonatomic, strong) id pearInvokeArgument;
@property (nonatomic, strong) id pearItem;
@property (nonatomic, strong) id pearGroup;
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
        NSBezierPath *capsule = [NSBezierPath bezierPathWithRoundedRect:CGRectInset(b, 2, 2)
                                                                xRadius:6 yRadius:6];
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
                                                                xRadius:6 yRadius:6];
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
        if ([image isKindOfClass:[NSImage class]]) return 34.0;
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
    /* outer capsule: white in light, translucent grey in dark */
    NSBezierPath *outer = [NSBezierPath bezierPathWithRoundedRect:CGRectInset(b, 0.5, 0.5)
                                                         xRadius:7 yRadius:7];
    if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.08] setFill];
    else [[NSColor colorWithCalibratedWhite:1 alpha:0.92] setFill];
    [outer fill];
    if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.16] setStroke];
    else [[NSColor colorWithCalibratedWhite:0 alpha:0.10] setStroke];
    outer.lineWidth = 2;
    [outer stroke];

    NSInteger selected = [self selectedSegment];
    CGFloat x = 1.0;
    for (NSInteger i = 0; i < count; i++) {
        CGFloat width = PearSegmentedSegmentWidth(self, i);
        NSRect seg = NSMakeRect(x, 1.0, width, b.size.height - 2.0);
        BOOL enabled = YES;
        SEL enabledSel = @selector(isEnabledForSegment:);
        if ([self respondsToSelector:enabledSel])
            enabled = ((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(self, enabledSel, i) != NO;
        if (i == selected) {
            NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:CGRectInset(seg, 1, 1)
                                                                 xRadius:6 yRadius:6];
            if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.20] setFill];
            else [[NSColor colorWithCalibratedWhite:230.0 / 255.0 alpha:1] setFill];
            [pill fill];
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
    if (mode == 0) {
        [self setSelectedSegment:hit];                          /* select one */
    } else if (mode == 1) {                                     /* select any */
        SEL selectedAt = @selector(isSelectedForSegment:);
        BOOL on = [self respondsToSelector:selectedAt] &&
            ((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(self, selectedAt, hit) != NO;
        SEL setSeg = @selector(setSelected:forSegment:);
        if ([self respondsToSelector:setSeg])
            ((void (*)(id, SEL, BOOL, NSInteger))objc_msgSend)(self, setSeg, !on, hit);
    }
    [self setNeedsDisplay:YES];
    id target = PearToolbarValue(self, @selector(target));
    SEL action = nil;
    if ([self respondsToSelector:@selector(action)])
        action = ((SEL (*)(id, SEL))objc_msgSend)(self, @selector(action));
    if (target && action && [target respondsToSelector:action])
        ((void (*)(id, SEL, id))objc_msgSend)(target, action, self);
}

@end

/* ---------------------------------------------------------------- the host */

@interface PearToolbarHost : NSView
@property (nonatomic, weak) NSWindow *pearWindow;
@property (nonatomic, strong) NSToolbar *toolbar;
@property (nonatomic) BOOL pearUnified;
- (void)reloadToolbarItems;
- (void)layoutToolbarItems;
- (void)activateToolbarItem:(id)sender;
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
        width = view.frame.size.width > 1 ? view.frame.size.width : 34;
    } else {
        width = view.frame.size.width > 1 ? view.frame.size.width : 34;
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
            id cell = [view valueForKey:@"cell"];
            NSInteger arrow = [[cell valueForKey:@"arrowPosition"] integerValue];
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

    for (NSToolbarItem *item in items) {
        BOOL navigational = [item respondsToSelector:@selector(isNavigational)] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isNavigational));
        if (group.count && navigational != groupNavigational) {
            if (groupNavigational) [_navigationalGroups addIndex:_elements.count];
            [self _appendGroup:group];
        }
        if (!group.count) groupNavigational = navigational;
        if (PearToolbarItemIsFlexibleSpace(item) || PearToolbarItemIsFixedSpace(item)) {
            if (group.count && groupNavigational)
                [_navigationalGroups addIndex:_elements.count];
            [self _appendGroup:group];
            [self _appendSpace:PearToolbarItemIsFlexibleSpace(item) ? 1 : 0];
            continue;
        }

        NSView *view = item.view;
        Class groupClass = NSClassFromString(@"NSToolbarItemGroup");
        if (groupClass && [item isKindOfClass:groupClass]) {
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
                                                                  width:34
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
            view = PearToolbarValue(item, @selector(searchField));
            if (view) {
                /* A bare NSSearchField is invisible: give it the capsule
                 * bezel and the item's placeholder like AppKit does. */
                if ([view respondsToSelector:@selector(setBezeled:)])
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(view, @selector(setBezeled:), YES);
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
                                                                 title:@"" width:34 group:nil];
                    button.pearImage = [NSImage imageWithSystemSymbolName:@"magnifyingglass"
                                                 accessibilityDescription:@"Search"];
                    button.pearInvokeTarget = _pearWindow;
                    button.pearInvokeSelector = @selector(makeFirstResponder:);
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
                                                          title:item.label width:34 group:nil];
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
                NSInteger arrow = [[cell valueForKey:@"arrowPosition"] integerValue];
                CGFloat popupWidth = arrow == 2 ? 48.0 : 34.0;
                PearToolbarButton *button = [self _newButtonForItem:item index:-1
                                                              title:item.label width:popupWidth group:nil];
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
                    CGFloat fit = MAX(34.0, ceil(PearToolbarTextWidth(item.label)) + 20.0);
                    [self _addControlView:button width:fit];
                }
                [group addObject:button];
                continue;
            }
        }
        if (view && [view isKindOfClass:[NSButton class]]) {
            if ([view isKindOfClass:[NSPopUpButton class]]) {
                /* an item-less pop-up: keep the native view */
            } else {
                NSButton *button = (NSButton *)view;
                id image = PearToolbarValue(button, @selector(image));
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
            if ([view isKindOfClass:[NSSearchField class]] &&
                [view respondsToSelector:@selector(setBezeled:)])
                ((void (*)(id, SEL, BOOL))objc_msgSend)(view, @selector(setBezeled:), YES);
            [self _addControlView:view width:[self _widthForView:view item:item]];
            [group addObject:view];
            continue;
        }
        if (view && [view isKindOfClass:[NSView class]]) {
            /* Any other application-provided view keeps its natural size. */
            [self _addControlView:view width:[self _widthForView:view item:item]];
            [group addObject:view];
            continue;
        }
        if (view && [view respondsToSelector:@selector(segmentCount)]) {
            NSInteger count = ((NSInteger (*)(id, SEL))objc_msgSend)(view, @selector(segmentCount));
            for (NSInteger index = 0; index < count; index++) {
                PearToolbarButton *button = [self _newButtonForItem:item
                                                              index:index
                                                              title:(index == 0 ? @"Back" : @"Forward")
                                                              width:34 group:nil];
                [group addObject:button];
            }
            continue;
        }

        /* Image-only toolbar item: a button that draws the item's image (or
         * its label as a fallback). */
        id image = PearToolbarValue(item, @selector(image));
        NSString *label = item.label ?: @"";
        CGFloat width = [image isKindOfClass:[NSImage class]] ? 34 :
            MAX(34.0, ceil(PearToolbarTextWidth(label)) + 20.0);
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
            for (NSView *v in views) {
                NSNumber *stored = objc_getAssociatedObject(v, kPearToolbarWidthKey);
                w += stored ? [stored doubleValue] : 34.0;
            }
            if (views.count > 1) w += PEAR_ITEM_GAP * (views.count - 1);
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
     * unified windows keep the title beside the traffic lights (x = 82). */
    BOOL hasNav = _navigationalGroups.count > 0;
    CGFloat baseMargin = PEAR_EDGE_MARGIN;
    CGFloat leadingContentEnd = PEAR_EDGE_MARGIN;
    CGFloat titleOrigin = 82.0;
    if (_pearUnified && _pearWindow) {
        id rawTitle = PearToolbarValue(_pearWindow, @selector(title));
        id rawSubtitle = PearToolbarValue(_pearWindow, @selector(subtitle));
        CGFloat block = 0;
        if ([rawTitle isKindOfClass:[NSString class]] && [rawTitle length]) {
            NSDictionary *titleAttrs = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:13] };
            block = MAX(block, [(NSString *)rawTitle sizeWithAttributes:titleAttrs].width);
        }
        if ([rawSubtitle isKindOfClass:[NSString class]] && [rawSubtitle length]) {
            NSDictionary *subAttrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:11] };
            block = MAX(block, [(NSString *)rawSubtitle sizeWithAttributes:subAttrs].width);
        }
        CGFloat sidebarWidth = PearToolbarSidebarWidth(_pearWindow);
        baseMargin = sidebarWidth > 1 ? sidebarWidth + 14.0 : PEAR_EDGE_MARGIN;
        if (hasNav) {
            NSUInteger lastNav = _navigationalGroups.lastIndex;
            CGFloat navWidth = 0;
            for (NSUInteger i = 0; i <= lastNav && i < count; i++) {
                if (kinds[i] == 2) navWidth += widths[i];
                else if (kinds[i] == 0) navWidth += PEAR_FIXED_SPACE;
            }
            titleOrigin = baseMargin + navWidth + 28.0;
            leadingContentEnd = MAX(baseMargin, titleOrigin + ceil(block) + 12.0);
        } else {
            titleOrigin = 82.0;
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
        if ((NSInteger)i == extraBeforeGroupIndex)
            x = width - PEAR_EDGE_MARGIN - (total - navWidthForLayout);
        NSArray<NSView *> *views = _elements[i];
        for (NSUInteger k = 0; k < views.count; k++) {
            NSView *v = views[k];
            NSNumber *stored = objc_getAssociatedObject(v, kPearToolbarWidthKey);
            CGFloat w = stored ? [stored doubleValue] : 34.0;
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
            CGFloat rowHeight = MIN(PEAR_ITEM_ROW_HEIGHT, height);
            CGFloat y = floor((rowHeight - h) / 2.0);
            [v setFrame:NSMakeRect(round(x), y, w, h)];
            x += w + ((k + 1 < views.count) ? PEAR_ITEM_GAP : 0);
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
            [[NSColor colorWithCalibratedWhite:0.65 alpha:0.18] setFill];
            NSRectFill(NSMakeRect(0, 0, b.size.width, 1));
        } else {
            /* Very light chrome blending into the white content, subtle bottom line. */
            [[NSColor colorWithCalibratedWhite:249.0 / 255.0 alpha:1.0] setFill];
            NSRectFill(b);
            [[NSColor colorWithCalibratedWhite:0 alpha:0.08] setFill];
            NSRectFill(NSMakeRect(0, 0, b.size.width, 1));
        }
    } else {
        /* Unified window: the title row overlays the window background (white
         * in light, 30 grey in dark) and an inset sidebar material, so keep the
         * host transparent and only add the hairline under the item row. */
        if (dark) [[NSColor colorWithCalibratedWhite:1 alpha:0.10] setFill];
        else [[NSColor colorWithCalibratedWhite:0 alpha:0.07] setFill];
        NSRectFill(NSMakeRect(0, 0, b.size.width, 1));
    }

    if (!_pearUnified || !_pearWindow) return;
    /* Unified chrome: title and subtitle sit in the top 32 pt row, left of the
     * toolbar items (x = 82 clears the traffic-light group); the item row
     * occupies the lower 44 pt. */
    NSString *title = @"";
    id rawTitle = PearToolbarValue(_pearWindow, @selector(title));
    if ([rawTitle isKindOfClass:[NSString class]]) title = rawTitle;
    NSString *subtitle = @"";
    id rawSubtitle = PearToolbarValue(_pearWindow, @selector(subtitle));
    if ([rawSubtitle isKindOfClass:[NSString class]]) subtitle = rawSubtitle;

    /* titleVisibility is an NSInteger enum (1 == hidden), not an object. */
    SEL titleVisSel = @selector(titleVisibility);
    BOOL titleHidden = [_pearWindow respondsToSelector:titleVisSel] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(_pearWindow, titleVisSel) == 1;
    if (titleHidden || !title.length) return;

    /* Unified row: title/subtitle sit near the top of the 52 pt chrome row
     * (traffic lights are centred at the same height by OpenBackend), the
     * toolbar items are centred vertically in the row. */
    /* The backend owns the window title text (OpenDrawTitleText); the host
     * only draws the subtitle below it, at the same block position the
     * title occupies (titleTop is its baseline in host coordinates).  The
     * title width still reserves the leading margin in layout. */
    CGFloat inkWhite = dark ? 0.63 : 0.85;
    (void)inkWhite;
    NSColor *subColor = [NSColor colorWithCalibratedWhite:(dark ? 1 : 0) alpha:(dark ? 0.52 : 0.52)];
    NSFont *titleFont = [NSFont boldSystemFontOfSize:13];
    NSFont *subFont = [NSFont systemFontOfSize:11];
    NSDictionary *titleAttrs = @{ NSFontAttributeName: titleFont,
                                  NSForegroundColorAttributeName: subColor };
    CGSize ts = [title sizeWithAttributes:titleAttrs];
    if (subtitle.length) {
        NSDictionary *subAttrs = @{ NSFontAttributeName: subFont,
                                    NSForegroundColorAttributeName: subColor };
        CGSize ss = [subtitle sizeWithAttributes:subAttrs];
        CGFloat titleTop = MAX(0.0, b.size.height - 9.0 - ts.height);
        CGFloat subTop = titleTop - ss.height - 1.0;
        [subtitle drawAtPoint:CGPointMake(PearToolbarTitleOriginX(_pearWindow), subTop)
               withAttributes:subAttrs];
    }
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
        if (group && [group respondsToSelector:@selector(setSelectedIndex:)])
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(group, @selector(setSelectedIndex:), index);
        /* Reflect the selection in the sibling buttons of the group. */
        id parent = group ?: item;
        for (NSView *v in _toolbarControls) {
            if (![v isKindOfClass:[PearToolbarButton class]]) continue;
            PearToolbarButton *b = (PearToolbarButton *)v;
            if (b.pearGroup != parent) continue;
            b.pearSelected = (b.pearIndex == index);
            [b setNeedsDisplay:YES];
        }
    }
    /* Invoke the action on the item (or the group for a group subitem) once,
     * matching AppKit's sender semantics. */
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
    CGFloat height = MIN(chrome, MAX(0.0, boundsHeight));
    CGFloat y = boundsHeight - height;
    CGRect frame = NSMakeRect(0, y, content.bounds.size.width, height);
    if (!CGRectEqualToRect(host.frame, frame))
        [host setFrame:frame];
    else
        [host layoutToolbarItems];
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
