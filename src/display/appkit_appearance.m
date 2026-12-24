/* SPDX-License-Identifier: MIT
 * Per-object NSAppearance support for the pearOS AppKit.
 *
 * The baseline NSAppearance provides the named appearances and the drawing
 * appearance stack, but NSApplication/NSWindow/NSView never stored an
 * override and had no -effectiveAppearance.  This compatibility layer adds
 * the standard AppKit properties backed by associated objects so the shared
 * drawing providers (OpenColors/OpenTheme/OpenControls/OpenText) can follow an
 * application, window or view override while defaulting to the system theme.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSAppearance.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSView.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

#include "pear_theme.h"

extern void OpenWindowDisplay(NSWindow *window);
extern BOOL PearThemeSystemIsDark(void);

static const void *kPearAppAppearanceKey = &kPearAppAppearanceKey;
static const void *kPearWindowAppearanceKey = &kPearWindowAppearanceKey;
static const void *kPearViewAppearanceKey = &kPearViewAppearanceKey;

static void PearRefreshViewSubtree(NSView *view)
{
    if (!view) return;
    @try {
        /* May be overridden by an application's NSView subclass or another
         * category; the default implementation is the no-op added below. */
        SEL sel = @selector(viewDidChangeEffectiveAppearance);
        if ([view respondsToSelector:sel])
            ((void (*)(id, SEL))objc_msgSend)(view, sel);
        [view setNeedsDisplay:YES];
        for (NSView *child in [view subviews])
            PearRefreshViewSubtree(child);
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static void PearRedrawWindowContent(NSWindow *window)
{
    if (!window) return;
    NSView *content = [window contentView];
    if (content) PearRefreshViewSubtree(content);
}

@interface PearAppearanceObserver : NSObject
- (void)themeDidChange:(NSNotification *)notification;
@end

@implementation PearAppearanceObserver
- (void)themeDidChange:(NSNotification *)notification
{
    (void)notification;
    PearThemeInvalidateCache();
    /* Redraw after the notification returns so posting code is not re-entered. */
    dispatch_async(dispatch_get_main_queue(), ^{
        PearThemeRedrawAllWindows();
    });
}
@end

static PearAppearanceObserver *sObserver;
static dispatch_once_t sObserverOnce;

/* Register the theme-change notifications on the local and distributed
 * centers.  Called lazily the first time drawing resolves the appearance, so
 * no AppKit code runs during dyld constructors. */
void PearAppearanceInstallObservers(void)
{
    dispatch_once(&sObserverOnce, ^{
        sObserver = [PearAppearanceObserver new];
        @try {
            NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
            [center addObserver:sObserver
                       selector:@selector(themeDidChange:)
                           name:@"NSSystemColorsDidChangeNotification"
                         object:nil];
            [center addObserver:sObserver
                       selector:@selector(themeDidChange:)
                           name:@"AppleInterfaceThemeChangedNotification"
                         object:nil];
        } @catch (NSException *ex) {
            (void)ex;
        }
        @try {
            Class dncClass = NSClassFromString(@"NSDistributedNotificationCenter");
            if (dncClass) {
                id center = ((id (*)(id, SEL))objc_msgSend)(dncClass, @selector(defaultCenter));
                SEL add = @selector(addObserver:selector:name:object:);
                if (center && [center respondsToSelector:add]) {
                    ((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(center, add, sObserver,
                        @selector(themeDidChange:), @"AppleInterfaceThemeChangedNotification", nil);
                    ((void (*)(id, SEL, id, SEL, id, id))objc_msgSend)(center, add, sObserver,
                        @selector(themeDidChange:), @"NSSystemColorsDidChangeNotification", nil);
                }
            }
        } @catch (NSException *ex) {
            (void)ex;
        }
    });
}

/* Kept for the call sites in this file. */
static void PearInstallAppearanceObservers(void)
{
    PearAppearanceInstallObservers();
}

static NSAppearance *PearSystemAppearance(void)
{
    return [NSAppearance appearanceNamed:PearThemeSystemIsDark() ? NSAppearanceNameDarkAqua
                                                                  : NSAppearanceNameAqua];
}

/* --------------------------------------------------------------- NSApplication */

@implementation NSApplication (PearAppearance)
- (NSAppearance *)appearance
{
    return objc_getAssociatedObject(self, kPearAppAppearanceKey);
}
- (void)setAppearance:(NSAppearance *)appearance
{
    if (appearance)
        objc_setAssociatedObject(self, kPearAppAppearanceKey, appearance, OBJC_ASSOCIATION_RETAIN);
    else
        objc_setAssociatedObject(self, kPearAppAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN);
    PearThemeInvalidateCache();
    for (NSWindow *window in [self windows])
        PearRedrawWindowContent(window);
    PearThemeRedrawAllWindows();
}
- (NSAppearance *)effectiveAppearance
{
    PearInstallAppearanceObservers();
    NSAppearance *own = objc_getAssociatedObject(self, kPearAppAppearanceKey);
    if (own) return own;
    return PearSystemAppearance();
}
@end

/* --------------------------------------------------------------------- NSWindow */

@implementation NSWindow (PearAppearance)
- (NSAppearance *)appearance
{
    return objc_getAssociatedObject(self, kPearWindowAppearanceKey);
}
- (void)setAppearance:(NSAppearance *)appearance
{
    if (appearance)
        objc_setAssociatedObject(self, kPearWindowAppearanceKey, appearance, OBJC_ASSOCIATION_RETAIN);
    else
        objc_setAssociatedObject(self, kPearWindowAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN);
    PearRedrawWindowContent(self);
    @try {
        OpenWindowDisplay(self);
    } @catch (NSException *ex) {
        (void)ex;
    }
}
- (NSAppearance *)effectiveAppearance
{
    PearInstallAppearanceObservers();
    NSAppearance *own = objc_getAssociatedObject(self, kPearWindowAppearanceKey);
    if (own) return own;
    NSApplication *app = [NSApplication sharedApplication];
    if (app) return [app effectiveAppearance];
    return PearSystemAppearance();
}
@end

/* ----------------------------------------------------------------------- NSView */

@implementation NSView (PearAppearance)
- (NSAppearance *)appearance
{
    return objc_getAssociatedObject(self, kPearViewAppearanceKey);
}
- (void)setAppearance:(NSAppearance *)appearance
{
    if (appearance)
        objc_setAssociatedObject(self, kPearViewAppearanceKey, appearance, OBJC_ASSOCIATION_RETAIN);
    else
        objc_setAssociatedObject(self, kPearViewAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN);
    PearRefreshViewSubtree(self);
    NSWindow *window = [self window];
    if (window) {
        @try { OpenWindowDisplay(window); } @catch (NSException *ex) { (void)ex; }
    }
}
- (NSAppearance *)effectiveAppearance
{
    PearInstallAppearanceObservers();
    NSAppearance *own = objc_getAssociatedObject(self, kPearViewAppearanceKey);
    if (own) return own;
    NSWindow *window = [self window];
    if (window) return [window effectiveAppearance];
    NSApplication *app = [NSApplication sharedApplication];
    if (app) return [app effectiveAppearance];
    return PearSystemAppearance();
}
- (void)viewDidChangeEffectiveAppearance
{
    /* Default AppKit implementation does nothing. */
}
@end
