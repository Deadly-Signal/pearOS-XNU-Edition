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
#import <AppKit/NSGraphics.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSTableView.h>
#import <AppKit/NSTableColumn.h>
#import <AppKit/NSImageSymbolConfiguration.h>
#import <AppKit/NSAppearance.h>
#import <AppKit/NSBitmapImageRep.h>
#import <AppKit/NSButtonCell.h>
#import <CoreGraphics/CGImageSource.h>
#import <AppKit/NSImageView.h>
#import <AppKit/NSSearchField.h>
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
#import "bvg.h"
#import "car.h"

#include "OpenBackend.h"

/* External helpers defined by the patched open backend. */
extern void OpenWindowOrderFront(NSWindow *w);
extern void OpenWindowOrderOut(NSWindow *w);
extern void OpenWindowDisplay(NSWindow *w);
extern NSWindow *OpenKeyWindow(void);
extern NSWindow *OpenMainWindow(void);
extern void OpenWindowMakeKey(NSWindow *w);
extern BOOL OpenWindowIsOrdered(NSWindow *w);
extern void OpenWindowSetShadow(NSWindow *w, BOOL on);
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
@property (getter=hasShadow, setter=setHasShadow:) BOOL shadow;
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

- (BOOL)hasShadow
{
    NSNumber *value = PearWindowDict(self)[@"hasShadow"];
    return value ? value.boolValue : YES;
}
- (void)setHasShadow:(BOOL)on
{
    PearWindowDict(self)[@"hasShadow"] = @(on);
    OpenWindowSetShadow(self, on);
}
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
- (void)setImage:(NSImage *)image
{
    PearViewDict(self)[@"image"] = image;
    /* Keep cell clients in sync and coalesce asynchronous image updates
     * instead of repainting the whole window once per button. */
    id cell = [self cell];
    if ([cell respondsToSelector:@selector(setImage:)]) [cell setImage:image];
    [self setNeedsDisplay:YES];
}
- (NSInteger)imagePosition { return [PearViewDict(self)[@"imagePosition"] integerValue]; }
- (void)setImagePosition:(NSInteger)p
{
    PearViewDict(self)[@"imagePosition"] = @(p);
    id cell = [self cell];
    if ([cell respondsToSelector:@selector(setImagePosition:)]) [cell setImagePosition:p];
    [self display];
}
- (NSInteger)imageScaling { return [PearViewDict(self)[@"imageScaling"] integerValue]; }
- (void)setImageScaling:(NSInteger)s { PearViewDict(self)[@"imageScaling"] = @(s); }
- (BOOL)isBordered { NSNumber *v = PearViewDict(self)[@"bordered"]; return v ? v.boolValue : YES; }
- (void)setBordered:(BOOL)b
{
    PearViewDict(self)[@"bordered"] = @(b);
    id cell = [self cell];
    if ([cell respondsToSelector:@selector(setBordered:)]) [cell setBordered:b];
    [self display];
}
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

/* The hosted NSCell implements flags only. Provide the SDK's shared storage
 * here so image buttons inherit real accessors without forwarding a missing
 * super method back through the receiver's own Objective-C signature. */
static char kPearCellImageKey;
static char kPearCellLineBreakKey;
@interface NSCell (PearOSCellContent)
- (nullable NSImage *)image;
- (void)setImage:(nullable NSImage *)image;
- (NSUInteger)lineBreakMode;
- (void)setLineBreakMode:(NSUInteger)mode;
@end
@implementation NSCell (PearOSCellContent)
- (NSImage *)image
{
    return objc_getAssociatedObject(self, &kPearCellImageKey);
}
- (void)setImage:(NSImage *)image
{
    objc_setAssociatedObject(self, &kPearCellImageKey, image,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (NSUInteger)lineBreakMode
{
    return [objc_getAssociatedObject(self, &kPearCellLineBreakKey) unsignedIntegerValue];
}
- (void)setLineBreakMode:(NSUInteger)mode
{
    objc_setAssociatedObject(self, &kPearCellLineBreakKey, @(mode),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
@end

/* ------------------------------------------------------------- NSTextField */

/*
 * A search field retains its editor while it is active. The field remains the
 * backend's first responder, but NSTextView owns the editable string and
 * selection, allowing the same text operations as other AppKit text views.
 */
static char kPearFieldEditor;
static char kPearFieldScroll;
static char kPearFieldAnchor;

@interface NSTextView (PearFieldEditing)
- (void)selectAll:(id)sender;
@end

static NSTextView *PearFieldEditor(NSTextField *field)
{
    NSTextView *editor = objc_getAssociatedObject(field, &kPearFieldEditor);
    NSString *value = [field stringValue] ?: @"";
    if (!editor) {
        editor = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 100, 20)];
        [editor setFieldEditor:YES];
        [editor setString:value];
        objc_setAssociatedObject(field, &kPearFieldEditor, editor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (![[editor string] isEqualToString:value]) {
        [editor setString:value];
    }
    return editor;
}

static NSDictionary *PearFieldTextAttributes(void)
{
    return @{ NSFontAttributeName: [NSFont systemFontOfSize:13] };
}

static CGFloat PearFieldPrefixWidth(NSString *text, NSUInteger index)
{
    index = MIN(index, text.length);
    return [[text substringToIndex:index] sizeWithAttributes:PearFieldTextAttributes()].width;
}

static CGFloat PearFieldScrollOffset(NSTextField *field, CGFloat width)
{
    NSTextView *editor = PearFieldEditor(field);
    NSString *text = [editor string] ?: @"";
    NSRange selection = [editor selectedRange];
    CGFloat caret = PearFieldPrefixWidth(text, NSMaxRange(selection));
    CGFloat scroll = [objc_getAssociatedObject(field, &kPearFieldScroll) doubleValue];
    CGFloat maxScroll = MAX(0, PearFieldPrefixWidth(text, text.length) - MAX(0, width - 2));
    scroll = MIN(MAX(0, scroll), maxScroll);
    if (caret < scroll) scroll = caret;
    if (caret > scroll + MAX(0, width - 2)) scroll = caret - MAX(0, width - 2);
    objc_setAssociatedObject(field, &kPearFieldScroll, @(scroll), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return scroll;
}

static NSUInteger PearFieldIndexAtPoint(NSTextField *field, CGPoint point)
{
    NSString *text = [PearFieldEditor(field) string] ?: @"";
    CGRect bounds = [field bounds];
    CGFloat width = MAX(0, bounds.size.width - 34);
    CGFloat target = point.x - bounds.origin.x - 27 + PearFieldScrollOffset(field, width);
    NSUInteger index = 0;
    while (index < text.length) {
        NSRange sequence = [text rangeOfComposedCharacterSequenceAtIndex:index];
        NSUInteger next = NSMaxRange(sequence);
        CGFloat left = PearFieldPrefixWidth(text, index);
        CGFloat right = PearFieldPrefixWidth(text, next);
        if (target < (left + right) / 2) return index;
        index = next;
    }
    return index;
}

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
- (NSTextView *)currentEditor;
- (void)pearFieldMouseDown:(NSEvent *)event;
- (void)pearFieldMouseDragged:(NSEvent *)event;
- (void)pearFieldKeyDown:(NSEvent *)event;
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
/* A label's natural size must follow its content, not NSView's generic
 * fallback dimensions: accessory rows use it to place values correctly. */
- (void)sizeToFit
{
    NSString *value = self.stringValue ?: @"";
    NSSize measured = [value sizeWithAttributes:@{ NSFontAttributeName: self.font }];
    NSRect frame = self.frame;
    frame.size = NSMakeSize(ceil(measured.width) + 4, ceil(measured.height) + 4);
    self.frame = frame;
}
- (NSColor *)textColor { return PearViewDict(self)[@"textColor"] ?: [NSColor labelColor]; }
- (void)setTextColor:(NSColor *)c { PearViewDict(self)[@"textColor"] = c; [self display]; }
- (NSFont *)font { return PearViewDict(self)[@"font"] ?: [NSFont systemFontOfSize:13]; }
- (void)setFont:(NSFont *)font { PearViewDict(self)[@"font"] = font; [self display]; }
- (NSInteger)alignment { return [PearViewDict(self)[@"alignment"] integerValue]; }
- (void)setAlignment:(NSInteger)a { PearViewDict(self)[@"alignment"] = @(a); [self display]; }
/* The cell core does not store these; keep them beside alignment so
 * wrapping labels (Settings pane descriptions) can actually wrap. */
- (NSInteger)lineBreakMode { NSNumber *v = PearViewDict(self)[@"lineBreakMode"]; return v ? v.integerValue : ([self.textCell respondsToSelector:@selector(lineBreakMode)] ? [(id)self.textCell lineBreakMode] : 4); }
- (void)setLineBreakMode:(NSInteger)m { PearViewDict(self)[@"lineBreakMode"] = @(m); if ([self.textCell respondsToSelector:@selector(setLineBreakMode:)]) [(id)self.textCell setLineBreakMode:m]; [self display]; }
- (NSInteger)maximumNumberOfLines { NSNumber *v = PearViewDict(self)[@"maxLines"]; return v ? v.integerValue : ([self.textCell respondsToSelector:@selector(maximumNumberOfLines)] ? [(id)self.textCell maximumNumberOfLines] : 0); }
- (void)setMaximumNumberOfLines:(NSInteger)n { PearViewDict(self)[@"maxLines"] = @(n); if ([self.textCell respondsToSelector:@selector(setMaximumNumberOfLines:)]) [(id)self.textCell setMaximumNumberOfLines:n]; [self display]; }
- (NSString *)placeholderString { return PearViewDict(self)[@"placeholder"]; }
- (void)setPlaceholderString:(NSString *)s { PearViewDict(self)[@"placeholder"] = [s copy]; [self display]; }
- (NSString *)placeholderAttributedString { return nil; }
- (void)setPlaceholderAttributedString:(id)s { (void)s; }
- (BOOL)drawsBackground { NSNumber *v = PearViewDict(self)[@"drawsBackground"]; return v ? v.boolValue : NO; }
- (void)setDrawsBackground:(BOOL)b { PearViewDict(self)[@"drawsBackground"] = @(b); [self display]; }
- (id)delegate { return PearViewDict(self)[@"delegate"]; }
- (void)setDelegate:(id)d
{
    /* NSTextField delegates receive the control-editing notifications, not
     * just a stored pointer. Keep this bridge consistent with AppKit when
     * delegates are replaced or cleared. */
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    id old = PearViewDict(self)[@"delegate"];
    NSArray *names = @[@"NSControlTextDidBeginEditingNotification",
                       @"NSControlTextDidChangeNotification",
                       @"NSControlTextDidEndEditingNotification"];
    NSArray *selectors = @[@"controlTextDidBeginEditing:",
                           @"controlTextDidChange:",
                           @"controlTextDidEndEditing:"];
    for (NSUInteger i = 0; i < names.count; i++) {
        if (old) [center removeObserver:old name:names[i] object:self];
        SEL selector = NSSelectorFromString(selectors[i]);
        if ([d respondsToSelector:selector])
            [center addObserver:d selector:selector name:names[i] object:self];
    }
    PearViewDict(self)[@"delegate"] = d;
}
- (NSColor *)backgroundColor { return PearViewDict(self)[@"bg"] ?: [NSColor clearColor]; }
- (void)setBackgroundColor:(NSColor *)c { PearViewDict(self)[@"bg"] = c; [self display]; }
- (NSTextView *)currentEditor
{
    return [self isKindOfClass:[NSSearchField class]] &&
           [[self window] firstResponder] == self ? PearFieldEditor(self) : nil;
}
- (void)selectText:(id)sender
{
    (void)sender;
    if (![self isKindOfClass:[NSSearchField class]]) return;
    [[self window] makeFirstResponder:self];
    [PearFieldEditor(self) selectAll:self];
    [self setNeedsDisplay:YES];
}
- (void)pearFieldMouseDown:(NSEvent *)event
{
    [[self window] makeFirstResponder:self];
    NSTextView *editor = PearFieldEditor(self);
    NSUInteger index = PearFieldIndexAtPoint(self, [self convertPoint:[event locationInWindow] fromView:nil]);
    [editor setSelectedRange:NSMakeRange(index, 0)];
    objc_setAssociatedObject(self, &kPearFieldAnchor, @(index), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self setNeedsDisplay:YES];
}
- (void)pearFieldMouseDragged:(NSEvent *)event
{
    NSTextView *editor = PearFieldEditor(self);
    NSUInteger anchor = [objc_getAssociatedObject(self, &kPearFieldAnchor) unsignedIntegerValue];
    NSUInteger index = PearFieldIndexAtPoint(self, [self convertPoint:[event locationInWindow] fromView:nil]);
    [editor setSelectedRange:NSMakeRange(MIN(anchor, index), MAX(anchor, index) - MIN(anchor, index))];
    [self setNeedsDisplay:YES];
}
- (void)pearFieldKeyDown:(NSEvent *)event
{
    NSTextView *editor = PearFieldEditor(self);
    NSString *before = [[editor string] copy] ?: @"";
    if (([event modifierFlags] & NSEventModifierFlagCommand) && [event keyCode] == 0)
        [editor selectAll:self];
    else if (!([event modifierFlags] & (NSEventModifierFlagCommand | NSEventModifierFlagControl)))
        [editor keyDown:event];
    NSString *after = [editor string] ?: @"";
    if (![before isEqualToString:after]) {
        [self setStringValue:after];
        [[NSNotificationCenter defaultCenter] postNotificationName:@"NSControlTextDidChangeNotification" object:self];
    }
    [self setNeedsDisplay:YES];
}
- (void)setCellSizeForBounds:(CGRect)bounds { (void)bounds; }
- (CGSize)cellSizeForBounds:(CGRect)bounds { return CGSizeMake(bounds.size.width, bounds.size.height > 0 ? bounds.size.height : 22); }
@end

/* Search fields draw the rounded capsule and the leading magnifier glyph in
 * the shared drawing provider, so Finder's collapsed toolbar item and
 * Activity Monitor's search field match the pearOS reference in light/dark. */
extern BOOL PearThemeIsDark(void);
@interface NSImage (PearOSSearchFieldDrawing)
+ (nullable instancetype)imageWithSystemSymbolName:(NSString *)name
                         accessibilityDescription:(nullable NSString *)description;
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction;
@end
@interface NSSearchField (PearOSSearchFieldDrawing)
- (void)drawRect:(CGRect)dirty;
- (nullable NSString *)placeholderString;
@end
@implementation NSSearchField (PearOSSearchFieldDrawing)
- (void)drawRect:(CGRect)dirty
{
    (void)dirty;
    CGRect b = [self bounds];
    if (CGRectIsEmpty(b)) return;
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    BOOL dark = PearThemeIsDark();
    BOOL collapsed = b.size.width <= 44.0;
    /* A standalone search field (Settings' sidebar) carries the capsule
     * fill measured on the reference (~6% black over the sidebar tint);
     * toolbar search fields (Activity Monitor, Finder) stay bare, as
     * their hosts already decide that presentation. */
    BOOL inToolbar = NO;
    for (NSView *v = [self superview]; v; v = [v superview]) {
        if ([NSStringFromClass([v class]) rangeOfString:@"Toolbar"].location != NSNotFound) { inToolbar = YES; break; }
    }
    if (!collapsed && ([self isBezeled] || !inToolbar)) {
        CGFloat r = MIN(b.size.height / 2.0, 9.0);
        CGRect rr = CGRectInset(b, 1, 1);
        CGPathRef path = CGPathCreateWithRoundedRect(rr, r, r, NULL);
        if (dark) CGContextSetRGBFillColor(cg, 1, 1, 1, 0.08);
        else CGContextSetRGBFillColor(cg, 0, 0, 0, 0.06);
        CGContextAddPath(cg, path);
        CGContextFillPath(cg);
        CGPathRelease(path);
    }
    NSImage *glyph = [NSImage imageWithSystemSymbolName:@"magnifyingglass"
                                accessibilityDescription:@"Search"];
    CGFloat side = collapsed ? 16.0 : 14.0;
    CGFloat gx = collapsed ? b.origin.x + (b.size.width - side) / 2.0 : b.origin.x + 7.0;
    CGFloat gy = b.origin.y + (b.size.height - side) / 2.0;
    if (glyph) {
        CGContextSaveGState(cg);
        if (!dark) CGContextSetAlpha(cg, 0.55);
        [glyph drawInRect:NSMakeRect(gx, gy, side, side)
                 fromRect:CGRectZero operation:2 fraction:1];
        CGContextRestoreGState(cg);
    }
    if (collapsed) return;
    CGFloat ink = dark ? 1.0 : 0.0;
    CGFloat x = b.origin.x + 27.0;
    NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:13],
                             NSForegroundColorAttributeName:
                                 [NSColor colorWithCalibratedWhite:ink alpha:0.85] };
    NSString *text = [self stringValue];
    if (text.length) {
        CGSize ts = [text sizeWithAttributes:attrs];
        /* Keep the active editor's insertion point inside the clipped
         * viewport without painting over the magnifier or other controls. */
        CGRect viewport = CGRectMake(x, b.origin.y, MAX(0, CGRectGetMaxX(b) - x - 7), b.size.height);
        NSTextView *editor = [self currentEditor];
        CGFloat scroll = editor ? PearFieldScrollOffset(self, viewport.size.width)
                                : MAX(0, ts.width - MAX(0, viewport.size.width - 2));
        CGContextSaveGState(cg);
        CGContextClipToRect(cg, viewport);
        NSRange selection = editor ? [editor selectedRange] : NSMakeRange(0, 0);
        CGFloat start = PearFieldPrefixWidth(text, selection.location);
        CGFloat end = PearFieldPrefixWidth(text, NSMaxRange(selection));
        CGFloat textY = b.origin.y + (b.size.height - ts.height) / 2.0;
        if (selection.length) {
            CGContextSetRGBFillColor(cg, 0.3, 0.6, 1, 0.4);
            CGContextFillRect(cg, CGRectMake(x - scroll + start, textY, end - start, ts.height));
        }
        [text drawAtPoint:CGPointMake(x - scroll, b.origin.y + (b.size.height - ts.height) / 2.0)
           withAttributes:attrs];
        if (editor && !selection.length) {
            CGContextSetRGBFillColor(cg, 0.3, 0.6, 1, 1);
            CGContextFillRect(cg, CGRectMake(x - scroll + start, textY, 1.5, ts.height));
        }
        CGContextRestoreGState(cg);
    } else {
        NSString *ph = [self placeholderString];
        if (ph.length) {
            NSDictionary *pa = @{ NSFontAttributeName: [NSFont systemFontOfSize:13],
                                  NSForegroundColorAttributeName:
                                      [NSColor colorWithCalibratedWhite:ink alpha:0.36] };
            CGSize ps = [ph sizeWithAttributes:pa];
            [ph drawAtPoint:CGPointMake(x, b.origin.y + (b.size.height - ps.height) / 2.0)
             withAttributes:pa];
        }
        if ([self currentEditor]) {
            CGContextSetRGBFillColor(cg, 0.3, 0.6, 1, 1);
            CGContextFillRect(cg, CGRectMake(x, b.origin.y + 4, 1.5, MAX(0, b.size.height - 8)));
        }
    }
}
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

/* Scroll-view content insets (macOS 10.10+ public API).  The decompiled
 * NSScrollView core does not implement them, but applications set them
 * through KVC. Unified toolbar chrome is reserved in the clip frame itself,
 * so scrolling can never expose document rows underneath that toolbar. */
extern BOOL PearThemeIsDark(void);
extern CGFloat PearToolbarHeightForWindow(NSWindow *window);

/* The generic missing-selector fallback treats setter arguments as objects.
 * These SDK properties are scalars (including the signed -1 default style);
 * keep them on the normal Objective-C dispatch path during table setup. */
@interface NSTableView (PearOSTableConfiguration)
@property NSInteger rowSizeStyle;
@property BOOL floatsGroupRows;
@property BOOL usesAlternatingRowBackgroundColors;
@property BOOL allowsMultipleSelection;
@property NSUInteger columnAutoresizingStyle;
@end

@implementation NSTableView (PearOSTableConfiguration)
- (NSInteger)rowSizeStyle
{
    NSNumber *value = PearViewDict(self)[@"rowSizeStyle"];
    return value ? value.integerValue : 0; // Custom until a style is requested.
}
- (void)setRowSizeStyle:(NSInteger)value
{
    PearViewDict(self)[@"rowSizeStyle"] = @(value);
    [self setNeedsDisplay:YES];
}
- (BOOL)floatsGroupRows { return [PearViewDict(self)[@"floatsGroupRows"] boolValue]; }
- (void)setFloatsGroupRows:(BOOL)value
{
    PearViewDict(self)[@"floatsGroupRows"] = @(value);
    [self setNeedsDisplay:YES];
}
- (BOOL)usesAlternatingRowBackgroundColors
{
    return [PearViewDict(self)[@"alternatingRows"] boolValue];
}
- (void)setUsesAlternatingRowBackgroundColors:(BOOL)value
{
    PearViewDict(self)[@"alternatingRows"] = @(value);
    [self setNeedsDisplay:YES];
}
- (BOOL)allowsMultipleSelection { return [PearViewDict(self)[@"multipleSelection"] boolValue]; }
- (void)setAllowsMultipleSelection:(BOOL)value { PearViewDict(self)[@"multipleSelection"] = @(value); }
- (NSUInteger)columnAutoresizingStyle
{
    return [PearViewDict(self)[@"columnAutoresizingStyle"] unsignedIntegerValue];
}
- (void)setColumnAutoresizingStyle:(NSUInteger)value
{
    PearViewDict(self)[@"columnAutoresizingStyle"] = @(value);
}
@end

@interface NSScrollView (PearOSScrollInsetsAPI)
@property BOOL autohidesScrollers;
@property BOOL automaticallyAdjustsContentInsets;
@property NSEdgeInsets contentInsets;
@property NSEdgeInsets scrollerInsets;
- (void)_pearApplyContentInsetsToDocument;
@end
/* Table headers use the same logical offset as the overlay scrollbar. */
CGFloat PearTableScrollOffset(NSView *table)
{
    NSView *scroll = table.superview.superview;
    if (![scroll isKindOfClass:[NSScrollView class]] ||
        [(NSScrollView *)scroll documentView] != table) return 0;
    return [PearViewDict(scroll)[@"scrollOffset"] doubleValue];
}

@implementation NSScrollView (PearOSScrollInsetsAPI)
- (BOOL)autohidesScrollers { return [PearViewDict(self)[@"autohidesScrollers"] boolValue]; }
- (void)setAutohidesScrollers:(BOOL)value
{
    PearViewDict(self)[@"autohidesScrollers"] = @(value);
    [self setNeedsDisplay:YES];
}
- (BOOL)automaticallyAdjustsContentInsets
{
    NSNumber *v = PearViewDict(self)[@"automaticallyAdjustsContentInsets"];
    return v ? v.boolValue : YES;
}
- (void)setAutomaticallyAdjustsContentInsets:(BOOL)flag
{
    PearViewDict(self)[@"automaticallyAdjustsContentInsets"] = @(flag);
}
- (NSEdgeInsets)contentInsets
{
    NSValue *v = PearViewDict(self)[@"contentInsets"];
    NSEdgeInsets insets = NSEdgeInsetsMake(0, 0, 0, 0);
    if (v) [v getValue:&insets];
    return insets;
}
- (void)setContentInsets:(NSEdgeInsets)insets
{
    PearViewDict(self)[@"contentInsets"] =
        [NSValue valueWithBytes:&insets objCType:@encode(NSEdgeInsets)];
    [self _pearApplyContentInsetsToDocument];
    [self display];
}
- (NSEdgeInsets)scrollerInsets
{
    NSValue *v = PearViewDict(self)[@"scrollerInsets"];
    NSEdgeInsets insets = NSEdgeInsetsMake(0, 0, 0, 0);
    if (v) [v getValue:&insets];
    return insets;
}
- (void)setScrollerInsets:(NSEdgeInsets)insets
{
    PearViewDict(self)[@"scrollerInsets"] =
        [NSValue valueWithBytes:&insets objCType:@encode(NSEdgeInsets)];
    [self display];
}
/* Shift the clip view's bounds origin by the inset delta since the last
 * application, so the document content starts below the toolbar.  In a
 * flipped clip view (flipped document) the visible origin moves up (-y) to
 * push content down; in an unflipped clip view it moves down (+y).  A unified
 * toolbar window automatically contributes its 52 pt chrome height unless
 * the application opted out with automaticallyAdjustsContentInsets = NO
 * (Finder's browser and Activity Monitor set their own explicit top inset). */
- (void)_pearApplyContentInsetsToDocument
{
    NSView *clip = [self contentView];
    if (!clip) return;
    NSView *doc = [self documentView];
    NSEdgeInsets insets = [self contentInsets];
    /* _pearSyncClipFrame removes unified chrome from the viewport. Only an
     * explicit application inset remains to be represented in document space. */
    CGFloat wantTop = insets.top;
    CGFloat wantLeft = insets.left;
    NSMutableDictionary *state = PearViewDict(self);
    BOOL haveState = state[@"appliedInsetTop"] != nil;
    CGFloat prevTop = haveState ? [state[@"appliedInsetTop"] doubleValue] : 0.0;
    CGFloat prevLeft = haveState ? [state[@"appliedInsetLeft"] doubleValue] : 0.0;
    CGFloat prevDocH = haveState ? [state[@"appliedDocHeight"] doubleValue] : 0.0;
    CGFloat prevClipH = haveState ? [state[@"appliedClipHeight"] doubleValue] : 0.0;
    CGFloat prevOriginY = haveState ? [state[@"appliedOriginY"] doubleValue] : 0.0;
    CGFloat offset = haveState ? [state[@"scrollOffset"] doubleValue] : 0.0;
    CGRect b = clip.bounds;
    CGFloat clipH = b.size.height;
    CGFloat docH = doc ? CGRectGetHeight(doc.frame) : clipH;
    BOOL flipped = [clip isFlipped];
    if (haveState && fabs(b.origin.y - prevOriginY) > 0.5) {
        /* The application, or our own scroll handler, moved the clip since
         * the last inset application: recover the logical scroll offset
         * (distance from the top of the document) using the old metrics. */
        CGFloat oldBase = flipped ? -prevTop : (prevDocH - prevClipH + prevTop);
        offset = flipped ? (b.origin.y - oldBase) : (oldBase - b.origin.y);
        if (offset < 0) offset = 0;
    }
    if (!haveState) {
        prevDocH = docH;
        prevClipH = clipH;
        prevTop = 0;
        offset = 0;
    }
    /* Keep the document top at wantTop below the clip top at offset 0.  For
     * unflipped documents (tables) the clip bounds origin must also account
     * for the document height; for flipped documents (lists/grids) it stays
     * -wantTop plus the scroll offset. */
    CGFloat maxOffset = docH - clipH + wantTop;
    if (maxOffset < 0) maxOffset = 0;
    if (offset > maxOffset) offset = maxOffset;
    CGFloat base = flipped ? -wantTop : (docH - clipH + wantTop);
    CGFloat newOriginY = flipped ? (base + offset) : (base - offset);
    if (fabs(b.origin.y - newOriginY) > 0.01) b.origin.y = newOriginY;
    if (wantLeft != prevLeft) b.origin.x -= (wantLeft - prevLeft);
    if (!CGRectEqualToRect(clip.bounds, b)) {
        clip.bounds = b;
        [clip setNeedsDisplay:YES];
    }
    state[@"appliedInsetTop"] = @(wantTop);
    state[@"appliedInsetLeft"] = @(wantLeft);
    state[@"appliedDocHeight"] = @(docH);
    state[@"appliedClipHeight"] = @(clipH);
    state[@"appliedOriginY"] = @(newOriginY);
    state[@"scrollOffset"] = @(offset);
}
/* Mouse-wheel / trackpad scrolling for any scroll view (tables, lists,
 * WebViews, ...).  OpenText has its own handler for text views. */
- (void)_openScrollBy:(NSNumber *)dy
{
    NSView *clip = [self contentView];
    NSView *doc = [self documentView];
    if (!clip || !doc) return;
    [self _pearApplyContentInsetsToDocument];
    NSMutableDictionary *state = PearViewDict(self);
    /* Give each discrete wheel step ten points of travel. */
    CGFloat delta = [dy doubleValue] * 10.0;
    [self _pearSetVerticalOffset:[state[@"scrollOffset"] doubleValue] - delta];
}
- (void)_pearSetVerticalOffset:(CGFloat)offset
{
    NSView *clip = self.contentView;
    NSView *doc = self.documentView;
    CGFloat top = self.contentInsets.top;
    CGFloat clipH = clip.bounds.size.height, docH = doc.frame.size.height;
    CGFloat maxOffset = MAX(0, docH - clipH + top);
    NSMutableDictionary *state = PearViewDict(self);
    if (offset < 0) offset = 0;
    if (offset > maxOffset) offset = maxOffset;
    BOOL flipped = [clip isFlipped];
    /* Opt-in diagnostics separate missing events from clamped scroll geometry. */
    if (getenv("PEAROS_DEBUG_SCROLL")) {
        NSLog(@"appkit-scroll: view=%@ document=%@ delta=%.3f docHeight=%.3f clipHeight=%.3f top=%.3f offset=%.3f max=%.3f flipped=%d",
              NSStringFromClass([self class]), NSStringFromClass([doc class]),
              [state[@"scrollOffset"] doubleValue] - offset, docH, clipH, top, offset, maxOffset, flipped);
    }
    CGFloat base = flipped ? -top : (docH - clipH + top);
    CGFloat originY = flipped ? (base + offset) : (base - offset);
    CGRect b = clip.bounds;
    if (fabs(b.origin.y - originY) > 0.01) {
        b.origin.y = originY;
        clip.bounds = b;
        state[@"appliedOriginY"] = @(originY);
        state[@"scrollOffset"] = @(offset);
        [clip setNeedsDisplay:YES];
        [self setNeedsDisplay:YES];
    }
}
/* Keep the clip view filling the scroll view when the scroll view is resized
 * (the decompiled NSScrollView has no tiling).  A split-view pane is resized
 * from its controller's initial 436 pt height to the full window height; a
 * stale clip height leaves the document starting one 32 pt row too low and
 * the sidebar material's rows misaligned with the reference. */
- (void)_pearSyncClipFrame
{
    NSView *clip = [self contentView];
    if (!clip) return;
    CGRect b = [self bounds];
    CGFloat scrollerWidth = [self hasVerticalScroller] ? 15.0 : 0.0;
    CGRect cf = clip.frame;
    cf.origin = CGPointMake(0, 0);
    cf.size = CGSizeMake(MAX(0.0, b.size.width - scrollerWidth), b.size.height);
    CGFloat toolbarTop = [self automaticallyAdjustsContentInsets]
        ? PearToolbarHeightForWindow([self window]) : 0.0;
    if (toolbarTop > 0.0 && cf.size.height > toolbarTop)
        cf.size.height -= toolbarTop;
    NSView *doc = self.documentView;
    if (self.hasHorizontalScroller && doc) {
        /* A table's scrollable extent follows its columns, even when its
         * initial frame was sized to the old viewport. */
        if ([doc isKindOfClass:[NSTableView class]]) {
            CGFloat width = 0;
            for (NSTableColumn *column in [(NSTableView *)doc tableColumns])
                width += column.width;
            CGRect frame = doc.frame;
            frame.size.width = MAX(width, cf.size.width);
            if (!CGRectEqualToRect(frame, doc.frame)) doc.frame = frame;
        }
        if (doc.frame.size.width > cf.size.width && cf.size.width > 24 && cf.size.height > 15) {
            cf.origin.y = 15;
            cf.size.height -= 15;
        }
    }
    if (!CGRectEqualToRect(cf, clip.frame))
        clip.frame = cf;
    if (self.hasHorizontalScroller && doc) {
        CGRect bounds = clip.bounds;
        bounds.origin.x = MIN(bounds.origin.x, MAX(0, doc.frame.size.width - cf.size.width));
        if (!CGRectEqualToRect(bounds, clip.bounds)) clip.bounds = bounds;
    }
}
/* The gutter belongs to the scroll view, so dragging never selects a row. */
- (CGRect)_pearHorizontalThumb
{
    NSView *clip = self.contentView;
    CGFloat w = clip.frame.size.width, total = self.documentView.frame.size.width;
    if (!self.hasHorizontalScroller || clip.frame.origin.y <= 0 || total <= w)
        return CGRectZero;
    CGFloat length = MAX(24, w * w / total);
    CGFloat x = clip.bounds.origin.x * (w - length) / (total - w);
    return CGRectMake(x + 2, 3, length - 4, 10);
}
/* Drawing and tracking share the same gutter, including the space taken
 * by the horizontal scroller and the document's top inset. */
- (CGRect)_pearVerticalThumb
{
    NSView *clip = self.contentView;
    CGFloat height = clip.bounds.size.height - self.contentInsets.top;
    CGFloat total = self.documentView.frame.size.height;
    if (!self.hasVerticalScroller || height <= 4 || total - height <= 0.5)
        return CGRectZero;
    CGFloat length = MIN(height, MAX(24, height * height / total));
    CGFloat fraction = [PearViewDict(self)[@"scrollOffset"] doubleValue] / (total - height);
    CGFloat y = (1 - MIN(1, MAX(0, fraction))) * (height - length);
    return CGRectMake(self.bounds.size.width - 13, clip.frame.origin.y + y + 2, 10, length - 4);
}
- (void)mouseDown:(NSEvent *)event
{
    CGPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGRect vertical = [self _pearVerticalThumb];
    CGRect viewport = self.contentView.frame;
    if (!CGRectIsEmpty(vertical) && p.x >= CGRectGetMaxX(viewport) &&
        p.y >= viewport.origin.y && p.y < CGRectGetMaxY(viewport) - self.contentInsets.top) {
        CGFloat y = p.y - vertical.origin.y;
        PearViewDict(self)[@"verticalGrab"] = @(y >= 0 && y <= vertical.size.height
            ? y : vertical.size.height / 2);
        [self mouseDragged:event];
        return;
    }
    CGRect thumb = [self _pearHorizontalThumb];
    if (CGRectIsEmpty(thumb) || p.y >= self.contentView.frame.origin.y) {
        [super mouseDown:event];
        return;
    }
    CGFloat grab = CGRectContainsPoint(thumb, p) ? p.x - thumb.origin.x : thumb.size.width / 2;
    PearViewDict(self)[@"horizontalGrab"] = @(grab);
    [self mouseDragged:event];
}
- (void)mouseDragged:(NSEvent *)event
{
    NSNumber *verticalGrab = PearViewDict(self)[@"verticalGrab"];
    if (verticalGrab) {
        CGRect vertical = [self _pearVerticalThumb];
        CGFloat height = self.contentView.bounds.size.height - self.contentInsets.top;
        CGFloat travel = height - vertical.size.height - 4;
        if (CGRectIsEmpty(vertical) || travel <= 0) return;
        CGFloat y = [self convertPoint:event.locationInWindow fromView:nil].y
            - self.contentView.frame.origin.y - verticalGrab.doubleValue - 2;
        [self _pearSetVerticalOffset:(1 - y / travel) * (self.documentView.frame.size.height - height)];
        return;
    }
    NSNumber *grab = PearViewDict(self)[@"horizontalGrab"];
    if (!grab) { [super mouseDragged:event]; return; }
    CGRect thumb = [self _pearHorizontalThumb];
    CGRect bounds = self.contentView.bounds;
    CGFloat travel = bounds.size.width - thumb.size.width - 4;
    if (CGRectIsEmpty(thumb) || travel <= 0) return;
    CGFloat x = [self convertPoint:event.locationInWindow fromView:nil].x - grab.doubleValue - 2;
    bounds.origin.x = MIN(1, MAX(0, x / travel)) * (self.documentView.frame.size.width - bounds.size.width);
    self.contentView.bounds = bounds;
    [self setNeedsDisplay:YES];
}
- (void)mouseUp:(NSEvent *)event
{
    if (!PearViewDict(self)[@"horizontalGrab"] && !PearViewDict(self)[@"verticalGrab"]) {
        [super mouseUp:event];
        return;
    }
    [self mouseDragged:event];
    [PearViewDict(self) removeObjectForKey:@"verticalGrab"];
    [PearViewDict(self) removeObjectForKey:@"horizontalGrab"];
}
- (void)setFrame:(CGRect)frame
{
    [super setFrame:frame];
    [self _pearSyncClipFrame];
}
/* The decompiled setter only forwards to the clip view; applying insets
 * here covers applications that set contentInsets before the document. */
- (void)setDocumentView:(NSView *)documentView
{
    [[self contentView] setDocumentView:documentView];
    NSMutableDictionary *state = PearViewDict(self);
    [state removeObjectForKey:@"appliedInsetTop"];
    [state removeObjectForKey:@"appliedInsetLeft"];
    [state removeObjectForKey:@"appliedDocHeight"];
    [state removeObjectForKey:@"appliedClipHeight"];
    [state removeObjectForKey:@"appliedOriginY"];
    state[@"scrollOffset"] = @0;
    [self _pearApplyContentInsetsToDocument];
}
- (void)drawRect:(CGRect)dirty
{
    (void)dirty;
    [self _pearSyncClipFrame];
    CGRect horizontal = [self _pearHorizontalThumb];
    if (!CGRectIsEmpty(horizontal)) {
        CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
        if (cg) {
            CGFloat ink = PearThemeIsDark() ? 1 : 0;
            CGContextSetRGBFillColor(cg, ink, ink, ink, 0.48);
            CGPathRef path = CGPathCreateWithRoundedRect(horizontal, 5, 5, NULL);
            CGContextAddPath(cg, path);
            CGContextFillPath(cg);
            CGPathRelease(path);
        }
    }
    /* Apply automatic/explicit insets once the scroll view has a window
     * (unified-toolbar chrome height is only known then). */
    [self _pearApplyContentInsetsToDocument];
    CGRect thumb = [self _pearVerticalThumb];
    if (CGRectIsEmpty(thumb)) return;
    CGFloat thumbWidth = thumb.size.width;
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg) return;
    CGContextSaveGState(cg);
    CGFloat ink = PearThemeIsDark() ? 1.0 : 0.0;
    CGContextSetRGBFillColor(cg, ink, ink, ink, 0.48);
    CGPathRef path = CGPathCreateWithRoundedRect(thumb, thumbWidth / 2.0,
                                                thumbWidth / 2.0, NULL);
    CGContextAddPath(cg, path);
    CGContextFillPath(cg);
    CGPathRelease(path);
    CGContextRestoreGState(cg);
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

/* Select a bitmap large enough for this destination at the current CTM scale.
 * If no representation is large enough, use the largest one to avoid needless
 * upscaling of a lower-resolution raster. */
static NSBitmapImageRep *PearBitmapImageRepForDrawing(NSImage *image,
                                                       CGRect destination,
                                                       CGContextRef context)
{
    NSArray *representations = [image representations];
    if (!representations.count) return nil;

    CGAffineTransform transform = CGContextGetCTM(context);
    CGFloat scaleX = hypot(transform.a, transform.b);
    CGFloat scaleY = hypot(transform.c, transform.d);
    if (!isfinite(scaleX) || scaleX <= 0) scaleX = 1;
    if (!isfinite(scaleY) || scaleY <= 0) scaleY = 1;
    size_t requiredWidth = (size_t)ceil(fabs(destination.size.width) * scaleX);
    size_t requiredHeight = (size_t)ceil(fabs(destination.size.height) * scaleY);

    NSBitmapImageRep *best = nil;
    NSBitmapImageRep *largest = nil;
    uint64_t bestArea = UINT64_MAX;
    uint64_t largestArea = 0;
    for (id candidate in representations) {
        if (![candidate isKindOfClass:[NSBitmapImageRep class]]) continue;
        CGImageRef bitmap = [candidate CGImage];
        if (!bitmap) continue;

        size_t width = CGImageGetWidth(bitmap);
        size_t height = CGImageGetHeight(bitmap);
        uint64_t area = (uint64_t)width * (uint64_t)height;
        if (width >= requiredWidth && height >= requiredHeight) {
            if (area < bestArea) {
                best = candidate;
                bestArea = area;
            }
        } else if (area > largestArea) {
            largest = candidate;
            largestArea = area;
        }
    }
    return best ?: largest;
}

static CGBlendMode PearBlendModeForImageOperation(NSInteger operation)
{
    switch (operation) {
    case NSCompositeClear: return kCGBlendModeClear;
    case NSCompositeCopy: return kCGBlendModeCopy;
    case NSCompositeSourceIn: return kCGBlendModeSourceIn;
    case NSCompositeSourceOut: return kCGBlendModeSourceOut;
    case NSCompositeSourceAtop: return kCGBlendModeSourceAtop;
    case NSCompositeDestinationOver: return kCGBlendModeDestinationOver;
    case NSCompositeDestinationIn: return kCGBlendModeDestinationIn;
    case NSCompositeDestinationOut: return kCGBlendModeDestinationOut;
    case NSCompositeDestinationAtop: return kCGBlendModeDestinationAtop;
    case NSCompositeXOR: return kCGBlendModeXOR;
    case NSCompositePlusDarker: return kCGBlendModePlusDarker;
    case NSCompositePlusLighter: return kCGBlendModePlusLighter;
    case NSCompositeSourceOver:
    case NSCompositeHighlight:
    default:
        return kCGBlendModeNormal;
    }
}

/* CoreGlyphs is a normal system resource. Keep one read-only catalogue mapping
 * and use the shared CoreUI/BVG readers to rasterize its vector paths. This is
 * the public-symbol path used by AppKit clients when Apple's private CoreUI
 * framework is not present in the open Darwin image. */
static CarFile *PearCoreGlyphsCatalog(void)
{
    static CarFile *catalog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        catalog = car_open("/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/Assets.car");
    });
    return catalog;
}

static NSData *PearCoreGlyphData(NSString *name)
{
    static NSMutableDictionary<NSString *, NSData *> *cache;
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
        lock = [NSObject new];
    });

    @synchronized (lock) {
        NSData *data = cache[name];
        if (data) return data;

        CarFile *catalog = PearCoreGlyphsCatalog();
        const char *symbolName = name.UTF8String;
        if (!catalog || !symbolName) {
            static volatile int pearGlyphCatalogLog;
            if (pearGlyphCatalogLog < 8) {
                pearGlyphCatalogLog++;
                NSLog(@"pear-glyph: catalog=%p name=%@", catalog, name);
            }
            return nil;
        }

        uint8_t *bytes = NULL;
        size_t length = 0;
        if (car_symbols(catalog, &symbolName, 1, 4, &bytes, &length) == 1 &&
            bytes && length > 0) {
            data = [NSData dataWithBytes:bytes length:length];
            free(bytes);
        } else {
            /* The staged pearOS catalogue stores SVG XML renditions rather
             * than Apple BVG containers, so car_symbols finds nothing.
             * Read the nearest-weight "<name>.svg" rendition directly. */
            free(bytes);
            bytes = NULL;
            NSString *fileName = [name stringByAppendingString:@".svg"];
            int bestDistance = 99;
            int count = car_count(catalog);
            for (int i = 0; i < count; i++) {
                CarRendition rendition;
                if (car_rendition(catalog, i, &rendition) != 0 || !rendition.name)
                    continue;
                if (![fileName isEqualToString:[NSString stringWithUTF8String:rendition.name]])
                    continue;
                int weight = rendition.attr[26];
                if (weight < 0) continue;
                int distance = abs(weight - 4);
                if (distance >= bestDistance) continue;
                size_t renditionLength = 0;
                uint8_t *renditionBytes = car_data(&rendition, &renditionLength);
                if (!renditionBytes || renditionLength == 0) {
                    free(renditionBytes);
                    continue;
                }
                free(bytes);
                bytes = renditionBytes;
                length = renditionLength;
                bestDistance = distance;
                if (distance == 0) break;
            }
            if (!bytes || length == 0) return nil;
            data = [NSData dataWithBytes:bytes length:length];
            free(bytes);
        }
        if (data) cache[name] = data;
        else {
            static volatile int pearGlyphMissLog;
            if (pearGlyphMissLog < 12) {
                pearGlyphMissLog++;
                NSLog(@"pear-glyph-miss: %@ catalog=%p count=%d", name, catalog,
                      catalog ? car_count(catalog) : -1);
            }
        }
        return data;
    }
}

/* Not declared by the CoreGraphics headers in this build; without a
 * prototype the return value is truncated to int and paths dangle. */
CGPathRef CGPathCreateCopyByTransformingPath(CGPathRef path, const CGAffineTransform *transform);

static CGPathRef PearPathForGlyphLayer(const BvgGlyph *glyph,
                                       const BvgLayer *layer)
{
    /* CGPathRef aliases the Obj-C O2MutablePath class name, so ARC would
     * otherwise release these CFCreate paths at scope end on top of the
     * explicit CGPathRelease calls below. */
    __unsafe_unretained CGMutablePathRef path = CGPathCreateMutable();
    for (int i = layer->first; i < layer->first + layer->count; i++) {
        const BvgSeg *segment = &glyph->seg[i];
        switch (segment->op) {
        case 'M':
            CGPathMoveToPoint(path, NULL, segment->p[0], segment->p[1]);
            break;
        case 'L':
            CGPathAddLineToPoint(path, NULL, segment->p[0], segment->p[1]);
            break;
        case 'C':
            CGPathAddCurveToPoint(path, NULL,
                segment->p[0], segment->p[1], segment->p[2], segment->p[3],
                segment->p[4], segment->p[5]);
            break;
        case 'Z':
            CGPathCloseSubpath(path);
            break;
        default:
            break;
        }
    }
    return path;
}

/* The pearOS CoreGlyphs catalogue carries SF Symbol renditions as SVG XML
 * (one <g transform="matrix(...)"> holding <path d="..."> outlines), unlike
 * Apple's BVG containers. Parse those outlines directly: commands M/L/H/V/
 * C/S/Q/T/A/Z, absolute and relative, with implicit repeated groups. */
static BOOL PearSvgNumber(const char **cursor, double *value)
{
    const char *p = *cursor;
    while (*p == ' ' || *p == ',' || *p == '\n' || *p == '\t' || *p == '\r')
        p++;
    if (!*p) return NO;
    char *end = NULL;
    double number = strtod(p, &end);
    if (end == p) return NO;
    *value = number;
    *cursor = end;
    return YES;
}

static CGMutablePathRef PearSvgPath(const char *d)
{
    __unsafe_unretained CGMutablePathRef path = CGPathCreateMutable();
    const char *p = d;
    char command = 0;
    double currentX = 0, currentY = 0, startX = 0, startY = 0;
    double prevCubicX = 0, prevCubicY = 0, prevQuadX = 0, prevQuadY = 0;
    BOOL haveCubic = NO, haveQuad = NO;
    while (*p) {
        while (*p == ' ' || *p == ',' || *p == '\n' || *p == '\t' || *p == '\r')
            p++;
        if (!*p) break;
        if ((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z')) {
            command = *p++;
            if (command == 'Z' || command == 'z') {
                CGPathCloseSubpath(path);
                currentX = startX;
                currentY = startY;
                haveCubic = haveQuad = NO;
                continue;
            }
        }
        if (!command) break;
        BOOL relative = command >= 'a' && command <= 'z';
        char op = (char)(relative ? command - 'a' + 'A' : command);
        double v[7] = {0};
        int needed = (op == 'M' || op == 'L' || op == 'T') ? 2
            : (op == 'H' || op == 'V') ? 1
            : op == 'C' ? 6
            : (op == 'S' || op == 'Q') ? 4
            : op == 'A' ? 7 : 0;
        if (needed == 0) break;
        BOOL complete = YES;
        for (int i = 0; i < needed; i++)
            if (!PearSvgNumber(&p, &v[i])) { complete = NO; break; }
        if (!complete) break;
        double x0 = currentX, y0 = currentY;
        switch (op) {
        case 'M': {
            double x = relative ? x0 + v[0] : v[0];
            double y = relative ? y0 + v[1] : v[1];
            CGPathMoveToPoint(path, NULL, x, y);
            currentX = startX = x;
            currentY = startY = y;
            haveCubic = haveQuad = NO;
            command = relative ? 'l' : 'L';
            break;
        }
        case 'L': {
            double x = relative ? x0 + v[0] : v[0];
            double y = relative ? y0 + v[1] : v[1];
            CGPathAddLineToPoint(path, NULL, x, y);
            currentX = x;
            currentY = y;
            haveCubic = haveQuad = NO;
            break;
        }
        case 'H': {
            double x = relative ? x0 + v[0] : v[0];
            CGPathAddLineToPoint(path, NULL, x, currentY);
            currentX = x;
            haveCubic = haveQuad = NO;
            break;
        }
        case 'V': {
            double y = relative ? y0 + v[0] : v[0];
            CGPathAddLineToPoint(path, NULL, currentX, y);
            currentY = y;
            haveCubic = haveQuad = NO;
            break;
        }
        case 'C': {
            double c1x = relative ? x0 + v[0] : v[0];
            double c1y = relative ? y0 + v[1] : v[1];
            double c2x = relative ? x0 + v[2] : v[2];
            double c2y = relative ? y0 + v[3] : v[3];
            double x = relative ? x0 + v[4] : v[4];
            double y = relative ? y0 + v[5] : v[5];
            CGPathAddCurveToPoint(path, NULL, c1x, c1y, c2x, c2y, x, y);
            prevCubicX = c2x;
            prevCubicY = c2y;
            haveCubic = YES;
            haveQuad = NO;
            currentX = x;
            currentY = y;
            break;
        }
        case 'S': {
            double c1x = haveCubic ? 2 * x0 - prevCubicX : x0;
            double c1y = haveCubic ? 2 * y0 - prevCubicY : y0;
            double c2x = relative ? x0 + v[0] : v[0];
            double c2y = relative ? y0 + v[1] : v[1];
            double x = relative ? x0 + v[2] : v[2];
            double y = relative ? y0 + v[3] : v[3];
            CGPathAddCurveToPoint(path, NULL, c1x, c1y, c2x, c2y, x, y);
            prevCubicX = c2x;
            prevCubicY = c2y;
            haveCubic = YES;
            haveQuad = NO;
            currentX = x;
            currentY = y;
            break;
        }
        case 'Q': {
            double qx = relative ? x0 + v[0] : v[0];
            double qy = relative ? y0 + v[1] : v[1];
            double x = relative ? x0 + v[2] : v[2];
            double y = relative ? y0 + v[3] : v[3];
            CGPathAddQuadCurveToPoint(path, NULL, qx, qy, x, y);
            prevQuadX = qx;
            prevQuadY = qy;
            haveQuad = YES;
            haveCubic = NO;
            currentX = x;
            currentY = y;
            break;
        }
        case 'T': {
            double qx = haveQuad ? 2 * x0 - prevQuadX : x0;
            double qy = haveQuad ? 2 * y0 - prevQuadY : y0;
            double x = relative ? x0 + v[0] : v[0];
            double y = relative ? y0 + v[1] : v[1];
            CGPathAddQuadCurveToPoint(path, NULL, qx, qy, x, y);
            prevQuadX = qx;
            prevQuadY = qy;
            haveQuad = YES;
            haveCubic = NO;
            currentX = x;
            currentY = y;
            break;
        }
        case 'A': {
            /* SVG elliptical arc (endpoint-to-centre parameterization per
             * the SVG 1.1 implementation notes), converted to cubic Beziers.
             * rx/ry == 0 degrades to a straight line. */
            double rx = fabs(v[0]), ry = fabs(v[1]);
            double rotation = v[2] * M_PI / 180.0;
            BOOL largeArc = v[3] != 0;
            BOOL sweep = v[4] != 0;
            double x = relative ? x0 + v[5] : v[5];
            double y = relative ? y0 + v[6] : v[6];
            haveCubic = haveQuad = NO;
            currentX = x;
            currentY = y;
            if (rx <= 1e-9 || ry <= 1e-9 || (x == x0 && y == y0)) {
                CGPathAddLineToPoint(path, NULL, x, y);
                break;
            }
            double cosR = cos(rotation), sinR = sin(rotation);
            double dx = (x0 - x) / 2.0, dy = (y0 - y) / 2.0;
            double x1p = cosR * dx + sinR * dy;
            double y1p = -sinR * dx + cosR * dy;
            double rx2 = rx * rx, ry2 = ry * ry;
            double x1p2 = x1p * x1p, y1p2 = y1p * y1p;
            double lambda = x1p2 / rx2 + y1p2 / ry2;
            if (lambda > 1.0) {
                double s = sqrt(lambda);
                rx *= s; ry *= s;
                rx2 = rx * rx; ry2 = ry * ry;
            }
            double num = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2;
            double den = rx2 * y1p2 + ry2 * x1p2;
            if (den <= 0.0) {
                CGPathAddLineToPoint(path, NULL, x, y);
                break;
            }
            double coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(MAX(0.0, num / den));
            double cxp = coef * (rx * y1p / ry);
            double cyp = coef * -(ry * x1p / rx);
            double cx = cosR * cxp - sinR * cyp + (x0 + x) / 2.0;
            double cy = sinR * cxp + cosR * cyp + (y0 + y) / 2.0;
            double theta1 = atan2((y1p - cyp) / ry, (x1p - cxp) / rx);
            double theta2 = atan2((-y1p - cyp) / ry, (-x1p - cxp) / rx);
            double delta = theta2 - theta1;
            if (!sweep && delta > 0) delta -= 2 * M_PI;
            else if (sweep && delta < 0) delta += 2 * M_PI;
            int segments = (int)ceil(fabs(delta) / (M_PI / 2.0));
            if (segments < 1) segments = 1;
            double step = delta / segments;
            double t = 4.0 / 3.0 * tan(step / 4.0);
            double angle = theta1;
            for (int i = 0; i < segments; i++) {
                double a1 = angle, a2 = angle + step;
                double cos1 = cos(a1), sin1 = sin(a1);
                double cos2 = cos(a2), sin2 = sin(a2);
                /* Points and derivatives on the rotated, translated ellipse. */
                double p1x = cx + rx * cosR * cos1 - ry * sinR * sin1;
                double p1y = cy + rx * sinR * cos1 + ry * cosR * sin1;
                double p2x = cx + rx * cosR * cos2 - ry * sinR * sin2;
                double p2y = cy + rx * sinR * cos2 + ry * cosR * sin2;
                double d1x = -rx * cosR * sin1 - ry * sinR * cos1;
                double d1y = -rx * sinR * sin1 + ry * cosR * cos1;
                double d2x = -rx * cosR * sin2 - ry * sinR * cos2;
                double d2y = -rx * sinR * sin2 + ry * cosR * cos2;
                double c1x = p1x + t * d1x;
                double c1y = p1y + t * d1y;
                double c2x = p2x - t * d2x;
                double c2y = p2y - t * d2y;
                CGPathAddCurveToPoint(path, NULL, c1x, c1y, c2x, c2y, p2x, p2y);
                angle = a2;
            }
            break;
        }
        default:
            break;
        }
    }
    return path;
}

static BOOL PearDrawSvgGlyph(const char *xml, size_t length,
                             CGRect destination, CGContextRef context,
                             BOOL flipped, CGFloat alpha)
{
    /* Group transform: the symbols place every path under one matrix. */
    CGAffineTransform group = CGAffineTransformIdentity;
    const char *matrix = strstr(xml, "matrix(");
    if (matrix) {
        const char *p = matrix + 7;
        double values[6] = {1, 0, 0, 1, 0, 0};
        int count = 0;
        while (count < 6 && PearSvgNumber(&p, &values[count])) count++;
        if (count == 6)
            group = CGAffineTransformMake(values[0], values[1], values[2],
                                          values[3], values[4], values[5]);
    }

    /* Keep path + fill-rule pairs in a plain C array: CGPaths are CF objects,
     * and neither an NSMutableArray nor NSValue pointer round-trips safe here. */
    typedef struct {
        CGPathRef path;
        BOOL evenOdd;
    } PearSvgSubpath;
    PearSvgSubpath *svgPaths = NULL;
    size_t pathCount = 0, pathCapacity = 0;
    const char *cursor = xml;
    while ((cursor = strstr(cursor, "<path")) != NULL) {
        const char *tagEnd = strchr(cursor, '>');
        const char *nextTag = strstr(cursor + 5, "<path");
        /* Restrict attribute scans to the current <path ...> tag. */
        const char *limit = tagEnd ? tagEnd : (nextTag ? nextTag : cursor + strlen(cursor));
        const char *d = strstr(cursor, "d=\"");
        if (!d || d >= limit) { cursor += 5; continue; }
        d += 3;
        const char *end = strchr(d, '"');
        if (!end || end >= limit) break;
        size_t pathLength = (size_t)(end - d);
        char *text = strndup(d, pathLength);
        __unsafe_unretained CGMutablePathRef path = PearSvgPath(text);
        free(text);
        __unsafe_unretained CGPathRef transformed = CGPathCreateCopyByTransformingPath(path, &group);
        CGPathRelease(path);
        if (transformed) {
            /* SVG defaults to nonzero, but SF Symbol outlines are authored for
             * the even-odd rule (the counters are wound the same direction as
             * the outer outline, e.g. folder.fill's inner rounded rectangles).
             * Honour an explicit fill-rule attribute, otherwise fill even-odd.
             * Each <path> is filled on its own so overlapping sibling paths of
             * hierarchical symbols do not cancel each other. */
            const char *rule = strstr(cursor, "fill-rule=\"");
            BOOL evenOdd = YES;
            if (rule && rule < limit) {
                const char *value = rule + 11;
                if (strncmp(value, "nonzero", 7) == 0) evenOdd = NO;
            }
            if (pathCount == pathCapacity) {
                pathCapacity = pathCapacity ? pathCapacity * 2 : 8;
                svgPaths = realloc(svgPaths, pathCapacity * sizeof(PearSvgSubpath));
            }
            svgPaths[pathCount].path = transformed;
            svgPaths[pathCount].evenOdd = evenOdd;
            pathCount++;
        }
        cursor = end + 1;
    }
    if (!pathCount) { free(svgPaths); return NO; }

    __unsafe_unretained CGMutablePathRef combined = CGPathCreateMutable();
    for (size_t i = 0; i < pathCount; i++)
        CGPathAddPath(combined, NULL, svgPaths[i].path);
    CGRect bounds = CGPathGetBoundingBox(combined);
    CGPathRelease(combined);
    if (CGRectIsEmpty(bounds) || bounds.size.width <= 0 || bounds.size.height <= 0) {
        static volatile int pearSvgEmptyLog;
        if (pearSvgEmptyLog < 8) {
            pearSvgEmptyLog++;
            NSLog(@"pear-svg-empty: paths=%zu bounds=%.2f,%.2f %.2fx%.2f",
                  pathCount, bounds.origin.x, bounds.origin.y,
                  bounds.size.width, bounds.size.height);
        }
        for (size_t i = 0; i < pathCount; i++) CFRelease(svgPaths[i].path);
        free(svgPaths);
        return NO;
    }

    CGFloat margin = MIN(destination.size.width, destination.size.height) * 0.08;
    CGFloat availableWidth = MAX(1, destination.size.width - margin * 2);
    CGFloat availableHeight = MAX(1, destination.size.height - margin * 2);
    CGFloat scale = MIN(availableWidth / bounds.size.width,
                        availableHeight / bounds.size.height);
    CGFloat x = CGRectGetMidX(destination) - bounds.size.width * scale / 2 -
        bounds.origin.x * scale;
    /* SVG glyph coordinates grow downward. In a flipped context the
     * glyph's top (bounds.origin.y) anchors at the destination's top; in an
     * unflipped context the destination's top is its maxY. */
    CGFloat anchorY = flipped
        ? CGRectGetMinY(destination) + (destination.size.height - bounds.size.height * scale) / 2
        : CGRectGetMaxY(destination) - (destination.size.height - bounds.size.height * scale) / 2;
    CGFloat yScale = flipped ? scale : -scale;
    CGFloat y = flipped
        ? anchorY - bounds.origin.y * scale
        : anchorY + bounds.origin.y * scale;
    CGAffineTransform fit = CGAffineTransformMake(scale, 0, 0, yScale, x, y);

    {
        static volatile int pearSvgLog;
        if (pearSvgLog < 12) {
            pearSvgLog++;
            NSLog(@"pear-svg: dest=%.0f,%.0f %.0fx%.0f flipped=%d bounds=%.1f,%.1f %.1fx%.1f scale=%.3f y=%.1f",
                  destination.origin.x, destination.origin.y,
                  destination.size.width, destination.size.height,
                  flipped, bounds.origin.x, bounds.origin.y,
                  bounds.size.width, bounds.size.height, scale, y);
        }
    }

    CGContextSaveGState(context);
    CGContextSetAlpha(context, alpha);
    for (size_t i = 0; i < pathCount; i++) {
        __unsafe_unretained CGPathRef fitted = CGPathCreateCopyByTransformingPath(svgPaths[i].path, &fit);
        if (!fitted) continue;
        CGContextAddPath(context, fitted);
        CGPathRelease(fitted);
        if (svgPaths[i].evenOdd) CGContextEOFillPath(context);
        else CGContextFillPath(context);
    }
    CGContextRestoreGState(context);
    for (size_t i = 0; i < pathCount; i++) CFRelease(svgPaths[i].path);
    free(svgPaths);
    return YES;
}

static BOOL PearDrawCoreGlyph(NSString *name, CGRect destination,
                              CGContextRef context, BOOL flipped,
                              CGFloat alpha)
{
    NSData *data = PearCoreGlyphData(name);
    if (!data || !context || CGRectIsEmpty(destination)) return NO;

    /* SVG XML renditions from the pearOS catalogue take the SVG path. */
    const char *bytes = data.bytes;
    size_t offset = 0;
    while (offset < data.length &&
           (bytes[offset] == ' ' || bytes[offset] == '\n' ||
            bytes[offset] == '\t' || bytes[offset] == '\r'))
        offset++;
    if (offset < data.length && bytes[offset] == '<') {
        char *xml = strndup(bytes, data.length);
        BOOL drawn = xml && PearDrawSvgGlyph(xml, data.length, destination,
                                             context, flipped, alpha);
        free(xml);
        return drawn;
    }

    BvgGlyph glyph = {0};
    if (bvg_parse(data.bytes, data.length, &glyph) != 0) return NO;

    __unsafe_unretained CGMutablePathRef combined = CGPathCreateMutable();
    for (int i = 0; i < glyph.nlayer; i++) {
        __unsafe_unretained CGPathRef path = PearPathForGlyphLayer(&glyph, &glyph.layer[i]);
        CGPathAddPath(combined, NULL, path);
        CGPathRelease(path);
    }
    CGRect bounds = CGPathGetBoundingBox(combined);
    CGPathRelease(combined);
    if (CGRectIsEmpty(bounds) || bounds.size.width <= 0 || bounds.size.height <= 0) {
        bvg_free(&glyph);
        return NO;
    }

    CGFloat margin = MIN(destination.size.width, destination.size.height) * 0.08;
    CGFloat availableWidth = MAX(1, destination.size.width - margin * 2);
    CGFloat availableHeight = MAX(1, destination.size.height - margin * 2);
    CGFloat scale = MIN(availableWidth / bounds.size.width,
                        availableHeight / bounds.size.height);
    CGFloat x = CGRectGetMidX(destination) - bounds.size.width * scale / 2 -
        bounds.origin.x * scale;
    /* SVG glyph coordinates grow downward. In a flipped context the
     * glyph's top (bounds.origin.y) anchors at the destination's top; in an
     * unflipped context the destination's top is its maxY. */
    CGFloat anchorY = flipped
        ? CGRectGetMinY(destination) + (destination.size.height - bounds.size.height * scale) / 2
        : CGRectGetMaxY(destination) - (destination.size.height - bounds.size.height * scale) / 2;
    CGFloat yScale = flipped ? scale : -scale;
    CGFloat y = flipped
        ? anchorY - bounds.origin.y * scale
        : anchorY + bounds.origin.y * scale;
    CGAffineTransform transform = CGAffineTransformMake(scale, 0, 0, yScale, x, y);

    CGContextSaveGState(context);
    for (int i = 0; i < glyph.nlayer; i++) {
        const BvgLayer *layer = &glyph.layer[i];
        __unsafe_unretained CGPathRef source = PearPathForGlyphLayer(&glyph, layer);
        __unsafe_unretained CGPathRef path = CGPathCreateCopyByTransformingPath(source, &transform);
        CGPathRelease(source);
        if (!path) continue;

        CGContextSaveGState(context);
        CGContextSetAlpha(context, alpha * (CGFloat)layer->opacity);
        if (layer->knockout)
            CGContextSetBlendMode(context, kCGBlendModeClear);
        CGContextAddPath(context, path);
        CGContextFillPath(context);
        CGContextRestoreGState(context);
        CGPathRelease(path);
    }
    CGContextRestoreGState(context);
    bvg_free(&glyph);
    return YES;
}

static BOOL PearCurrentAppearanceIsDark(void)
{
    NSAppearanceName name = [NSAppearance currentDrawingAppearance].name;
    if (!name) name = [NSAppearance currentAppearance].name;
    return name && [name rangeOfString:@"Dark"].location != NSNotFound;
}

/* Draw the CoreTypes-style macOS blue folder in top-left normalised
 * coordinates (SVG-style y down) inside `rect`. Works in both flipped and
 * unflipped CG contexts and is shared by the SF Symbol fallback and
 * NSWorkspace's directory icon fallback. */
void PearDrawFolderIcon(CGContextRef context, CGRect rect, BOOL flipped, CGFloat alpha)
{
    if (!context || CGRectIsEmpty(rect)) return;
    CGFloat w = rect.size.width, h = rect.size.height;
    CGContextSaveGState(context);
    CGContextSetAlpha(context, alpha);
    /* Map the unit square to the destination with y growing downward. */
    if (flipped) {
        CGContextTranslateCTM(context, CGRectGetMinX(rect), CGRectGetMinY(rect));
        CGContextScaleCTM(context, w, h);
    } else {
        CGContextTranslateCTM(context, CGRectGetMinX(rect), CGRectGetMaxY(rect));
        CGContextScaleCTM(context, w, -h);
    }

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    /* Back tab: darker blue at the bottom, lighter at the top. */
    CGFloat tabComponents[8] = {
        89.0 / 255.0, 160.0 / 255.0, 245.0 / 255.0, 1.0,
        67.0 / 255.0, 142.0 / 255.0, 231.0 / 255.0, 1.0
    };
    CGFloat tabLocations[2] = {0.0, 1.0};
    CGGradientRef tabGradient = space
        ? CGGradientCreateWithColorComponents(space, tabComponents, tabLocations, 2)
        : NULL;
    if (tabGradient) {
        CGPathRef tab = CGPathCreateWithRoundedRect(
            CGRectMake(0.07, 0.09, 0.44, 0.30), 0.07, 0.08, NULL);
        if (tab) {
            CGContextSaveGState(context);
            CGContextAddPath(context, tab);
            CGContextClip(context);
            CGContextDrawLinearGradient(context, tabGradient,
                CGPointMake(0, 0.09), CGPointMake(0, 0.39), 0);
            CGContextRestoreGState(context);
            CGPathRelease(tab);
        }
        CGContextSaveGState(context);
        CGPathRef back = CGPathCreateWithRoundedRect(
            CGRectMake(0.07, 0.20, 0.86, 0.66), 0.08, 0.09, NULL);
        if (back) {
            CGContextAddPath(context, back);
            CGContextClip(context);
            CGContextDrawLinearGradient(context, tabGradient,
                CGPointMake(0, 0.20), CGPointMake(0, 0.86), 0);
            CGPathRelease(back);
        }
        CGContextRestoreGState(context);
        CGGradientRelease(tabGradient);
    }

    /* Front panel: Big Sur blue, light at the top and deeper at the bottom. */
    CGFloat frontComponents[8] = {
        106.0 / 255.0, 180.0 / 255.0, 255.0 / 255.0, 1.0,
        51.0 / 255.0, 128.0 / 255.0, 235.0 / 255.0, 1.0
    };
    CGGradientRef frontGradient = space
        ? CGGradientCreateWithColorComponents(space, frontComponents, tabLocations, 2)
        : NULL;
    CGPathRef front = CGPathCreateWithRoundedRect(
        CGRectMake(0.04, 0.31, 0.92, 0.60), 0.09, 0.10, NULL);
    if (front && frontGradient) {
        CGContextSaveGState(context);
        /* Soft contact shadow under the front panel edge. */
        CGContextSetRGBFillColor(context, 20.0 / 255.0, 70.0 / 255.0, 160.0 / 255.0, 0.18);
        CGContextAddPath(context, front);
        CGContextFillPath(context);
        CGContextAddPath(context, front);
        CGContextClip(context);
        CGContextDrawLinearGradient(context, frontGradient,
            CGPointMake(0, 0.31), CGPointMake(0, 0.91), 0);
        /* Subtle top highlight. */
        CGContextSetRGBFillColor(context, 1, 1, 1, 0.10);
        CGContextFillRect(context, CGRectMake(0.04, 0.31, 0.92, 0.07));
        CGContextRestoreGState(context);
        /* Crisp edge. */
        CGContextSaveGState(context);
        CGContextAddPath(context, front);
        CGContextSetRGBStrokeColor(context, 40.0 / 255.0, 105.0 / 255.0, 205.0 / 255.0, 0.55);
        CGContextSetLineWidth(context, 0.012);
        CGContextStrokePath(context);
        CGContextRestoreGState(context);
    }
    if (front) CGPathRelease(front);
    if (frontGradient) CGGradientRelease(frontGradient);
    if (space) CGColorSpaceRelease(space);
    CGContextRestoreGState(context);
}

static void PearDrawFallbackIcon(NSString *name, CGRect rect,
                                 CGContextRef context, CGFloat alpha, BOOL flipped);

/* Workspace icons are full-color bitmap artwork rather than template glyphs. */
static NSImage *PearCreateWorkspaceIcon(NSString *name, CGFloat pointSize)
{
    if (pointSize <= 0) pointSize = 64;
    size_t pixels = (size_t)ceil(pointSize * 2);
    if (pixels < 16) pixels = 16;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return nil;
    CGContextRef bitmap = CGBitmapContextCreate(NULL, pixels, pixels, 8, 0,
        space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!bitmap) return nil;
    /* CGContextDrawImage expects the image in the context's own coordinate
     * system: the bitmap context is unflipped (y up), so pass flipped:NO or the
     * folder comes out upside-down (tab at the bottom) in Finder's icon grid. */
    PearDrawFallbackIcon(name, CGRectMake(0, 0, pixels, pixels), bitmap, 1, NO);
    CGImageRef cgImage = CGBitmapContextCreateImage(bitmap);
    CGContextRelease(bitmap);
    if (!cgImage) return nil;
    NSBitmapImageRep *representation = [[NSBitmapImageRep alloc] initWithCGImage:cgImage];
    CGImageRelease(cgImage);
    if (!representation) return nil;
    representation.size = NSMakeSize(pointSize, pointSize);
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(pointSize, pointSize)];
    [image addRepresentation:representation];
    return image;
}

NSImage *PearCreateFolderIcon(CGFloat pointSize)
{
    return PearCreateWorkspaceIcon(@"folder", pointSize);
}

NSImage *PearCreateDocumentIcon(NSString *style)
{
    return PearCreateWorkspaceIcon(style, 64);
}

static void PearDrawFallbackIcon(NSString *name, CGRect rect,
                                 CGContextRef context, CGFloat alpha,
                                 BOOL flipped)
{
    if (!context) return;
    if ([name hasPrefix:@"folder"]) {
        PearDrawFolderIcon(context, rect, flipped, alpha);
        return;
    }
    CGContextSaveGState(context);
    CGContextSetAlpha(context, alpha);
    BOOL dark = PearCurrentAppearanceIsDark();
    /* A missing catalogue rendition should keep its symbol family: otherwise
     * toolbar actions such as xmark.circle degrade into document pages. */
    BOOL infoSymbol = [name isEqualToString:@"info.circle"] ||
                      [name isEqualToString:@"info.circle.fill"];
    BOOL xmarkSymbol = [name isEqualToString:@"xmark.circle"] ||
                       [name isEqualToString:@"xmark.circle.fill"];
    BOOL ellipsisSymbol = [name isEqualToString:@"ellipsis.circle"] ||
                          [name isEqualToString:@"ellipsis.circle.fill"];
    if (infoSymbol || xmarkSymbol || ellipsisSymbol) {
        CGFloat side = MIN(rect.size.width, rect.size.height);
        CGFloat ink = dark ? 0.94 : 0.18;
        CGRect circle = CGRectInset(rect, side * 0.13, side * 0.13);
        CGContextSetRGBStrokeColor(context, ink, ink, ink, 0.9);
        CGContextSetRGBFillColor(context, ink, ink, ink, 0.9);
        CGContextSetLineWidth(context, MAX(1.25, side * 0.075));
        CGContextSetLineCap(context, kCGLineCapRound);
        CGContextStrokeEllipseInRect(context, circle);
        if (xmarkSymbol) {
            CGFloat pad = side * 0.34;
            CGContextMoveToPoint(context, CGRectGetMinX(rect) + pad,
                                 CGRectGetMinY(rect) + pad);
            CGContextAddLineToPoint(context, CGRectGetMaxX(rect) - pad,
                                    CGRectGetMaxY(rect) - pad);
            CGContextMoveToPoint(context, CGRectGetMaxX(rect) - pad,
                                 CGRectGetMinY(rect) + pad);
            CGContextAddLineToPoint(context, CGRectGetMinX(rect) + pad,
                                    CGRectGetMaxY(rect) - pad);
            CGContextStrokePath(context);
        } else if (infoSymbol) {
            CGFloat cx = CGRectGetMidX(rect);
            CGFloat radius = MAX(1.0, side * 0.045);
            CGFloat stemWidth = MAX(1.4, side * 0.09);
            CGContextFillEllipseInRect(context,
                CGRectMake(cx - radius, CGRectGetMinY(rect) + side * 0.29,
                           radius * 2, radius * 2));
            CGContextFillRect(context,
                CGRectMake(cx - stemWidth / 2, CGRectGetMinY(rect) + side * 0.43,
                           stemWidth, side * 0.29));
        } else {
            CGFloat radius = MAX(1.35, side * 0.055);
            CGFloat cy = CGRectGetMidY(rect);
            for (NSInteger index = -1; index <= 1; index++)
                CGContextFillEllipseInRect(context,
                    CGRectMake(CGRectGetMidX(rect) + index * side * 0.20 - radius,
                               cy - radius, radius * 2, radius * 2));
        }
        CGContextRestoreGState(context);
        return;
    }
    if (dark) CGContextSetRGBFillColor(context, 0.24, 0.25, 0.27, 1);
    else CGContextSetRGBFillColor(context, 0.98, 0.98, 0.99, 1);
    CGRect page = CGRectInset(rect, rect.size.width * 0.15,
                              rect.size.height * 0.10);
    /* Rounded page corner with a folded top-right corner. */
    CGFloat fold = MIN(page.size.width, page.size.height) * 0.18;
    /* Draw the page in top-left coordinates. The CG context may already be
     * flipped (y down); in an unflipped context reflect about the page so
     * the folded corner still appears at the visual top-right. */
    CGContextSaveGState(context);
    if (!flipped) {
        CGContextTranslateCTM(context, 0, CGRectGetMinY(page) + CGRectGetMaxY(page));
        CGContextScaleCTM(context, 1, -1);
    }
    __unsafe_unretained CGMutablePathRef pagePath = CGPathCreateMutable();
    CGPathMoveToPoint(pagePath, NULL, CGRectGetMinX(page), CGRectGetMinY(page));
    CGPathAddLineToPoint(pagePath, NULL, CGRectGetMaxX(page) - fold, CGRectGetMinY(page));
    CGPathAddLineToPoint(pagePath, NULL, CGRectGetMaxX(page), CGRectGetMinY(page) + fold);
    CGPathAddLineToPoint(pagePath, NULL, CGRectGetMaxX(page), CGRectGetMaxY(page));
    CGPathAddLineToPoint(pagePath, NULL, CGRectGetMinX(page), CGRectGetMaxY(page));
    CGPathCloseSubpath(pagePath);
    CGContextAddPath(context, pagePath);
    CGContextFillPath(context);
    CGPathRelease(pagePath);
    if (dark) CGContextSetRGBStrokeColor(context, 0.52, 0.54, 0.58, 0.9);
    else CGContextSetRGBStrokeColor(context, 0.72, 0.74, 0.78, 0.95);
    CGContextSetLineWidth(context, MAX(1, rect.size.width / 28));
    CGContextStrokeRect(context, page);
    if (dark) CGContextSetRGBStrokeColor(context, 0.62, 0.64, 0.68, 0.9);
    else CGContextSetRGBStrokeColor(context, 0.55, 0.58, 0.64, 0.9);
    BOOL textDocument = [name hasPrefix:@"doc.text"] ||
                        [name hasPrefix:@"doc.richtext"] ||
                        [name hasPrefix:@"doc.plaintext"] ||
                        [name hasPrefix:@"doc.append"];
    BOOL imageDocument = [name hasPrefix:@"doc.image"] ||
                         [name hasPrefix:@"doc.photo"];
    BOOL zippedDocument = [name hasPrefix:@"doc.zipper"] ||
                          [name hasPrefix:@"doc.zip"];
    if (imageDocument) {
        /* A small landscape makes image files recognizable without depending
         * on a particular extension or an optional IconServices provider. */
        CGFloat left = CGRectGetMinX(page) + page.size.width * 0.20;
        CGFloat right = CGRectGetMaxX(page) - page.size.width * 0.20;
        CGFloat top = CGRectGetMinY(page) + page.size.height * 0.38;
        CGFloat bottom = CGRectGetMinY(page) + page.size.height * 0.68;
        CGContextMoveToPoint(context, left, bottom);
        CGContextAddLineToPoint(context, left + page.size.width * 0.20, top + page.size.height * 0.09);
        CGContextAddLineToPoint(context, left + page.size.width * 0.36, top + page.size.height * 0.18);
        CGContextAddLineToPoint(context, left + page.size.width * 0.57, top);
        CGContextAddLineToPoint(context, right, bottom);
        CGContextStrokePath(context);
    } else if (zippedDocument) {
        CGFloat x = CGRectGetMidX(page);
        CGFloat top = CGRectGetMinY(page) + page.size.height * 0.36;
        CGFloat bottom = CGRectGetMinY(page) + page.size.height * 0.72;
        CGContextMoveToPoint(context, x, top);
        CGContextAddLineToPoint(context, x, bottom);
        for (NSInteger tooth = 0; tooth < 4; tooth++) {
            CGFloat y = top + tooth * page.size.height * 0.09;
            CGContextMoveToPoint(context, x - page.size.width * 0.06, y);
            CGContextAddLineToPoint(context, x + page.size.width * 0.06, y);
        }
        CGContextStrokePath(context);
    } else if ([name isEqualToString:@"doc.table"]) {
        CGRect grid = CGRectMake(CGRectGetMinX(page) + page.size.width * 0.2,
                                 CGRectGetMinY(page) + page.size.height * 0.38,
                                 page.size.width * 0.6, page.size.height * 0.32);
        CGContextStrokeRect(context, grid);
        CGContextMoveToPoint(context, CGRectGetMidX(grid), CGRectGetMinY(grid));
        CGContextAddLineToPoint(context, CGRectGetMidX(grid), CGRectGetMaxY(grid));
        CGContextMoveToPoint(context, CGRectGetMinX(grid), CGRectGetMidY(grid));
        CGContextAddLineToPoint(context, CGRectGetMaxX(grid), CGRectGetMidY(grid));
        CGContextStrokePath(context);
    } else {
        NSInteger lineCount = textDocument ? 3 : 2;
        for (NSInteger line = 0; line < lineCount; line++) {
            CGFloat position = 0.38 + line * (textDocument ? 0.13 : 0.15);
            CGContextMoveToPoint(context,
                CGRectGetMinX(page) + page.size.width * 0.2,
                CGRectGetMinY(page) + page.size.height * position);
            CGContextAddLineToPoint(context,
                CGRectGetMaxX(page) - page.size.width * 0.2,
                CGRectGetMinY(page) + page.size.height * position);
        }
        CGContextStrokePath(context);
    }
    CGContextRestoreGState(context);
    CGContextRestoreGState(context);
}

@interface PearSymbolImage : NSImage {
@public
    NSString *_symbolName;
    NSString *_symbolDescription;
    NSImageSymbolConfiguration *_configuration;
    CGSize _naturalSize;
    CGImageRef _symbolRaster;
    size_t _symbolRasterWidth;
}
@end

@implementation PearSymbolImage
- (instancetype)initWithSymbolName:(NSString *)name description:(NSString *)description configuration:(NSImageSymbolConfiguration *)configuration
{
    /* A configured symbol's size follows its point size (Settings tiles
     * draw the symbol into a bitmap of exactly this size); unconfigured
     * symbols keep the traditional 16 pt. */
    CGFloat symbolSide = 16;
    if (configuration && [configuration respondsToSelector:@selector(pointSize)]) {
        CGFloat pointSize = configuration.pointSize;
        if (pointSize > 0) symbolSide = pointSize;
    }
    self = [super initWithSize:NSMakeSize(symbolSide, symbolSide)];
    if (self) {
        _symbolName = [name copy];
        _symbolDescription = [description copy];
        _configuration = configuration;
        _naturalSize = CGSizeMake(symbolSide, symbolSide);
        _symbolRaster = NULL;
        _symbolRasterWidth = 0;
        [self setTemplate:YES];
    }
    return self;
}
- (void)dealloc
{
    if (_symbolRaster) CGImageRelease(_symbolRaster);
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
    [[NSColor labelColor] setFill];
    BOOL flipped = [[NSGraphicsContext currentContext] isFlipped];
    if (!PearDrawCoreGlyph(_symbolName, rect, cg, flipped, alpha))
        PearDrawFallbackIcon(_symbolName, rect, cg, alpha, flipped);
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
- (CGImageRef)CGImage
{
    CGRect proposed = CGRectMake(0, 0, MAX(1, self.size.width),
                                 MAX(1, self.size.height));
    return [self CGImageForProposedRect:&proposed context:nil hints:nil];
}
- (CGImageRef)CGImageForProposedRect:(CGRect *)proposedRect
                             context:(NSGraphicsContext *)context
                               hints:(NSDictionary *)hints
{
    (void)context;
    (void)hints;
    CGFloat width = proposedRect && proposedRect->size.width > 0
        ? proposedRect->size.width : self.size.width;
    CGFloat height = proposedRect && proposedRect->size.height > 0
        ? proposedRect->size.height : self.size.height;
    size_t pixels = (size_t)ceil(MAX(width, height) * 2);
    if (pixels < 16) pixels = 16;

    if (!_symbolRaster || _symbolRasterWidth != pixels) {
        if (_symbolRaster) CGImageRelease(_symbolRaster);
        _symbolRaster = NULL;
        _symbolRasterWidth = 0;

        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGContextRef bitmap = CGBitmapContextCreate(NULL, pixels, pixels, 8, 0,
            space, kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(space);
        if (!bitmap) return NULL;

        NSGraphicsContext *graphics =
            [NSGraphicsContext graphicsContextWithCGContext:bitmap flipped:YES];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:graphics];
        [[NSColor labelColor] setFill];
        CGRect target = CGRectMake(0, 0, pixels, pixels);
        if (!PearDrawCoreGlyph(_symbolName, target, bitmap, YES, 1))
            PearDrawFallbackIcon(_symbolName, target, bitmap, 1, YES);
        [NSGraphicsContext restoreGraphicsState];

        _symbolRaster = CGBitmapContextCreateImage(bitmap);
        CGContextRelease(bitmap);
        if (_symbolRaster) _symbolRasterWidth = pixels;
    }
    return _symbolRaster;
}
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

static const void *kPearDrawingHandlerKey = &kPearDrawingHandlerKey;
static const void *kPearDrawingHandlerFlippedKey = &kPearDrawingHandlerFlippedKey;

/* NSImage imageWithSize:flipped:drawingHandler: renders its handler lazily.
 * Store the block on the image and rasterise it at the requested destination
 * scale when AppKit asks for a bitmap for drawing. Rendered rasters are kept
 * alive on the image (NSBitmapImageRep owns the CGImage) so the unretained
 * CGImageRef returned to callers stays valid for the image's lifetime. */
static const void *kPearDrawingHandlerCacheKey = &kPearDrawingHandlerCacheKey;
static NSBitmapImageRep *PearRenderDrawingHandlerImage(NSImage *image,
                                                       CGRect *proposedRect)
{
    BOOL (^handler)(CGRect) =
        objc_getAssociatedObject(image, kPearDrawingHandlerKey);
    if (!handler) return nil;
    BOOL flipped =
        [objc_getAssociatedObject(image, kPearDrawingHandlerFlippedKey) boolValue];

    CGSize size = image.size;
    if (size.width <= 0 || size.height <= 0) return nil;

    CGFloat width = size.width, height = size.height;
    if (proposedRect && proposedRect->size.width > 0 &&
        proposedRect->size.height > 0) {
        width = proposedRect->size.width;
        height = proposedRect->size.height;
    }
    /* Oversample for crisp thumbnails in 2x windows, capped to avoid
     * unbounded allocations for very large destinations. */
    CGFloat scale = 2.0;
    if (width * scale > 4096 || height * scale > 4096) scale = 1.0;
    size_t pixelWidth = (size_t)ceil(MAX(1.0, width * scale));
    size_t pixelHeight = (size_t)ceil(MAX(1.0, height * scale));
    if (pixelWidth > 8192 || pixelHeight > 8192) {
        scale = 1.0;
        pixelWidth = (size_t)ceil(MAX(1.0, width));
        pixelHeight = (size_t)ceil(MAX(1.0, height));
    }

    NSMutableDictionary *cache =
        objc_getAssociatedObject(image, kPearDrawingHandlerCacheKey);
    if (!cache) {
        cache = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(image, kPearDrawingHandlerCacheKey, cache,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSString *cacheKey = [NSString stringWithFormat:@"%zux%zu@%d",
                          pixelWidth, pixelHeight, flipped ? 1 : 0];
    NSBitmapImageRep *cached = cache[cacheKey];
    if (cached) return cached;

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return nil;
    CGContextRef bitmap = CGBitmapContextCreate(NULL, pixelWidth, pixelHeight,
        8, 0, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!bitmap) return nil;
    /* Present the handler with a top-left origin when flipped:YES, matching
     * the NSGraphicsContext's isFlipped flag that AppKit clients inspect. */
    if (flipped) {
        CGContextTranslateCTM(bitmap, 0, pixelHeight);
        CGContextScaleCTM(bitmap, scale, -scale);
    } else {
        CGContextScaleCTM(bitmap, scale, scale);
    }

    NSGraphicsContext *graphics =
        [NSGraphicsContext graphicsContextWithCGContext:bitmap flipped:flipped];
    NSGraphicsContext *previous = nil;
    if (graphics) {
        previous = [NSGraphicsContext currentContext];
        [NSGraphicsContext setCurrentContext:graphics];
    }
    @try {
        handler(CGRectMake(0, 0, width, height));
    } @finally {
        if (graphics) [NSGraphicsContext setCurrentContext:previous];
    }

    if (getenv("PEAROS_HANDLER_ALPHA_TRACE") && pixelWidth <= 64 && pixelHeight <= 64) {
        static unsigned traceCount;
        const unsigned char *pixels = CGBitmapContextGetData(bitmap);
        if (pixels && traceCount++ < 40) {
            size_t stride = CGBitmapContextGetBytesPerRow(bitmap);
            const unsigned char *center = pixels + (pixelHeight / 2) * stride + (pixelWidth / 2) * 4;
            NSLog(@"pear-handler-alpha: %zux%zu corner=%u,%u,%u,%u center=%u,%u,%u,%u",
                  pixelWidth, pixelHeight, pixels[0], pixels[1], pixels[2], pixels[3],
                  center[0], center[1], center[2], center[3]);
        }
    }
    CGImageRef raster = CGBitmapContextCreateImage(bitmap);
    CGContextRelease(bitmap);
    if (!raster) return nil;
    NSBitmapImageRep *representation =
        [[NSBitmapImageRep alloc] initWithCGImage:raster];
    CGImageRelease(raster);
    if (!representation) return nil;
    representation.size = NSMakeSize(width, height);
    if (cache.count >= 8) [cache removeAllObjects];
    cache[cacheKey] = representation;
    return representation;
}

@implementation NSImage (PearOSImageAPI)
/* Read an ICNS directory without decoding its entries, then decode only the
 * rasters needed for a standard icon. ImageIO's general NSImage loader keeps
 * every rendition as a bitmap rep, which decodes all embedded PNGs on load;
 * NSWorkspace icons only need the 1x/2x scales for a 128-point icon. */
+ (instancetype)pearIconImageWithICNSContentsOfFile:(NSString *)fileName
{
    NSData *data = [NSData dataWithContentsOfFile:fileName ?: @""];
    if (!data.length) return nil;
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length < 8 || memcmp(bytes, "icns", 4) != 0) return nil;

    /* Index PNG renditions first: metadata comes from the IHDR header, so
     * selecting a scale does not decode any image. */
    NSMutableArray<NSDictionary *> *chunks = [NSMutableArray array];
    NSUInteger position = 8;
    while (position + 8 <= length) {
        uint32_t chunkLength = ((uint32_t)bytes[position + 4] << 24) |
            ((uint32_t)bytes[position + 5] << 16) |
            ((uint32_t)bytes[position + 6] << 8) | bytes[position + 7];
        if (chunkLength < 8 || chunkLength > length - position) break;
        const uint8_t *payload = bytes + position + 8;
        size_t payloadLength = (size_t)chunkLength - 8;
        if (payloadLength >= 24 &&
            memcmp(payload, "\x89PNG\r\n\x1a\n", 8) == 0 &&
            memcmp(payload + 12, "IHDR", 4) == 0) {
            uint32_t width = ((uint32_t)payload[16] << 24) |
                ((uint32_t)payload[17] << 16) |
                ((uint32_t)payload[18] << 8) | payload[19];
            uint32_t height = ((uint32_t)payload[20] << 24) |
                ((uint32_t)payload[21] << 16) |
                ((uint32_t)payload[22] << 8) | payload[23];
            if (width && height)
                [chunks addObject:@{ @"offset": @(position + 8),
                    @"length": @(payloadLength), @"side": @(MAX(width, height)) }];
        }
        position += chunkLength;
    }
    if (!chunks.count) return nil;

    const CGFloat pointSize = 128;
    NSMutableArray<NSNumber *> *usedSides = [NSMutableArray array];
    NSImage *image = [[self alloc] initWithSize:NSMakeSize(pointSize, pointSize)];
    for (CGFloat scale = 1.0; scale <= 2.0; scale += 1.0) {
        size_t target = (size_t)ceil(pointSize * scale);
        NSDictionary *best = nil, *fallback = nil;
        for (NSDictionary *chunk in chunks) {
            size_t side = [chunk[@"side"] unsignedIntegerValue];
            if (side >= target && (!best || side < [best[@"side"] unsignedIntegerValue]))
                best = chunk;
            if (!fallback || side > [fallback[@"side"] unsignedIntegerValue])
                fallback = chunk;
        }
        NSDictionary *chunk = best ?: fallback;
        if (!chunk || [usedSides containsObject:chunk[@"side"]]) continue;
        NSData *payload = [data subdataWithRange:NSMakeRange(
            [chunk[@"offset"] unsignedIntegerValue], [chunk[@"length"] unsignedIntegerValue])];
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)payload, NULL);
        CGImageRef decoded = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
        if (source) CFRelease(source);
        if (!decoded) continue;
        NSBitmapImageRep *representation = [[NSBitmapImageRep alloc] initWithCGImage:decoded];
        CGImageRelease(decoded);
        if (representation) {
            representation.size = NSMakeSize(pointSize, pointSize);
            [image addRepresentation:representation];
            [usedSides addObject:chunk[@"side"]];
        }
    }
    return image.representations.count ? image : nil;
}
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
    if (!self || !data.length) return self;

    CGImageSourceRef source =
        CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return self;

    size_t count = CGImageSourceGetCount(source);
    size_t largestWidth = 0;
    size_t largestHeight = 0;
    for (size_t index = 0; index < count; index++) {
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, index, NULL);
        if (!image) continue;
        NSBitmapImageRep *representation =
            [[NSBitmapImageRep alloc] initWithCGImage:image];
        if (representation) [self addRepresentation:representation];
        size_t width = CGImageGetWidth(image);
        size_t height = CGImageGetHeight(image);
        if ((uint64_t)width * height >
            (uint64_t)largestWidth * largestHeight) {
            largestWidth = width;
            largestHeight = height;
        }
        CGImageRelease(image);
    }
    /* CGImageSourceRef is a Core Foundation object; ImageIO provides no
     * CGImageSourceRelease symbol, so release it through the owning CF API. */
    CFRelease(source);
    if (largestWidth && largestHeight)
        self.size = CGSizeMake(largestWidth, largestHeight);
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
    NSImage *image = [[self alloc] initWithSize:size];
    if (!image || !handler) return image;
    objc_setAssociatedObject(image, kPearDrawingHandlerKey, [handler copy],
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(image, kPearDrawingHandlerFlippedKey,
                             @(flipped), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return image;
}
- (NSImage *)imageWithSymbolConfiguration:(NSImageSymbolConfiguration *)configuration
{
    if (![self isKindOfClass:[PearSymbolImage class]]) return self;
    return [(PearSymbolImage *)self imageWithSymbolConfiguration:configuration];
}
- (NSImageSymbolConfiguration *)symbolConfiguration { return nil; }
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction
{
    CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
    if (!cg || rect.size.width == 0 || rect.size.height == 0) return;

    NSBitmapImageRep *representation =
        PearBitmapImageRepForDrawing(self, rect, cg);
    CGImageRef bitmap = [representation CGImage];
    if (!bitmap) {
        NSBitmapImageRep *rendered =
            PearRenderDrawingHandlerImage(self, &rect);
        CGImageRef renderedImage = [rendered CGImage];
        if (!renderedImage) return;
        /* Draw the rendered handler result directly: its bounds are the
         * requested destination, and the handler was called with that rect. */
        CGContextSaveGState(cg);
        CGContextSetBlendMode(cg, PearBlendModeForImageOperation(op));
        CGFloat alpha = isfinite(fraction) ? MAX(0, MIN(1, fraction)) : 0;
        CGContextSetAlpha(cg, alpha);
        CGContextDrawImage(cg, rect, renderedImage);
        CGContextRestoreGState(cg);
        return;
    }

    CGSize imageSize = self.size;
    if (imageSize.width <= 0 || imageSize.height <= 0)
        imageSize = representation.size;
    if (imageSize.width <= 0 || imageSize.height <= 0) return;

    CGRect fullImage = CGRectMake(0, 0, imageSize.width, imageSize.height);
    CGRect source = CGRectIsEmpty(fromRect)
        ? fullImage : CGRectIntersection(fromRect, fullImage);
    if (CGRectIsEmpty(source)) return;

    CGFloat pixelsPerPointX = (CGFloat)CGImageGetWidth(bitmap) / imageSize.width;
    CGFloat pixelsPerPointY = (CGFloat)CGImageGetHeight(bitmap) / imageSize.height;
    CGRect pixelSource = CGRectMake(
        floor(source.origin.x * pixelsPerPointX),
        floor((imageSize.height - CGRectGetMaxY(source)) * pixelsPerPointY),
        ceil(source.size.width * pixelsPerPointX),
        ceil(source.size.height * pixelsPerPointY));
    pixelSource = CGRectIntersection(CGRectIntegral(pixelSource),
        CGRectMake(0, 0, CGImageGetWidth(bitmap), CGImageGetHeight(bitmap)));
    if (CGRectIsEmpty(pixelSource)) return;

    CGImageRef cropped = CGImageCreateWithImageInRect(bitmap, pixelSource);
    if (!cropped) return;
    CGFloat alpha = isfinite(fraction) ? MAX(0, MIN(1, fraction)) : 0;
    CGContextSaveGState(cg);
    CGContextSetBlendMode(cg, PearBlendModeForImageOperation(op));
    CGContextSetAlpha(cg, alpha);
    CGContextDrawImage(cg, rect, cropped);
    CGContextRestoreGState(cg);
    CGImageRelease(cropped);
}

/* AppKit's -drawInRect:...respectFlipped:hints: orients the image to match
 * the view when respectFlipped is YES.  The open backend flips the CGContext
 * for flipped views, so a CGImage drawn directly would appear upside down
 * (observed on the Terminal.app bundle icon in Finder's flipped icon grid).
 * Reflect the destination around its horizontal centre to keep the image
 * upright, leaving respectFlipped:NO untouched. */
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)fromRect operation:(NSInteger)op fraction:(CGFloat)fraction respectFlipped:(BOOL)respectFlipped hints:(NSDictionary *)hints
{
    (void)hints;
    NSGraphicsContext *graphicsContext = [NSGraphicsContext currentContext];
    if (respectFlipped && [graphicsContext isFlipped]) {
        CGContextRef cg = [graphicsContext CGContext];
        if (cg) {
            CGContextSaveGState(cg);
            CGContextTranslateCTM(cg, 0, 2 * CGRectGetMinY(rect) + CGRectGetHeight(rect));
            CGContextScaleCTM(cg, 1, -1);
            [self drawInRect:rect fromRect:fromRect operation:op fraction:fraction];
            CGContextRestoreGState(cg);
            return;
        }
    }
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
    NSBitmapImageRep *rendered = PearRenderDrawingHandlerImage(self, NULL);
    return rendered ? [rendered CGImage] : NULL;
}
- (CGImageRef)CGImageForProposedRect:(CGRect *)proposedRect context:(NSGraphicsContext *)context hints:(NSDictionary *)hints
{
    (void)context; (void)hints;
    CGImageRef existing = [self CGImage];
    if (existing) return existing;
    if (objc_getAssociatedObject(self, kPearDrawingHandlerKey)) {
        NSBitmapImageRep *rendered =
            PearRenderDrawingHandlerImage(self, proposedRect);
        return rendered ? [rendered CGImage] : NULL;
    }
    return NULL;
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

/* ------------------------------------------------------------ NSPopUpButton */

/* The open NSPopUpButton core delegates pullsDown/cell state to its cell but
 * leaves -menu/-setMenu: to NSResponder's no-ops.  AppKit clients (Finder's
 * Group By and Action toolbar pop-ups) set the menu on the button and put the
 * glyph on the hidden title item; forward the accessors so both the menu and
 * its glyph survive. */
@interface NSPopUpButton (PearOSPopupMenuAPI)
- (NSMenu *)menu;
- (void)setMenu:(NSMenu *)menu;
@end
@implementation NSPopUpButton (PearOSPopupMenuAPI)
- (NSMenu *)menu
{
    id cell = ((id (*)(id, SEL))objc_msgSend)(self, @selector(cell));
    return [cell respondsToSelector:@selector(menu)]
        ? ((id (*)(id, SEL))objc_msgSend)(cell, @selector(menu)) : nil;
}
- (void)setMenu:(NSMenu *)menu
{
    id cell = ((id (*)(id, SEL))objc_msgSend)(self, @selector(cell));
    if ([cell respondsToSelector:@selector(setMenu:)])
        ((void (*)(id, SEL, id))objc_msgSend)(cell, @selector(setMenu:), menu);
}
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
    /* Image-view symbol configuration affects the rendered image's natural
     * size, even when the original image was created without a size. */
    NSImageSymbolConfiguration *configuration = self.symbolConfiguration;
    if (configuration)
        image = [image imageWithSymbolConfiguration:configuration] ?: image;
    {
        static volatile int pearViewLog;
        if (pearViewLog < 10) {
            pearViewLog++;
            NSLog(@"pear-view: image=%@ class=%@ bounds=%.0f,%.0f %.0fx%.0f flipped=%d",
                  image, NSStringFromClass([image class]),
                  self.bounds.origin.x, self.bounds.origin.y,
                  self.bounds.size.width, self.bounds.size.height, self.isFlipped);
        }
    }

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
- (void)setSymbolConfiguration:(NSImageSymbolConfiguration *)c { PearViewDict(self)[@"symbolConfig"] = c; [self setNeedsDisplay:YES]; }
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
