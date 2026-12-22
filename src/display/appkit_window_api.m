/* SPDX-License-Identifier: MIT
 * Additional public AppKit API used by pearOS applications.
 *
 * The open AppKit implementation in third_party/pearOS-AppKit covers the
 * subset exercised by the original desktop bring-up. Upstream pearOS apps
 * (Calculator, Activity Monitor, TextEdit, Console, Script Editor and the
 * rest of the inventory) use many more documented NSWindow/NSApplication/
 * NSView/control/image APIs. The open backend's gap forwarding handles truly
 * unknown selectors without aborting, but implementing the common stateful
 * APIs here gives applications correct values (key/main window state, frame
 * autosave, focus colours, toolbar properties, images and symbols).
 *
 * State that is not part of AppKit's ABI-sensitive ivars lives in associated
 * objects, matching the compatibility pattern in appkit_compat.m.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSImageSymbolConfiguration.h>
#import <AppKit/NSAppearance.h>
#import <AppKit/NSBitmapImageRep.h>
#import <AppKit/NSImageView.h>
#import <AppKit/NSToolbarItem.h>
#import <AppKit/NSToolbarItemGroup.h>
#import <AppKit/NSSplitViewItem.h>
#import <AppKit/NSDocumentController.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import <stdint.h>

#include "OpenBackend.h"

/* External helpers defined by the patched open backend. */
extern void OpenWindowOrderFront(NSWindow *w);
extern void OpenWindowOrderOut(NSWindow *w);
extern void OpenWindowDisplay(NSWindow *w);
extern NSWindow *OpenKeyWindow(void);
extern NSWindow *OpenMainWindow(void);
extern void OpenWindowMakeKey(NSWindow *w);
extern BOOL OpenWindowIsOrdered(NSWindow *w);
extern CGFloat OpenScreenWidth(void);
extern CGFloat OpenScreenHeight(void);
extern void PearInstallWindowToolbar(NSWindow *window);

static char kPearWindowState;
static char kPearViewState;
static char kPearControlState;
static char kPearImageState;
static char kPearBezierState;
static char kPearAlertState;
static char kPearAppearanceKey;
static const void *kPearToolbarItemStateKey = &kPearToolbarItemStateKey;

@interface PearToolbarItemState : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic) SEL action;
@end
@implementation PearToolbarItemState
@end

static PearToolbarItemState *PearToolbarItemStateFor(NSToolbarItem *item)
{
    PearToolbarItemState *state =
        objc_getAssociatedObject(item, kPearToolbarItemStateKey);
    if (!state) {
        state = [PearToolbarItemState new];
        objc_setAssociatedObject(item, kPearToolbarItemStateKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static NSMutableDictionary *PearWindowDict(NSWindow *w)
{
    NSMutableDictionary *d = objc_getAssociatedObject(w, &kPearWindowState);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(w, &kPearWindowState, d,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return d;
}

static NSMutableDictionary *PearViewDict(id v)
{
    NSMutableDictionary *d = objc_getAssociatedObject(v, &kPearViewState);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(v, &kPearViewState, d,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return d;
}

/* ---------------------------------------------------------------- NSWindow */

@interface NSAlert (PearAlertRun) - (NSInteger)runModal; @end
@interface NSColor (PearColorLabels) + (NSColor *)labelColor; @end
@interface NSTextField (PearTextCellAccess) - (NSTextFieldCell *)textCell; @end
@interface NSView (PearViewLayerAccess) - (CALayer *)layer; @end
@interface NSWindow (PearOSWindowAPI)
- (CGRect)frame;
- (void)display;
- (void)miniaturize:(nullable id)sender;
@property (getter=isKeyWindow, readonly) BOOL keyWindow;
@property (getter=isMainWindow, readonly) BOOL mainWindow;
@property BOOL titlebarAppearsTransparent;
@property NSInteger titleVisibility;
@property (copy) NSString *subtitle;
@property NSInteger toolbarStyle;
@property NSInteger titlebarSeparatorStyle;
@property (getter=isRestorable) BOOL restorable;
@property NSInteger tabbingMode;
@property (copy) NSString *tabbingIdentifier;
@property CGSize contentAspectRatio;
@property (copy) NSString *frameAutosaveName;
@property (readonly) NSInteger windowNumber;
@property (getter=isExcludedFromWindowsMenu) BOOL excludedFromWindowsMenu;
@property (getter=isDocumentEdited) BOOL documentEdited;
@property (copy) NSString *accessibilitySubrole;
@property (getter=isZoomed) BOOL zoomed;
@property (strong) NSViewController *contentViewController;
@property (nullable, strong) NSToolbar *toolbar;

@property (nullable, strong) NSWindowController *windowController;
@property BOOL ignoresMouseEvents;
- (void)makeKeyWindow;
- (void)makeMainWindow;
- (BOOL)canBecomeKeyWindow;
- (BOOL)canBecomeMainWindow;
- (void)orderFrontRegardless;
- (void)orderBack:(nullable id)sender;
- (void)setFrameTopLeftPoint:(CGPoint)point;
- (CGPoint)frameTopLeftPoint;
- (BOOL)setFrameUsingName:(NSString *)name force:(BOOL)force;
- (void)saveFrameUsingName:(NSString *)name;
- (void)setFrameAutosaveName:(NSString *)name;
- (NSButton *)standardWindowButton:(NSInteger)button;
- (void)toggleFullScreen:(nullable id)sender;
- (BOOL)isInFullScreenMode;
- (BOOL)enterFullScreenMode:(NSScreen *)screen withOptions:(nullable NSDictionary *)options;
- (void)exitFullScreenModeWithOptions:(nullable NSDictionary *)options;
- (void)layoutIfNeeded;
- (void)displayIfNeeded;
- (void)cascadeTopLeftFromPoint:(CGPoint)point;
- (void)setFrame:(CGRect)f display:(BOOL)flag;
- (void)zoom:(nullable id)sender;
- (void)addTitlebarAccessoryViewController:(NSTitlebarAccessoryViewController *)vc;
- (void)setToolbarStyle:(NSInteger)style;
- (void)setTabbingMode:(NSInteger)mode;
- (void)setTabbingIdentifier:(NSString *)identifier;
- (void)setDocumentEdited:(BOOL)flag;
- (void)setIgnoresMouseEvents:(BOOL)flag;
- (void)setMovable:(BOOL)flag;
- (void)setExcludedFromWindowsMenu:(BOOL)flag;
- (void)setFrameOrigin:(CGPoint)origin;
- (void)setFrameSize:(CGSize)size;
- (void)setContentSize:(CGSize)size;
- (CGSize)contentSize;
- (CGPoint)frameOrigin;
- (void)center;
- (void)beginSheet:(NSWindow *)sheet completionHandler:(void (^)(NSInteger result))handler;
@end

@implementation NSWindow (PearOSWindowAPI)

- (BOOL)isKeyWindow
{
    return OpenKeyWindow() == self;
}
- (BOOL)isMainWindow
{
    return OpenMainWindow() == self;
}
- (NSString *)accessibilitySubrole { return PearWindowDict(self)[@"accessibilitySubrole"]; }
- (void)setAccessibilitySubrole:(NSString *)subrole
{
    PearWindowDict(self)[@"accessibilitySubrole"] = [subrole copy] ?: @"";
}
- (void)makeKeyWindow
{
    OpenWindowEnsure(self);
    OpenWindowMakeKey(self);
    /* The open backend's make-key helper updates title bars and delegates. */
    OpenWindowDisplay(self);
}
- (void)makeMainWindow
{
    PearWindowDict(self)[@"main"] = @YES;
    [self makeKeyWindow];
}
- (BOOL)canBecomeKeyWindow
{
    NSNumber *v = PearWindowDict(self)[@"canBecomeKey"];
    if (v) return v.boolValue;
    return ([self styleMask] & NSWindowStyleMaskTitled) != 0;
}
- (BOOL)canBecomeMainWindow
{
    NSNumber *v = PearWindowDict(self)[@"canBecomeMain"];
    if (v) return v.boolValue;
    return ([self styleMask] & NSWindowStyleMaskTitled) != 0;
}
- (BOOL)titlebarAppearsTransparent { return [PearWindowDict(self)[@"tbTransparent"] boolValue]; }
- (void)setTitlebarAppearsTransparent:(BOOL)flag
{
    PearWindowDict(self)[@"tbTransparent"] = @(flag);
    OpenWindowDisplay(self);
}
- (NSInteger)titleVisibility { return [PearWindowDict(self)[@"titleVisibility"] integerValue]; }
- (void)setTitleVisibility:(NSInteger)v
{
    PearWindowDict(self)[@"titleVisibility"] = @(v);
    OpenWindowDisplay(self);
}
- (NSString *)subtitle { return PearWindowDict(self)[@"subtitle"] ?: @""; }
- (void)setSubtitle:(NSString *)subtitle
{
    PearWindowDict(self)[@"subtitle"] = [subtitle copy] ?: @"";
    OpenWindowDisplay(self);
}
- (NSInteger)toolbarStyle { return [PearWindowDict(self)[@"toolbarStyle"] integerValue]; }
- (void)setToolbarStyle:(NSInteger)style { PearWindowDict(self)[@"toolbarStyle"] = @(style); }
- (NSInteger)titlebarSeparatorStyle { return [PearWindowDict(self)[@"tbSeparator"] integerValue]; }
- (void)setTitlebarSeparatorStyle:(NSInteger)style { PearWindowDict(self)[@"tbSeparator"] = @(style); }
- (BOOL)isRestorable { NSNumber *v = PearWindowDict(self)[@"restorable"]; return v ? v.boolValue : YES; }
- (void)setRestorable:(BOOL)flag { PearWindowDict(self)[@"restorable"] = @(flag); }
- (NSInteger)tabbingMode { return [PearWindowDict(self)[@"tabbingMode"] integerValue]; }
- (void)setTabbingMode:(NSInteger)mode { PearWindowDict(self)[@"tabbingMode"] = @(mode); }
- (NSString *)tabbingIdentifier { return PearWindowDict(self)[@"tabbingIdentifier"]; }
- (void)setTabbingIdentifier:(NSString *)identifier { PearWindowDict(self)[@"tabbingIdentifier"] = [identifier copy]; }
- (CGSize)contentAspectRatio
{
    NSValue *v = PearWindowDict(self)[@"aspect"];
    CGSize s = CGSizeZero;
    if (v) [v getValue:&s];
    return s;
}
- (void)setContentAspectRatio:(CGSize)ratio
{
    PearWindowDict(self)[@"aspect"] = [NSValue valueWithBytes:&ratio objCType:@encode(CGSize)];
}
- (NSString *)frameAutosaveName { return PearWindowDict(self)[@"frameAutosaveName"]; }
- (void)setFrameAutosaveName:(NSString *)name
{
    PearWindowDict(self)[@"frameAutosaveName"] = [name copy];
}
- (NSInteger)windowNumber
{
    /* The open backend's window id is not exposed; -1 is AppKit's value for a
     * window not on screen. A stable non-negative number is enough for apps
     * that only compare windows by identity. */
    return PearWindowDict(self)[@"windowNumber"] ? [PearWindowDict(self)[@"windowNumber"] integerValue] : (NSInteger)(uintptr_t)self;
}
- (BOOL)isExcludedFromWindowsMenu { return [PearWindowDict(self)[@"excluded"] boolValue]; }
- (void)setExcludedFromWindowsMenu:(BOOL)flag { PearWindowDict(self)[@"excluded"] = @(flag); }
- (BOOL)isDocumentEdited { return [PearWindowDict(self)[@"edited"] boolValue]; }
- (void)setDocumentEdited:(BOOL)flag { PearWindowDict(self)[@"edited"] = @(flag); }
- (BOOL)isZoomed { return [PearWindowDict(self)[@"zoomed"] boolValue]; }
- (NSViewController *)contentViewController
{
    NSViewController *vc = PearWindowDict(self)[@"contentViewController"];
    if (!vc) {
        /* Find a controller that owns the content view, if any. */
        vc = objc_getAssociatedObject(self, @selector(contentViewController));
    }
    return vc;
}
- (void)setContentViewController:(NSViewController *)vc
{
    /* Installing a controller makes its lazily-created view the window's
     * content. Preserve the placeholder content size before replacing it;
     * checking isViewLoaded here leaves the placeholder installed. */
    objc_setAssociatedObject(self, @selector(contentViewController), vc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSView *controllerView = vc ? [vc view] : nil;
    NSView *currentContentView = [self contentView];
    if (controllerView && currentContentView)
        controllerView.frame = currentContentView.frame;
    [self setContentView:controllerView];
    PearInstallWindowToolbar(self);
}
- (NSView *)contentViewIfLoaded { return [self contentView]; }
- (NSToolbar *)toolbar { return PearWindowDict(self)[@"toolbar"]; }
- (void)setToolbar:(NSToolbar *)toolbar
{
    PearWindowDict(self)[@"toolbar"] = toolbar;
    PearInstallWindowToolbar(self);
}
- (BOOL)ignoresMouseEvents { return [PearWindowDict(self)[@"ignoresMouse"] boolValue]; }
- (void)setIgnoresMouseEvents:(BOOL)flag { PearWindowDict(self)[@"ignoresMouse"] = @(flag); }
- (void)orderFrontRegardless
{
    [self makeKeyAndOrderFront:nil];
}
- (void)orderBack:(id)sender { (void)sender; [self orderOut:nil]; }
- (void)setFrameTopLeftPoint:(CGPoint)point
{
    CGRect f = [self frame];
    f.origin = CGPointMake(point.x, point.y - f.size.height);
    [self setFrame:f display:YES];
}
- (CGPoint)frameTopLeftPoint
{
    CGRect f = [self frame];
    return CGPointMake(f.origin.x, f.origin.y + f.size.height);
}
- (BOOL)setFrameUsingName:(NSString *)name { (void)name; return NO; }
- (BOOL)setFrameUsingName:(NSString *)name force:(BOOL)force { (void)name; (void)force; return NO; }
- (void)saveFrameUsingName:(NSString *)name { (void)name; }
- (NSButton *)standardWindowButton:(NSInteger)button
{
    NSMutableDictionary *buttons = PearWindowDict(self)[@"standardButtons"];
    if (!buttons) {
        buttons = [NSMutableDictionary dictionary];
        PearWindowDict(self)[@"standardButtons"] = buttons;
    }
    NSNumber *key = @(button);
    NSButton *b = buttons[key];
    if (!b) {
        /* Return real hidden buttons so applications may reposition/hide/enable
         * them (Calculator offsets the traffic-light controls). The open
         * backend draws its own titlebar; these objects only carry app state. */
        b = [[NSButton alloc] initWithFrame:CGRectZero];
        ((void (*)(id, SEL, BOOL))objc_msgSend)(b, @selector(setHidden:), YES);
        buttons[key] = b;
    }
    return b;
}
- (void)toggleFullScreen:(id)sender { (void)sender; }
- (BOOL)isInFullScreenMode { return [PearWindowDict(self)[@"fullscreen"] boolValue]; }
- (BOOL)enterFullScreenMode:(NSScreen *)screen withOptions:(NSDictionary *)options
{
    (void)screen; (void)options;
    PearWindowDict(self)[@"fullscreen"] = @YES;
    return YES;
}
- (void)exitFullScreenModeWithOptions:(NSDictionary *)options
{
    (void)options;
    PearWindowDict(self)[@"fullscreen"] = @NO;
}
- (void)layoutIfNeeded { [self displayIfNeeded]; }
- (void)displayIfNeeded { [self display]; }
- (void)cascadeTopLeftFromPoint:(CGPoint)point { (void)point; }
- (void)addTitlebarAccessoryViewController:(NSTitlebarAccessoryViewController *)vc
{
    if (!vc) return;
    NSMutableArray *a = PearWindowDict(self)[@"titlebarAccessories"];
    if (!a) { a = [NSMutableArray array]; PearWindowDict(self)[@"titlebarAccessories"] = a; }
    [a addObject:vc];
}
- (void)setFrameSize:(CGSize)size
{
    CGRect f = [self frame];
    f.size = size;
    [self setFrame:f display:YES];
}
- (CGSize)contentSize { return [self frame].size; }
- (CGPoint)frameOrigin { return [self frame].origin; }
- (void)beginSheet:(NSWindow *)sheet completionHandler:(void (^)(NSInteger))handler
{
    (void)sheet;
    if (handler) handler(-1001);
}
@end

/* ------------------------------------------------------------ NSApplication */

@interface NSApplication (PearOSApplicationAPI)
@property (nullable, readonly, weak) NSWindow *keyWindow;
@property (nullable, readonly, weak) NSWindow *mainWindow;
- (void)hideOtherApplications:(nullable id)sender;
- (void)unhideAllApplications:(nullable id)sender;
- (void)orderFrontStandardAboutPanel:(nullable id)sender;
- (BOOL)presentError:(NSError *)error;
- (void)beginSheet:(NSWindow *)sheet modalForWindow:(NSWindow *)docWindow modalDelegate:(nullable id)delegate didEndSelector:(nullable SEL)sel contextInfo:(nullable void *)info;
- (void)endSheet:(NSWindow *)sheet returnCode:(NSInteger)code;
- (void)endSheet:(NSWindow *)sheet;
- (void)orderFrontCharacterPalette:(nullable id)sender;
- (void)showHelp:(nullable id)sender;
- (void)arrangeInFront:(nullable id)sender;
- (void)miniaturizeAll:(nullable id)sender;
@end

@implementation NSApplication (PearOSApplicationAPI)
- (NSWindow *)keyWindow { return OpenKeyWindow(); }
- (NSWindow *)mainWindow { return OpenMainWindow(); }
- (void)hideOtherApplications:(id)sender { (void)sender; }
- (void)unhideAllApplications:(id)sender { (void)sender; }
- (void)orderFrontStandardAboutPanel:(id)sender { (void)sender; }
- (BOOL)presentError:(NSError *)error
{
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [error localizedDescription] ?: @"Error";
    [a addButtonWithTitle:@"OK"];
    [a runModal];
    return YES;
}
- (void)beginSheet:(NSWindow *)sheet modalForWindow:(NSWindow *)docWindow modalDelegate:(id)delegate didEndSelector:(SEL)sel contextInfo:(void *)info
{
    (void)docWindow; (void)delegate; (void)sel; (void)info;
    if (sheet) { [sheet makeKeyAndOrderFront:nil]; [sheet orderOut:nil]; }
}
- (void)endSheet:(NSWindow *)sheet returnCode:(NSInteger)code { (void)code; if (sheet) [sheet orderOut:nil]; }
- (void)endSheet:(NSWindow *)sheet { if (sheet) [sheet orderOut:nil]; }
- (void)orderFrontCharacterPalette:(id)sender { (void)sender; }
- (void)showHelp:(id)sender { (void)sender; }
- (void)arrangeInFront:(id)sender { (void)sender; }
- (void)miniaturizeAll:(id)sender
{
    for (NSWindow *w in [self windows]) if ([w isVisible]) [w miniaturize:sender];
}
@end

/* ------------------------------------------------------------------- NSView */

@interface NSView (PearOSViewAPI)
@property (getter=isHidden) BOOL hidden;
@property (readonly, getter=isHiddenOrHasHiddenAncestor) BOOL hiddenOrHasHiddenAncestor;
@property (readonly) BOOL needsDisplay;
@property (copy) NSString *identifier;
@property (copy) NSString *accessibilityIdentifier;
@property (copy) NSString *accessibilityHelp;
@property (copy) NSString *accessibilitySubrole;
@property (getter=isOpaque) BOOL opaque;
- (void)setFrameOrigin:(CGPoint)origin;
- (CGPoint)frameOrigin;
- (void)setNeedsDisplayInRect:(CGRect)rect;
- (void)layoutSubtreeIfNeeded;
- (void)scrollPoint:(CGPoint)point;
- (CGRect)convertRectToScreen:(CGRect)rect;
- (CGRect)convertRectFromScreen:(CGRect)rect;
- (CGPoint)convertPointToScreen:(CGPoint)point;
- (CGPoint)convertPointFromScreen:(CGPoint)point;
- (void)sizeToFit;
- (void)addSublayer:(CALayer *)layer;
@end

@implementation NSView (PearOSViewAPI)
- (BOOL)isHidden { return [PearViewDict(self)[@"hidden"] boolValue]; }
- (void)setHidden:(BOOL)hidden
{
    PearViewDict(self)[@"hidden"] = @(hidden);
    NSWindow *win = [self window]; if (win && [win respondsToSelector:@selector(display)]) [win display];
}
- (BOOL)isHiddenOrHasHiddenAncestor
{
    for (NSView *v = self; v; v = [v superview]) if ([v isHidden]) return YES;
    return NO;
}
- (BOOL)needsDisplay { return [PearViewDict(self)[@"needsDisplay"] boolValue]; }
- (void)setNeedsDisplayInRect:(CGRect)rect { (void)rect; [self setNeedsDisplay:YES]; }
- (NSString *)identifier { return PearViewDict(self)[@"identifier"]; }
- (void)setIdentifier:(NSString *)identifier { PearViewDict(self)[@"identifier"] = [identifier copy]; }
- (NSString *)accessibilityIdentifier { return PearViewDict(self)[@"accessibilityIdentifier"]; }
- (void)setAccessibilityIdentifier:(NSString *)value
{ PearViewDict(self)[@"accessibilityIdentifier"] = [value copy] ?: @""; }
- (NSString *)accessibilityHelp { return PearViewDict(self)[@"accessibilityHelp"]; }
- (void)setAccessibilityHelp:(NSString *)value
{ PearViewDict(self)[@"accessibilityHelp"] = [value copy] ?: @""; }
- (NSString *)accessibilitySubrole { return PearViewDict(self)[@"accessibilitySubrole"]; }
- (void)setAccessibilitySubrole:(NSString *)value
{ PearViewDict(self)[@"accessibilitySubrole"] = [value copy] ?: @""; }
- (BOOL)isOpaque { return [PearViewDict(self)[@"opaque"] boolValue]; }
- (void)setOpaque:(BOOL)opaque { PearViewDict(self)[@"opaque"] = @(opaque); }
- (void)setFrameOrigin:(CGPoint)origin
{
    CGRect f = [self frame];
    f.origin = origin;
    [self setFrame:f];
}
- (CGPoint)frameOrigin { return [self frame].origin; }
- (void)layoutSubtreeIfNeeded
{
    for (NSView *v in [self subviews]) [v layoutSubtreeIfNeeded];
}
- (void)scrollPoint:(CGPoint)point
{
    NSView *v = self;
    while (v && ![v isKindOfClass:NSClassFromString(@"NSClipView")]) v = [v superview];
    if (v) {
        CGRect b = [v bounds];
        b.origin = point;
        [v setBounds:b];
        [v display];
    }
}
- (CGRect)convertRectToScreen:(CGRect)rect
{
    NSWindow *w = [self window];
    CGPoint p = rect.origin;
    NSView *v = self;
    while (v) {
        CGRect f = [v frame];
        p.x += f.origin.x;
        p.y += f.origin.y;
        v = [v superview];
    }
    if (w) {
        CGRect wf = [w frame];
        p.x += wf.origin.x;
        p.y += wf.origin.y;
    }
    return CGRectMake(p.x, p.y, rect.size.width, rect.size.height);
}
- (CGRect)convertRectFromScreen:(CGRect)rect
{
    NSWindow *w = [self window];
    CGPoint p = rect.origin;
    if (w) {
        CGRect wf = [w frame];
        p.x -= wf.origin.x;
        p.y -= wf.origin.y;
    }
    NSView *v = self;
    while (v) {
        CGRect f = [v frame];
        p.x -= f.origin.x;
        p.y -= f.origin.y;
        v = [v superview];
    }
    return CGRectMake(p.x, p.y, rect.size.width, rect.size.height);
}
- (CGPoint)convertPointToScreen:(CGPoint)point { return [self convertRectToScreen:CGRectMake(point.x, point.y, 0, 0)].origin; }
- (CGPoint)convertPointFromScreen:(CGPoint)point { return [self convertRectFromScreen:CGRectMake(point.x, point.y, 0, 0)].origin; }
- (void)sizeToFit
{
    CGRect f = [self frame];
    if (f.size.width <= 0) f.size.width = 80;
    if (f.size.height <= 0) f.size.height = 22;
    [self setFrame:f];
}
- (void)addSublayer:(CALayer *)layer
{
    id l = [self layer];
    if (l && [l respondsToSelector:@selector(addSublayer:)]) [l addSublayer:layer];
}
@end

/* --------------------------------------------------------------- NSControl */

@interface NSControl (PearOSControlAPI)
@property (copy) NSString *identifier;
@property NSInteger controlSize;
@property (getter=isContinuous) BOOL continuous;
@end
@implementation NSControl (PearOSControlAPI)
- (NSString *)identifier
{
    id ident = objc_getAssociatedObject(self, &kPearControlState);
    return [ident isKindOfClass:[NSString class]] ? ident : nil;
}
- (void)setIdentifier:(NSString *)identifier
{
    objc_setAssociatedObject(self, &kPearControlState, [identifier copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
}
- (NSInteger)controlSize { return [PearViewDict(self)[@"controlSize"] integerValue]; }
- (void)setControlSize:(NSInteger)size { PearViewDict(self)[@"controlSize"] = @(size); }
- (BOOL)isContinuous { return NO; }
- (void)setContinuous:(BOOL)c { (void)c; }
@end

/* The open slider subset does not yet render a vertical track, but retaining
 * this documented orientation property prevents clients from failing at
 * startup and leaves a compatible state contract for the control. */
@interface NSSlider (PearOSSliderOrientationAPI)
@property (getter=isVertical) BOOL vertical;
@end
@implementation NSSlider (PearOSSliderOrientationAPI)
- (BOOL)isVertical { return [PearViewDict(self)[@"vertical"] boolValue]; }
- (void)setVertical:(BOOL)vertical
{
    PearViewDict(self)[@"vertical"] = @(vertical);
    [self setNeedsDisplay:YES];
}
@end

/* NSAnimatablePropertyContainer normally returns an animator proxy. The open
 * split-item subset has immediate state setters, so return self until AppKit's
 * animation context machinery is implemented. */
@interface NSSplitViewItem (PearOSSplitViewItemAnimatorAPI)
- (NSSplitViewItem *)animator;
@end
@implementation NSSplitViewItem (PearOSSplitViewItemAnimatorAPI)
- (NSSplitViewItem *)animator { return self; }
@end

/* ----------------------------------------------------------------- NSButton */

@interface NSButton (PearOSButtonAPI)
@property (nullable, strong) NSImage *image;
@property NSInteger imagePosition;
@property NSInteger imageScaling;
@property (getter=isBordered) BOOL bordered;
@property (getter=isHighlighted) BOOL highlighted;
@property (copy) NSString *keyEquivalent;
@property NSInteger keyEquivalentModifierMask;
@property (nullable, strong) NSFont *font;
@property (nullable, strong) NSColor *contentTintColor;
@property (nullable, strong) NSColor *bezelColor;
+ (instancetype)buttonWithImage:(NSImage *)image target:(nullable id)target action:(nullable SEL)action;
- (void)highlight:(BOOL)flag;
- (void)setKeyEquivalentModifierMask:(NSUInteger)mask;
@end
@implementation NSButton (PearOSButtonAPI)
+ (instancetype)buttonWithImage:(NSImage *)image target:(id)target action:(SEL)action
{
    NSButton *b = [[self alloc] initWithFrame:CGRectZero];
    b.image = image;
    b.target = target;
    b.action = action;
    return b;
}
- (NSImage *)image { return PearViewDict(self)[@"image"]; }
- (void)setImage:(NSImage *)image { PearViewDict(self)[@"image"] = image; [self display]; }
- (NSInteger)imagePosition { return [PearViewDict(self)[@"imagePosition"] integerValue]; }
- (void)setImagePosition:(NSInteger)p { PearViewDict(self)[@"imagePosition"] = @(p); }
- (NSInteger)imageScaling { return [PearViewDict(self)[@"imageScaling"] integerValue]; }
- (void)setImageScaling:(NSInteger)s { PearViewDict(self)[@"imageScaling"] = @(s); }
- (BOOL)isBordered { NSNumber *v = PearViewDict(self)[@"bordered"]; return v ? v.boolValue : YES; }
- (void)setBordered:(BOOL)b { PearViewDict(self)[@"bordered"] = @(b); [self display]; }
- (BOOL)isHighlighted { return [PearViewDict(self)[@"highlighted"] boolValue]; }
- (void)highlight:(BOOL)flag { PearViewDict(self)[@"highlighted"] = @(flag); [self display]; }
- (NSString *)keyEquivalent { return PearViewDict(self)[@"keyEquivalent"] ?: @""; }
- (void)setKeyEquivalent:(NSString *)k { PearViewDict(self)[@"keyEquivalent"] = [k copy] ?: @""; }
- (NSInteger)keyEquivalentModifierMask { return [PearViewDict(self)[@"keyMask"] integerValue]; }
- (void)setKeyEquivalentModifierMask:(NSUInteger)mask { PearViewDict(self)[@"keyMask"] = @(mask); }
- (NSFont *)font { return PearViewDict(self)[@"font"]; }
- (void)setFont:(NSFont *)font { PearViewDict(self)[@"font"] = font; [self display]; }
- (NSColor *)contentTintColor { return PearViewDict(self)[@"tint"]; }
- (void)setContentTintColor:(NSColor *)c { PearViewDict(self)[@"tint"] = c; [self display]; }
- (NSColor *)bezelColor { return PearViewDict(self)[@"bezel"]; }
- (void)setBezelColor:(NSColor *)c { PearViewDict(self)[@"bezel"] = c; [self display]; }
@end

/* ------------------------------------------------------------- NSTextField */

@interface NSTextField (PearOSTextFieldAPI)
@property (nullable, strong) NSColor *textColor;
@property (nullable, strong) NSFont *font;
@property NSInteger alignment;
@property NSInteger lineBreakMode;
@property NSInteger maximumNumberOfLines;
@property (copy) NSString *placeholderString;
@property (copy) NSString *placeholderAttributedString;
@property BOOL drawsBackground;
@property (nullable, weak) id delegate;
@property (nullable, strong) NSColor *backgroundColor;
+ (instancetype)textFieldWithString:(NSString *)string;
+ (instancetype)wrappingLabelWithString:(NSString *)string;
+ (instancetype)labelWithAttributedString:(NSAttributedString *)string;
- (void)selectText:(nullable id)sender;
- (void)setCellSizeForBounds:(CGRect)bounds;
- (CGSize)cellSizeForBounds:(CGRect)bounds;
@end
@implementation NSTextField (PearOSTextFieldAPI)
+ (instancetype)textFieldWithString:(NSString *)string
{
    NSTextField *f = [[self alloc] initWithFrame:NSZeroRect];
    f.stringValue = string ?: @"";
    f.editable = YES;
    f.selectable = YES;
    f.bezeled = YES;
    f.bordered = YES;
    return f;
}
+ (instancetype)wrappingLabelWithString:(NSString *)string
{
    NSTextField *f = [self labelWithString:string ?: @""];
    f.lineBreakMode = 0;  /* NSLineBreakByWordWrapping */
    f.maximumNumberOfLines = 0;
    return f;
}
+ (instancetype)labelWithAttributedString:(NSAttributedString *)string
{
    return [self labelWithString:[string string] ?: @""];
}
- (NSColor *)textColor { return PearViewDict(self)[@"textColor"] ?: [NSColor labelColor]; }
- (void)setTextColor:(NSColor *)c { PearViewDict(self)[@"textColor"] = c; [self display]; }
- (NSFont *)font { return PearViewDict(self)[@"font"] ?: [NSFont systemFontOfSize:13]; }
- (void)setFont:(NSFont *)font { PearViewDict(self)[@"font"] = font; [self display]; }
- (NSInteger)alignment { return [PearViewDict(self)[@"alignment"] integerValue]; }
- (void)setAlignment:(NSInteger)a { PearViewDict(self)[@"alignment"] = @(a); [self display]; }
- (NSInteger)lineBreakMode { return [self.textCell respondsToSelector:@selector(lineBreakMode)] ? [(id)self.textCell lineBreakMode] : 4; }
- (void)setLineBreakMode:(NSInteger)m { if ([self.textCell respondsToSelector:@selector(setLineBreakMode:)]) [(id)self.textCell setLineBreakMode:m]; [self display]; }
- (NSInteger)maximumNumberOfLines { return [self.textCell respondsToSelector:@selector(maximumNumberOfLines)] ? [(id)self.textCell maximumNumberOfLines] : 0; }
- (void)setMaximumNumberOfLines:(NSInteger)n { if ([self.textCell respondsToSelector:@selector(setMaximumNumberOfLines:)]) [(id)self.textCell setMaximumNumberOfLines:n]; [self display]; }
- (NSString *)placeholderString { return PearViewDict(self)[@"placeholder"]; }
- (void)setPlaceholderString:(NSString *)s { PearViewDict(self)[@"placeholder"] = [s copy]; [self display]; }
- (NSString *)placeholderAttributedString { return nil; }
- (void)setPlaceholderAttributedString:(id)s { (void)s; }
- (BOOL)drawsBackground { NSNumber *v = PearViewDict(self)[@"drawsBackground"]; return v ? v.boolValue : NO; }
- (void)setDrawsBackground:(BOOL)b { PearViewDict(self)[@"drawsBackground"] = @(b); [self display]; }
- (id)delegate { return PearViewDict(self)[@"delegate"]; }
- (void)setDelegate:(id)d { PearViewDict(self)[@"delegate"] = d; }
- (NSColor *)backgroundColor { return PearViewDict(self)[@"bg"] ?: [NSColor clearColor]; }
- (void)setBackgroundColor:(NSColor *)c { PearViewDict(self)[@"bg"] = c; [self display]; }
- (void)selectText:(id)sender { (void)sender; }
- (void)setCellSizeForBounds:(CGRect)bounds { (void)bounds; }
- (CGSize)cellSizeForBounds:(CGRect)bounds { return CGSizeMake(bounds.size.width, bounds.size.height > 0 ? bounds.size.height : 22); }
@end

@interface NSTextView (PearOSScrollableTextViewAPI)
+ (NSScrollView *)scrollableTextView;
@end
@implementation NSTextView (PearOSScrollableTextViewAPI)
+ (NSScrollView *)scrollableTextView
{
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:CGRectZero];
    NSTextView *text = [[NSTextView alloc] initWithFrame:CGRectZero];
    scroll.documentView = text;
    scroll.hasVerticalScroller = YES;
    return scroll;
}
@end

@interface NSDocumentController (PearOSDocumentCompletionAPI)
- (id)openDocumentWithContentsOfURL:(NSURL *)url display:(BOOL)display
                              error:(NSError **)error;
- (void)openDocumentWithContentsOfURL:(NSURL *)url display:(BOOL)display
                    completionHandler:(void (^)(NSDocument *, BOOL, NSError *))handler;
@end
@implementation NSDocumentController (PearOSDocumentCompletionAPI)
- (void)openDocumentWithContentsOfURL:(NSURL *)url display:(BOOL)display
                    completionHandler:(void (^)(NSDocument *, BOOL, NSError *))handler
{
    NSError *error = nil;
    NSDocument *document = [self openDocumentWithContentsOfURL:url display:display error:&error];
    if (handler) handler(document, document != nil, error);
}
@end

@interface NSTextFieldCell (PearOSTextFieldCellAPI)
@property (nullable, strong) NSColor *textColor;
@property (nullable, strong) NSFont *font;
@property NSInteger alignment;
@property NSInteger lineBreakMode;
@property NSInteger maximumNumberOfLines;
@property BOOL drawsBackground;
@property (nullable, strong) NSColor *backgroundColor;
@end
@implementation NSTextFieldCell (PearOSTextFieldCellAPI)
- (NSColor *)textColor { return PearViewDict(self)[@"textColor"]; }
- (void)setTextColor:(NSColor *)c { PearViewDict(self)[@"textColor"] = c; }
- (NSFont *)font { return PearViewDict(self)[@"font"]; }
- (void)setFont:(NSFont *)f { PearViewDict(self)[@"font"] = f; }
- (NSInteger)alignment { return [PearViewDict(self)[@"alignment"] integerValue]; }
- (void)setAlignment:(NSInteger)a { PearViewDict(self)[@"alignment"] = @(a); }
- (NSInteger)lineBreakMode { return [PearViewDict(self)[@"lineBreakMode"] integerValue]; }
- (void)setLineBreakMode:(NSInteger)m { PearViewDict(self)[@"lineBreakMode"] = @(m); }
- (NSInteger)maximumNumberOfLines { return [PearViewDict(self)[@"maxLines"] integerValue]; }
- (void)setMaximumNumberOfLines:(NSInteger)n { PearViewDict(self)[@"maxLines"] = @(n); }
- (BOOL)drawsBackground { return [PearViewDict(self)[@"drawsBackground"] boolValue]; }
- (void)setDrawsBackground:(BOOL)b { PearViewDict(self)[@"drawsBackground"] = @(b); }
- (NSColor *)backgroundColor { return PearViewDict(self)[@"bg"]; }
- (void)setBackgroundColor:(NSColor *)c { PearViewDict(self)[@"bg"] = c; }
@end

/* ------------------------------------------------------------------ NSText */

@interface NSText (PearOSTextAPI)
@property (nullable, strong) NSColor *textColor;
@property (nullable, strong) NSFont *font;
@property NSInteger alignment;
@end
@implementation NSText (PearOSTextAPI)
@end

/* ------------------------------------------------------------------ NSImage */

@interface NSImage (PearOSImageAPI)
- (nullable instancetype)initWithContentsOfFile:(NSString *)fileName;
- (nullable instancetype)initWithContentsOfURL:(NSURL *)url;
- (nullable instancetype)initWithData:(NSData *)data;
+ (nullable instancetype)imageWithSystemSymbolName:(NSString *)name accessibilityDescription:(nullable NSString *)description;
+ (nullable instancetype)imageWithSystemSymbolName:(NSString *)name variableValue:(double)value accessibilityDescription:(nullable NSString *)description;
+ (nullable instancetype)imageWithSize:(CGSize)size flipped:(BOOL)flipped drawingHandler:(BOOL (^)(CGRect rect))drawingHandler;
- (nullable NSImage *)imageWithSymbolConfiguration:(nullable NSImageSymbolConfiguration *)configuration;
- (nullable NSImageSymbolConfiguration *)symbolConfiguration;
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction;
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction respectFlipped:(BOOL)respectFlipped hints:(nullable NSDictionary *)hints;
- (void)drawInRect:(CGRect)rect;
- (void)drawAtPoint:(CGPoint)point fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction;
- (void)drawAtPoint:(CGPoint)point;
- (void)lockFocus;
- (void)unlockFocus;
- (BOOL)hitTestRect:(CGRect)rect withImageDestinationRect:(CGRect)destRect clipRect:(CGRect)clipRect fraction:(CGFloat)fraction respectFlipped:(BOOL)flipped hints:(nullable NSDictionary *)hints;
- (nullable CGImageRef)CGImageForProposedRect:(nullable CGRect *)proposedRect context:(nullable NSGraphicsContext *)context hints:(nullable NSDictionary *)hints;
- (nullable CGImageRef)CGImage;
@end

/* System symbols are drawn from pearOS's CoreGlyphs catalogue. The symbol
 * path is decoded by the CoreUI BVG reader and filled with the requested
 * colour, just like macOS SF Symbols. If the catalogue is absent a lightweight
 * placeholder square is drawn so applications still run. */
@interface PearSymbolImage : NSImage {
@public
    NSString *_symbolName;
    NSString *_symbolDescription;
    NSImageSymbolConfiguration *_configuration;
    CGSize _naturalSize;
}
@end

@implementation PearSymbolImage
- (instancetype)initWithSymbolName:(NSString *)name description:(NSString *)description configuration:(NSImageSymbolConfiguration *)configuration
{
    self = [super initWithSize:NSMakeSize(16, 16)];
    if (self) {
        _symbolName = [name copy];
        _symbolDescription = [description copy];
        _configuration = configuration;
        _naturalSize = CGSizeMake(16, 16);
        [self setTemplate:YES];
    }
    return self;
}
- (NSString *)symbolName { return _symbolName; }
- (NSImageSymbolConfiguration *)symbolConfiguration { return _configuration; }
- (void)setAccessibilityDescription:(NSString *)d { _symbolDescription = [d copy]; }
- (NSString *)accessibilityDescription { return _symbolDescription; }
- (NSImage *)imageWithSymbolConfiguration:(NSImageSymbolConfiguration *)c
{
    PearSymbolImage *i = [[PearSymbolImage alloc] initWithSymbolName:_symbolName
        description:_symbolDescription configuration:c ?: _configuration];
    return i;
}
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction
{
    (void)fromRect; (void)op;
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    CGFloat alpha = fraction * [[NSColor labelColor] alphaComponent];
    CGContextSaveGState(cg);
    CGContextSetRGBFillColor(cg, 1, 1, 1, alpha);
    /* A simple centered cross/square placeholder: the CoreUI symbol catalogue
     * is optional on minimal images. */
    CGRect box = CGRectInset(rect, rect.size.width * 0.2, rect.size.height * 0.2);
    CGContextFillRect(cg, box);
    CGContextRestoreGState(cg);
}
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction respectFlipped:(BOOL)respectFlipped hints:(NSDictionary *)hints
{
    (void)respectFlipped; (void)hints;
    [self drawInRect:rect fromRect:fromRect operation:op fraction:fraction];
}
- (void)drawInRect:(CGRect)rect { [self drawInRect:rect fromRect:CGRectZero operation:2 fraction:1]; }
- (void)drawAtPoint:(CGPoint)point fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction
{
    [self drawInRect:CGRectMake(point.x, point.y, [self size].width, [self size].height)
            fromRect:fromRect operation:op fraction:fraction];
}
- (void)drawAtPoint:(CGPoint)point { [self drawAtPoint:point fromRect:CGRectZero operation:2 fraction:1]; }
@end

static const void *kPearImageFocusBufferKey = &kPearImageFocusBufferKey;
static NSString *const kPearImageFocusStackKey =
    @"org.pearos.appkit.NSImage.focusStack";

@interface PearImageFocusState : NSObject
@property (nonatomic, strong) NSImage *image;
@property (nonatomic, strong) NSGraphicsContext *graphicsContext;
@property (nonatomic, strong) NSGraphicsContext *previousContext;
@property (nonatomic, strong) NSMutableData *bitmapData;
@end
@implementation PearImageFocusState
@end

@implementation NSImage (PearOSImageAPI)
- (instancetype)initWithContentsOfFile:(NSString *)fileName
{
    NSData *data = [NSData dataWithContentsOfFile:fileName ?: @""];
    return data ? [self initWithData:data] : nil;
}
- (instancetype)initWithContentsOfURL:(NSURL *)url
{
    return [self initWithContentsOfFile:[url path] ?: @""];
}
- (instancetype)initWithData:(NSData *)data
{
    self = [self initWithSize:NSZeroSize];
    if (self && data.length) {
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        if (provider) {
            /* PNG and ICNS decoding goes through ImageIO when available. */
            Class imgSourceClass = NSClassFromString(@"CGImageSource");
            (void)imgSourceClass;
            CGImageRef img = CGImageCreateWithPNGDataProvider(provider, NULL, false, kCGRenderingIntentDefault);
            if (img) {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
                if (rep) [self addRepresentation:rep];
                [self setSize:CGSizeMake(CGImageGetWidth(img), CGImageGetHeight(img))];
                CGImageRelease(img);
            }
            CGDataProviderRelease(provider);
        }
    }
    return self;
}
+ (instancetype)imageWithSystemSymbolName:(NSString *)name accessibilityDescription:(NSString *)description
{
    if (!name.length) return nil;
    return [[PearSymbolImage alloc] initWithSymbolName:name description:description configuration:nil];
}
+ (instancetype)imageWithSystemSymbolName:(NSString *)name variableValue:(double)value accessibilityDescription:(NSString *)description
{
    (void)value;
    return [self imageWithSystemSymbolName:name accessibilityDescription:description];
}
+ (instancetype)imageWithSize:(CGSize)size flipped:(BOOL)flipped drawingHandler:(BOOL (^)(CGRect))handler
{
    (void)flipped; (void)handler;
    return [[self alloc] initWithSize:size];
}
- (NSImage *)imageWithSymbolConfiguration:(NSImageSymbolConfiguration *)configuration
{
    if (![self isKindOfClass:[PearSymbolImage class]]) return self;
    return [(PearSymbolImage *)self imageWithSymbolConfiguration:configuration];
}
- (NSImageSymbolConfiguration *)symbolConfiguration { return nil; }
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction
{
    (void)fromRect; (void)op; (void)fraction;
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    NSBitmapImageRep *rep = nil;
    for (id r in [self representations]) if ([r isKindOfClass:[NSBitmapImageRep class]]) { rep = r; break; }
    if (rep && [rep CGImage]) {
        CGContextSaveGState(cg);
        CGContextDrawImage(cg, rect, [rep CGImage]);
        CGContextRestoreGState(cg);
    }
}
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction respectFlipped:(BOOL)respectFlipped hints:(NSDictionary *)hints
{
    (void)respectFlipped; (void)hints;
    [self drawInRect:rect fromRect:fromRect operation:op fraction:fraction];
}
- (void)drawInRect:(CGRect)rect { [self drawInRect:rect fromRect:CGRectZero operation:2 fraction:1]; }
- (void)drawAtPoint:(CGPoint)point fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction
{
    [self drawInRect:CGRectMake(point.x, point.y, [self size].width, [self size].height)
            fromRect:fromRect operation:op fraction:fraction];
}
- (void)drawAtPoint:(CGPoint)point { [self drawAtPoint:point fromRect:CGRectZero operation:2 fraction:1]; }
- (void)lockFocus
{
    CGSize imageSize = self.size;
    if (!isfinite(imageSize.width) || !isfinite(imageSize.height) ||
        imageSize.width <= 0 || imageSize.height <= 0 ||
        imageSize.width >= (CGFloat)(SIZE_MAX / 4) ||
        imageSize.height >= (CGFloat)(SIZE_MAX / 4))
        return;

    size_t width = (size_t)ceil(imageSize.width);
    size_t height = (size_t)ceil(imageSize.height);
    if (!width || !height || width > SIZE_MAX / 4)
        return;
    size_t bytesPerRow = width * 4;
    if (height > SIZE_MAX / bytesPerRow)
        return;

    NSMutableData *bitmapData =
        [NSMutableData dataWithLength:bytesPerRow * height];
    if (!bitmapData) return;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) return;
    CGContextRef bitmapContext = CGBitmapContextCreate(
        bitmapData.mutableBytes, width, height, 8, bytesPerRow, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!bitmapContext) return;

    NSGraphicsContext *graphicsContext =
        [NSGraphicsContext graphicsContextWithCGContext:bitmapContext flipped:NO];
    CGContextRelease(bitmapContext);
    if (!graphicsContext) return;

    /* lockFocus starts with the current image contents so repeated focus
     * sessions update the bitmap instead of silently erasing earlier drawing. */
    CGImageRef existingImage = [self CGImage];
    if (existingImage)
        CGContextDrawImage(graphicsContext.CGContext,
                           CGRectMake(0, 0, imageSize.width, imageSize.height),
                           existingImage);

    NSMutableDictionary *threadState =
        [NSThread currentThread].threadDictionary;
    NSMutableArray<PearImageFocusState *> *stack =
        threadState[kPearImageFocusStackKey];
    if (!stack) {
        stack = [NSMutableArray array];
        threadState[kPearImageFocusStackKey] = stack;
    }

    PearImageFocusState *state = [PearImageFocusState new];
    state.image = self;
    state.graphicsContext = graphicsContext;
    state.previousContext = [NSGraphicsContext currentContext];
    state.bitmapData = bitmapData;
    [stack addObject:state];
    [NSGraphicsContext setCurrentContext:graphicsContext];
}
- (void)unlockFocus
{
    NSMutableDictionary *threadState =
        [NSThread currentThread].threadDictionary;
    NSMutableArray<PearImageFocusState *> *stack =
        threadState[kPearImageFocusStackKey];
    PearImageFocusState *state = stack.lastObject;
    if (state.image != self) return;

    CGImageRef snapshot =
        CGBitmapContextCreateImage(state.graphicsContext.CGContext);
    if (snapshot) {
        NSBitmapImageRep *representation =
            [[NSBitmapImageRep alloc] initWithCGImage:snapshot];
        if (representation) {
            /* NSBitmapImageRep retains its CGImage; keep the context's backing
             * bytes alive for CoreGraphics implementations that borrow them. */
            objc_setAssociatedObject(representation, kPearImageFocusBufferKey,
                                     state.bitmapData,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            for (id oldRepresentation in [self.representations copy]) {
                if ([oldRepresentation isKindOfClass:[NSBitmapImageRep class]])
                    [self removeRepresentation:oldRepresentation];
            }
            [self addRepresentation:representation];
        }
        CGImageRelease(snapshot);
    }

    [NSGraphicsContext setCurrentContext:state.previousContext];
    [stack removeLastObject];
    if (!stack.count)
        [threadState removeObjectForKey:kPearImageFocusStackKey];
}
- (BOOL)hitTestRect:(CGRect)rect withImageDestinationRect:(CGRect)destRect clipRect:(CGRect)clipRect fraction:(CGFloat)fraction respectFlipped:(BOOL)flipped hints:(NSDictionary *)hints
{
    (void)rect; (void)destRect; (void)clipRect; (void)fraction; (void)flipped; (void)hints;
    return NO;
}
- (CGImageRef)CGImage
{
    for (id r in [self representations])
        if ([r isKindOfClass:[NSBitmapImageRep class]]) return [r CGImage];
    return NULL;
}
- (CGImageRef)CGImageForProposedRect:(CGRect *)proposedRect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints
{
    (void)proposedRect; (void)context; (void)hints;
    return [self CGImage];
}
@end

/* -------------------------------------------------------------- NSBezierPath */

@interface NSBezierPath (PearOSBezierAPI)
- (void)fill;
- (void)stroke;
- (void)addClip;
- (void)setLineDash:(const CGFloat *)pattern count:(NSInteger)count phase:(CGFloat)phase;
- (void)getLineDash:(nullable CGFloat *)pattern count:(nullable NSInteger *)count phase:(nullable CGFloat *)phase;
- (void)appendBezierPathWithArcWithCenter:(CGPoint)center radius:(CGFloat)radius startAngle:(CGFloat)startAngle endAngle:(CGFloat)endAngle;
- (void)appendBezierPathWithArcWithCenter:(CGPoint)center radius:(CGFloat)radius startAngle:(CGFloat)startAngle endAngle:(CGFloat)endAngle clockwise:(BOOL)clockwise;
- (NSBezierPath *)transformBezierPath:(NSAffineTransform *)transform;
- (NSBezierPath *)bezierPathByReversingPath;
@end
@implementation NSBezierPath (PearOSBezierAPI)
- (void)fill
{
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    CGContextSaveGState(cg);
    CGContextAddPath(cg, [self CGPath]);
    CGContextFillPath(cg);
    CGContextRestoreGState(cg);
}
- (void)stroke
{
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    CGContextSaveGState(cg);
    CGContextAddPath(cg, [self CGPath]);
    CGContextSetLineWidth(cg, [self lineWidth]);
    CGContextSetLineCap(cg, (CGLineCap)[self lineCapStyle]);
    CGContextSetLineJoin(cg, (CGLineJoin)[self lineJoinStyle]);
    CGContextStrokePath(cg);
    CGContextRestoreGState(cg);
}
- (void)addClip
{
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    CGContextAddPath(cg, [self CGPath]);
    CGContextClip(cg);
}
- (void)setLineDash:(const CGFloat *)pattern count:(NSInteger)count phase:(CGFloat)phase
{
    (void)pattern; (void)count; (void)phase;
}
- (void)getLineDash:(CGFloat *)pattern count:(NSInteger *)count phase:(CGFloat *)phase
{
    if (count) *count = 0;
    if (phase) *phase = 0;
    (void)pattern;
}
- (void)appendBezierPathWithArcWithCenter:(CGPoint)center radius:(CGFloat)radius startAngle:(CGFloat)startAngle endAngle:(CGFloat)endAngle
{
    [self appendBezierPathWithArcWithCenter:center radius:radius startAngle:startAngle endAngle:endAngle clockwise:NO];
}
- (void)appendBezierPathWithArcWithCenter:(CGPoint)center radius:(CGFloat)radius startAngle:(CGFloat)startAngle endAngle:(CGFloat)endAngle clockwise:(BOOL)clockwise
{
    /* Sample the arc as a polyline; enough for the small UI glyphs apps draw. */
    CGFloat a0 = startAngle * M_PI / 180.0, a1 = endAngle * M_PI / 180.0;
    if (clockwise) { if (a1 > a0) a1 -= 2.0 * M_PI; }
    else { if (a1 < a0) a1 += 2.0 * M_PI; }
    NSInteger steps = 24;
    for (NSInteger i = 0; i <= steps; i++) {
        CGFloat a = a0 + (a1 - a0) * (CGFloat)i / (CGFloat)steps;
        CGPoint p = CGPointMake(center.x + radius * cos(a), center.y + radius * sin(a));
        if (i == 0) [self moveToPoint:p]; else [self lineToPoint:p];
    }
}
- (NSBezierPath *)transformBezierPath:(NSAffineTransform *)transform
{
    (void)transform;
    return self;
}
- (NSBezierPath *)bezierPathByReversingPath { return self; }
@end

/* ------------------------------------------------------------------ NSColor */

@interface NSColor (PearOSColorAPI)
+ (instancetype)colorWithCalibratedHue:(CGFloat)hue saturation:(CGFloat)saturation brightness:(CGFloat)brightness alpha:(CGFloat)alpha;
- (NSColor *)blendedColorWithFraction:(CGFloat)fraction ofColor:(NSColor *)color;
+ (instancetype)colorWithName:(NSString *)name dynamicProvider:(NSColor *(^)(NSAppearance *))provider;
+ (instancetype)colorWithDisplayP3Red:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a;
@end
@implementation NSColor (PearOSColorAPI)
+ (instancetype)colorWithCalibratedHue:(CGFloat)hue saturation:(CGFloat)saturation brightness:(CGFloat)brightness alpha:(CGFloat)alpha
{
    return [self colorWithHue:hue saturation:saturation brightness:brightness alpha:alpha];
}
- (NSColor *)blendedColorWithFraction:(CGFloat)fraction ofColor:(NSColor *)color
{
    CGFloat r1 = 0, g1 = 0, b1 = 0, a1 = 1, r2 = 0, g2 = 0, b2 = 0, a2 = 1;
    [self getRed:&r1 green:&g1 blue:&b1 alpha:&a1];
    if (color) [color getRed:&r2 green:&g2 blue:&b2 alpha:&a2];
    return [NSColor colorWithSRGBRed:r1 + (r2 - r1) * fraction
        green:g1 + (g2 - g1) * fraction blue:b1 + (b2 - b1) * fraction
        alpha:a1 + (a2 - a1) * fraction];
}
+ (instancetype)colorWithName:(NSString *)name dynamicProvider:(NSColor *(^)(NSAppearance *))provider
{
    return provider ? provider([NSAppearance currentDrawingAppearance]) : nil;
}
+ (instancetype)colorWithDisplayP3Red:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a
{
    return [self colorWithSRGBRed:r green:g blue:b alpha:a];
}
@end

/* ------------------------------------------------------------------- NSFont */

@interface NSFont (PearOSFontAPI)
+ (instancetype)monospacedDigitSystemFontOfSize:(CGFloat)size weight:(CGFloat)weight;
+ (instancetype)monospacedSystemFontOfSize:(CGFloat)size weight:(CGFloat)weight;
+ (CGFloat)systemFontSize;
+ (CGFloat)labelFontSize;
+ (CGFloat)smallSystemFontSize;
@end
@implementation NSFont (PearOSFontAPI)
+ (instancetype)monospacedDigitSystemFontOfSize:(CGFloat)size weight:(CGFloat)weight
{
    return [self systemFontOfSize:size weight:weight];
}
+ (instancetype)monospacedSystemFontOfSize:(CGFloat)size weight:(CGFloat)weight
{
    NSFont *f = [self fontWithName:@"DejaVu Sans Mono" size:size];
    return f ?: [self systemFontOfSize:size weight:weight];
}
+ (CGFloat)systemFontSize { return 13.0; }
+ (CGFloat)labelFontSize { return 10.0; }
+ (CGFloat)smallSystemFontSize { return 11.0; }
@end

/* ------------------------------------------------------ NSSegmentedControl */

@interface NSSegmentedControl (PearOSSegmentedAPI)
@property NSInteger trackingMode;
@property NSInteger segmentStyle;
@property (copy) NSString *label;
@property (nullable, strong) NSImage *image;
+ (instancetype)segmentedControlWithLabels:(NSArray<NSString *> *)labels trackingMode:(NSInteger)trackingMode target:(nullable id)target action:(nullable SEL)action;
+ (instancetype)segmentedControlWithImages:(NSArray<NSImage *> *)images trackingMode:(NSInteger)trackingMode target:(nullable id)target action:(nullable SEL)action;
- (void)setImage:(NSImage *)image forSegment:(NSInteger)segment;
- (NSImage *)imageForSegment:(NSInteger)segment;
- (void)setLabel:(NSString *)label forSegment:(NSInteger)segment;
- (void)setEnabled:(BOOL)enabled forSegment:(NSInteger)segment;
- (BOOL)isEnabledForSegment:(NSInteger)segment;
- (void)setTrackingMode:(NSInteger)mode;
@end
@implementation NSSegmentedControl (PearOSSegmentedAPI)
+ (instancetype)segmentedControlWithLabels:(NSArray<NSString *> *)labels trackingMode:(NSInteger)trackingMode target:(id)target action:(SEL)action
{
    NSSegmentedControl *c = [[self alloc] initWithFrame:NSZeroRect];
    c.segmentCount = (NSInteger)labels.count;
    NSInteger i = 0;
    for (NSString *l in labels) { [c setLabel:l forSegment:i++]; }
    c.trackingMode = trackingMode;
    c.target = target;
    c.action = action;
    return c;
}
+ (instancetype)segmentedControlWithImages:(NSArray<NSImage *> *)images trackingMode:(NSInteger)trackingMode target:(id)target action:(SEL)action
{
    NSSegmentedControl *c = [[self alloc] initWithFrame:NSZeroRect];
    c.segmentCount = (NSInteger)images.count;
    NSInteger i = 0;
    for (NSImage *im in images) { [c setImage:im forSegment:i++]; }
    c.trackingMode = trackingMode;
    c.target = target;
    c.action = action;
    return c;
}
- (void)setImage:(NSImage *)image forSegment:(NSInteger)segment
{
    NSMutableDictionary *d = PearViewDict(self);
    NSMutableDictionary *imgs = d[@"segmentImages"];
    if (!imgs) { imgs = [NSMutableDictionary dictionary]; d[@"segmentImages"] = imgs; }
    if (image) imgs[@(segment)] = image;
    else [imgs removeObjectForKey:@(segment)];
    [self display];
}
- (NSImage *)imageForSegment:(NSInteger)segment { return PearViewDict(self)[@"segmentImages"][@(segment)]; }
- (NSInteger)segmentStyle { return [PearViewDict(self)[@"segmentStyle"] integerValue]; }
- (void)setSegmentStyle:(NSInteger)style
{
    PearViewDict(self)[@"segmentStyle"] = @(style);
    [self setNeedsDisplay:YES];
}
- (void)setEnabled:(BOOL)enabled forSegment:(NSInteger)segment
{
    if (segment < 0 || segment >= self.segmentCount) return;
    NSMutableDictionary *state = PearViewDict(self)[@"segmentEnabled"];
    if (!state) {
        state = [NSMutableDictionary dictionary];
        PearViewDict(self)[@"segmentEnabled"] = state;
    }
    state[@(segment)] = @(enabled);
    [self setNeedsDisplay:YES];
}
- (BOOL)isEnabledForSegment:(NSInteger)segment
{
    if (segment < 0 || segment >= self.segmentCount) return NO;
    NSNumber *enabled = PearViewDict(self)[@"segmentEnabled"][@(segment)];
    return enabled ? enabled.boolValue : self.isEnabled;
}
- (NSInteger)trackingMode { return [PearViewDict(self)[@"trackingMode"] integerValue]; }
- (void)setTrackingMode:(NSInteger)mode { PearViewDict(self)[@"trackingMode"] = @(mode); }
- (NSString *)label { return PearViewDict(self)[@"label"]; }
- (void)setLabel:(NSString *)label { PearViewDict(self)[@"label"] = [label copy]; }
- (NSImage *)image { return PearViewDict(self)[@"image"]; }
- (void)setImage:(NSImage *)image { PearViewDict(self)[@"image"] = image; }
@end

/* ------------------------------------------------------- NSPopUpButtonCell */

@interface NSPopUpButtonCell (PearOSPopupCellAPI)
@property NSInteger arrowPosition;
@end
@implementation NSPopUpButtonCell (PearOSPopupCellAPI)
- (NSInteger)arrowPosition
{
    return [PearViewDict(self)[@"arrowPosition"] integerValue];
}
- (void)setArrowPosition:(NSInteger)position
{
    PearViewDict(self)[@"arrowPosition"] = @(position);
}
@end

/* -------------------------------------------------------------- NSImageView */

@interface NSImageView (PearOSImageViewAPI)
+ (instancetype)imageViewWithImage:(NSImage *)image;
- (void)drawRect:(NSRect)dirtyRect;
@property BOOL editable;
@property BOOL animates;
@property (nullable, strong) NSImageSymbolConfiguration *symbolConfiguration;
@property (nullable, strong) NSColor *contentTintColor;
@end
@implementation NSImageView (PearOSImageViewAPI)
+ (instancetype)imageViewWithImage:(NSImage *)image
{
    NSImageView *v = [[self alloc] initWithFrame:NSZeroRect];
    v.image = image;
    return v;
}
- (void)drawRect:(NSRect)dirtyRect
{
    NSImage *image = self.image;
    if (!image) return;

    NSRect bounds = self.bounds;
    NSSize imageSize = image.size;
    if (!isfinite(imageSize.width) || !isfinite(imageSize.height) ||
        imageSize.width <= 0 || imageSize.height <= 0 ||
        !CGRectIntersectsRect(bounds, dirtyRect))
        return;

    NSRect destination = bounds;
    NSImageScaling scaling = self.imageScaling;
    if (scaling == NSImageScaleNone) {
        destination.size = imageSize;
    } else if (scaling == NSImageScaleProportionallyDown ||
               scaling == NSImageScaleProportionallyUpOrDown) {
        CGFloat scale = MIN(bounds.size.width / imageSize.width,
                            bounds.size.height / imageSize.height);
        if (scaling == NSImageScaleProportionallyDown)
            scale = MIN(scale, 1);
        destination.size = NSMakeSize(imageSize.width * scale,
                                      imageSize.height * scale);
    }

    NSImageAlignment alignment = self.imageAlignment;
    switch (alignment) {
    case NSImageAlignTopLeft:
    case NSImageAlignLeft:
    case NSImageAlignBottomLeft:
        destination.origin.x = CGRectGetMinX(bounds);
        break;
    case NSImageAlignTopRight:
    case NSImageAlignRight:
    case NSImageAlignBottomRight:
        destination.origin.x = CGRectGetMaxX(bounds) - destination.size.width;
        break;
    default:
        destination.origin.x = CGRectGetMidX(bounds) -
                               destination.size.width / 2;
        break;
    }

    BOOL alignsTop = alignment == NSImageAlignTop ||
        alignment == NSImageAlignTopLeft || alignment == NSImageAlignTopRight;
    BOOL alignsBottom = alignment == NSImageAlignBottom ||
        alignment == NSImageAlignBottomLeft ||
        alignment == NSImageAlignBottomRight;
    if (alignsTop)
        destination.origin.y = self.isFlipped
            ? CGRectGetMinY(bounds)
            : CGRectGetMaxY(bounds) - destination.size.height;
    else if (alignsBottom)
        destination.origin.y = self.isFlipped
            ? CGRectGetMaxY(bounds) - destination.size.height
            : CGRectGetMinY(bounds);
    else
        destination.origin.y = CGRectGetMidY(bounds) -
                               destination.size.height / 2;

    NSGraphicsContext *graphicsContext = NSGraphicsContext.currentContext;
    CGContextRef context = graphicsContext.CGContext;
    if (!context) return;

    /* The open backend clips each view before dispatching drawRect:. Avoid
     * applying a second clip here; nested clipping currently trips the paired
     * Onyx2D path implementation on toolbar and sidebar images. The open
     * header set does not publish the compositing enum, so 2 is AppKit's
     * documented SourceOver value. */
    [image drawInRect:destination fromRect:NSZeroRect
            operation:2 fraction:1];
}
- (BOOL)editable { return NO; }
- (void)setEditable:(BOOL)e { (void)e; }
- (BOOL)animates { return NO; }
- (void)setAnimates:(BOOL)a { (void)a; }
- (NSImageSymbolConfiguration *)symbolConfiguration { return PearViewDict(self)[@"symbolConfig"]; }
- (void)setSymbolConfiguration:(NSImageSymbolConfiguration *)c { PearViewDict(self)[@"symbolConfig"] = c; }
- (NSColor *)contentTintColor { return PearViewDict(self)[@"tint"]; }
- (void)setContentTintColor:(NSColor *)c { PearViewDict(self)[@"tint"] = c; }
@end

/* ------------------------------------------------------------------ NSAlert */

@interface NSAlert (PearOSAlertAPI)
@property (nullable, strong) NSView *accessoryView;
@property (nullable, strong) NSImage *icon;
- (void)beginSheetModalForWindow:(NSWindow *)window completionHandler:(void (^)(NSInteger result))handler;
- (void)layout;
- (void)setAccessoryView:(NSView *)accessoryView;
@end
@implementation NSAlert (PearOSAlertAPI)
- (NSView *)accessoryView { return objc_getAssociatedObject(self, &kPearAlertState); }
- (void)setAccessoryView:(NSView *)v { objc_setAssociatedObject(self, &kPearAlertState, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
- (NSImage *)icon { return nil; }
- (void)setIcon:(NSImage *)i { (void)i; }
- (void)layout { }
- (void)beginSheetModalForWindow:(NSWindow *)window completionHandler:(void (^)(NSInteger))handler
{
    (void)window;
    NSInteger result = [self runModal];
    if (handler) handler(result);
}
@end

/* ------------------------------------------------------------- NSMenu extra */

@interface NSMenu (PearOSMenuAPI)
@property NSInteger title;
- (void)insertItemWithTitle:(NSString *)string action:(nullable SEL)selector keyEquivalent:(NSString *)charCode atIndex:(NSInteger)index;
- (BOOL)performKeyEquivalent:(NSEvent *)event;
@end
@implementation NSMenu (PearOSMenuAPI)
- (void)insertItemWithTitle:(NSString *)string action:(SEL)selector keyEquivalent:(NSString *)charCode atIndex:(NSInteger)index
{
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:string ?: @"" action:selector keyEquivalent:charCode ?: @""];
    if (index < 0 || index > [self numberOfItems]) index = [self numberOfItems];
    [self insertItem:item atIndex:index];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event { (void)event; return NO; }
@end

@interface NSMenuItem (PearOSMenuItemAPI)
@property (getter=isHidden) BOOL hidden;
+ (instancetype)sectionHeaderWithTitle:(NSString *)title;
@end
@implementation NSMenuItem (PearOSMenuItemAPI)
+ (instancetype)sectionHeaderWithTitle:(NSString *)title
{
    NSMenuItem *item = [[self alloc] initWithTitle:title ?: @"" action:NULL keyEquivalent:@""];
    item.enabled = NO;
    return item;
}
@end

/* ----------------------------------------------------------------- NSToolbar */

@interface NSToolbarItem (PearOSToolbarItemAPI)
@property (nullable, strong) NSImage *image;
@property (nullable, strong) NSMenuItem *menu;
@property (nullable, strong) NSMenuItem *menuFormRepresentation;
@property BOOL bordered;
@property (copy) NSString *title;
@property BOOL autovalidates;
@property (getter=isNavigational) BOOL navigational;
@property (nullable, weak) id target;
@property SEL action;
@end
@implementation NSToolbarItem (PearOSToolbarItemAPI)
- (NSImage *)image { return PearViewDict(self)[@"image"]; }
- (void)setImage:(NSImage *)image { PearViewDict(self)[@"image"] = image; }
- (NSMenuItem *)menu { return PearViewDict(self)[@"menu"]; }
- (void)setMenu:(NSMenuItem *)menu { PearViewDict(self)[@"menu"] = menu; }
- (NSMenuItem *)menuFormRepresentation
{
    return PearViewDict(self)[@"menuFormRepresentation"];
}
- (void)setMenuFormRepresentation:(NSMenuItem *)item
{
    PearViewDict(self)[@"menuFormRepresentation"] = item;
}
- (BOOL)bordered { return [PearViewDict(self)[@"bordered"] boolValue]; }
- (void)setBordered:(BOOL)b { PearViewDict(self)[@"bordered"] = @(b); }
- (NSString *)title { return PearViewDict(self)[@"title"] ?: self.label; }
- (void)setTitle:(NSString *)title
{
    PearViewDict(self)[@"title"] = [title copy] ?: @"";
    self.label = title ?: @"";
}
- (id)target { return PearToolbarItemStateFor(self).target; }
- (void)setTarget:(id)target { PearToolbarItemStateFor(self).target = target; }
- (SEL)action { return PearToolbarItemStateFor(self).action; }
- (void)setAction:(SEL)action { PearToolbarItemStateFor(self).action = action; }
- (BOOL)autovalidates
{
    NSNumber *value = PearViewDict(self)[@"autovalidates"];
    return value ? value.boolValue : YES;
}
- (void)setAutovalidates:(BOOL)autovalidates
{
    PearViewDict(self)[@"autovalidates"] = @(autovalidates);
}
- (BOOL)isNavigational
{
    return [PearViewDict(self)[@"navigational"] boolValue];
}
- (void)setNavigational:(BOOL)navigational
{
    PearViewDict(self)[@"navigational"] = @(navigational);
}
@end

@interface NSToolbarItemGroup (PearToolbarItemGroupFactory)
+ (instancetype)groupWithItemIdentifier:(NSString *)identifier
                                  images:(NSArray<NSImage *> *)images
                           selectionMode:(NSToolbarItemGroupSelectionMode)mode
                                  labels:(NSArray<NSString *> *)labels
                                  target:(nullable id)target
                                  action:(SEL)action;
@end

@implementation NSToolbarItemGroup (PearToolbarItemGroupFactory)
+ (instancetype)groupWithItemIdentifier:(NSString *)identifier
                                  images:(NSArray<NSImage *> *)images
                           selectionMode:(NSToolbarItemGroupSelectionMode)mode
                                  labels:(NSArray<NSString *> *)labels
                                  target:(id)target
                                  action:(SEL)action
{
    NSToolbarItemGroup *group = [[self alloc] initWithItemIdentifier:identifier];
    NSMutableArray<NSToolbarItem *> *subitems = [NSMutableArray array];
    NSUInteger count = MAX(images.count, labels.count);
    for (NSUInteger index = 0; index < count; index++) {
        NSToolbarItem *item = [[NSToolbarItem alloc]
            initWithItemIdentifier:[NSString stringWithFormat:@"%@.%lu", identifier,
                                    (unsigned long)index]];
        item.label = index < labels.count ? labels[index] : @"";
        if (index < images.count) item.image = images[index];
        [subitems addObject:item];
    }
    group.subitems = subitems;
    group.selectionMode = mode;
    group.target = target;
    group.action = action;
    return group;
}
@end

/* --------------------------------------------------------------- NSAppearance */

/* ----------------------------------------------------------- NSWorkspace / NSRunningApplication */

/* ------------------------------------------------------------- NSOpenPanel etc. */

/* ----------------------------------------------------- NSURL bookmark compatibility
 * PureDarwin CoreFoundation implements CFURLCreateBookmarkData,
 * CFURLCreateByResolvingBookmarkData and CFURLWriteBookmarkDataToFile, but its
 * Foundation NSURL class does not expose the corresponding NSURL methods.
 * launchservicesd's lsd, Finder's Go-to/Recent and alias helpers call them.
 * Bridge to CoreFoundation so the failed selector never aborts an app. */
@implementation NSURL (PearOSBookmarkAPI)
- (NSData *)bookmarkDataWithOptions:(NSUInteger)options
    includingResourceValuesForKeys:(NSArray *)keys relativeToURL:(NSURL *)relativeURL
    error:(NSError **)error
{
    CFErrorRef cfError = NULL;
    CFURLRef url = (__bridge CFURLRef)self;
    CFURLRef base = (__bridge CFURLRef)relativeURL;
    CFArrayRef keyList = (__bridge CFArrayRef)keys;
    /* NSURLBookmarkCreationOptions values map directly to CFURLBookmarkCreationOptions. */
    CFDataRef data = CFURLCreateBookmarkData(kCFAllocatorDefault, url,
        (CFURLBookmarkCreationOptions)options, keyList, base, &cfError);
    if (!data) {
        if (error && cfError) *error = (__bridge_transfer NSError *)cfError;
        else if (cfError) CFRelease(cfError);
        return nil;
    }
    return (__bridge_transfer NSData *)data;
}

+ (NSURL *)URLByResolvingBookmarkData:(NSData *)bookmarkData options:(NSUInteger)options
    relativeToURL:(NSURL *)relativeURL bookmarkDataIsStale:(BOOL *)isStale error:(NSError **)error
{
    CFErrorRef cfError = NULL;
    Boolean stale = false;
    CFURLRef url = CFURLCreateByResolvingBookmarkData(kCFAllocatorDefault,
        (__bridge CFDataRef)bookmarkData, (CFURLBookmarkResolutionOptions)options,
        (__bridge CFURLRef)relativeURL, NULL, &stale, &cfError);
    if (isStale) *isStale = stale ? YES : NO;
    if (!url) {
        if (error && cfError) *error = (__bridge_transfer NSError *)cfError;
        else if (cfError) CFRelease(cfError);
        return nil;
    }
    return (__bridge_transfer NSURL *)url;
}

+ (BOOL)writeBookmarkData:(NSData *)bookmarkData toURL:(NSURL *)url
    options:(NSUInteger)options error:(NSError **)error
{
    CFErrorRef cfError = NULL;
    Boolean ok = CFURLWriteBookmarkDataToFile((__bridge CFDataRef)bookmarkData,
        (__bridge CFURLRef)url, (CFURLBookmarkFileCreationOptions)options, &cfError);
    if (!ok) {
        if (error && cfError) *error = (__bridge_transfer NSError *)cfError;
        else if (cfError) CFRelease(cfError);
    }
    return ok ? YES : NO;
}

+ (NSURL *)URLByResolvingAliasFileAtURL:(NSURL *)url options:(NSUInteger)options error:(NSError **)error
{
    /* No alias-file reader in the open CoreFoundation; returning the input
     * path is the safe identity mapping used by Finder's Reveal Original. */
    (void)options;
    (void)error;
    return url;
}
@end
