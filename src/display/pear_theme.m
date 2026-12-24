/* SPDX-License-Identifier: MIT
 * Shared appearance resolution and color helpers for the pearOS AppKit.
 *
 * The desktop defaults to the light appearance (WindowServer's
 * GetAppearanceTheme returns light unless the session overrides it).  This
 * file resolves the appearance that drawing code should use, in order:
 *   1. NSAppearance.currentDrawingAppearance (a per-window redraw pushes it)
 *   2. PEAROS_APPEARANCE / WSD_APPEARANCE environment ("dark" / "light")
 *   3. NSGlobalDomain AppleInterfaceStyle ("Dark" => dark, otherwise light)
 *   4. SkyLight's SLSGetAppearanceThemeLegacy when the preference is absent
 * The preference/SkyLight read is cached briefly (0.25 s) so drawing never
 * performs a synchronous IPC for every color; theme-change notifications
 * invalidate the cache immediately.
 */
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <AppKit/NSAppearance.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSView.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <pthread.h>
#import <string.h>
#import <strings.h>

#include "pear_theme.h"

/* Private hooks shared with appkit_appearance.m: the cache invalidator and
 * lazy installation of the theme-change observers.  The observer installer is
 * weak so this translation unit also links into tools that do not include the
 * AppKit appearance category. */
void PearThemeInvalidateCache(void);
void PearAppearanceInstallObservers(void) __attribute__((weak));

static pthread_mutex_t sThemeLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL sCacheValid = NO;
static BOOL sCachedPrefDark = NO; /* NO == light, the pearOS system default */
static double sCacheTime = 0;
static const double kPearThemeCacheSeconds = 0.25;

static void *sSkyLightHandle;
static BOOL sSkyLightTried;
static int (*sSLSGetAppearanceThemeLegacy)(void);

static double PearThemeNow(void)
{
    return CFAbsoluteTimeGetCurrent();
}

static NSAppearance *PearThemeNamedAppearance(BOOL dark)
{
    return [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
}

/* Read the system preference and, when it is absent, ask SkyLight.  The
 * caller must hold sThemeLock. */
static BOOL PearThemeReadSystemDarkLocked(void)
{
    BOOL dark = NO;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("AppleInterfaceStyle"),
                                                        kCFPreferencesAnyApplication);
    if (value) {
        if (CFGetTypeID(value) == CFStringGetTypeID()) {
            CFStringRef style = (CFStringRef)value;
            if (CFStringCompare(style, CFSTR("Dark"), kCFCompareCaseInsensitive) == kCFCompareEqualTo)
                dark = YES;
        }
        CFRelease(value);
        return dark;
    }

    /* No explicit preference: fall back to the window server's theme when the
     * SkyLight client is available (returns 0/light when unreachable). */
    if (!sSkyLightTried) {
        sSkyLightTried = YES;
        sSkyLightHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                                 RTLD_LAZY | RTLD_GLOBAL);
        if (!sSkyLightHandle)
            sSkyLightHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
                                     RTLD_LAZY | RTLD_GLOBAL);
        if (sSkyLightHandle)
            sSLSGetAppearanceThemeLegacy = (int (*)(void))dlsym(sSkyLightHandle, "SLSGetAppearanceThemeLegacy");
    }
    if (sSLSGetAppearanceThemeLegacy) {
        @try {
            dark = sSLSGetAppearanceThemeLegacy() > 0;
        } @catch (NSException *ex) {
            (void)ex;
            dark = NO;
        }
    }
    return dark;
}

static BOOL PearThemeSystemDarkCached(void)
{
    double now = PearThemeNow();
    pthread_mutex_lock(&sThemeLock);
    if (!sCacheValid || now - sCacheTime > kPearThemeCacheSeconds || now < sCacheTime) {
        sCachedPrefDark = PearThemeReadSystemDarkLocked();
        sCacheTime = now;
        sCacheValid = YES;
    }
    BOOL dark = sCachedPrefDark;
    pthread_mutex_unlock(&sThemeLock);
    return dark;
}

void PearThemeInvalidateCache(void)
{
    pthread_mutex_lock(&sThemeLock);
    sCacheValid = NO;
    pthread_mutex_unlock(&sThemeLock);
}

static BOOL PearThemeEnvDark(BOOL *resolved)
{
    const char *value = getenv("PEAROS_APPEARANCE");
    if (!value || !*value) value = getenv("WSD_APPEARANCE");
    if (!value || !*value) return NO;
    if (strcasecmp(value, "dark") == 0) {
        if (resolved) *resolved = YES;
        return YES;
    }
    if (strcasecmp(value, "light") == 0) {
        if (resolved) *resolved = NO;
        return YES;
    }
    return NO;
}

static BOOL PearThemeAppearanceIsDark(id appearance)
{
    if (!appearance) return NO;
    SEL nameSel = @selector(name);
    if (![appearance respondsToSelector:nameSel]) return NO;
    id name = ((id (*)(id, SEL))objc_msgSend)(appearance, nameSel);
    if (![name isKindOfClass:[NSString class]]) return NO;
    return [(NSString *)name rangeOfString:@"Dark"].location != NSNotFound;
}

static NSAppearance *PearThemeSystemAppearance(void)
{
    return PearThemeNamedAppearance(PearThemeSystemDarkCached());
}

static id PearThemeLookupAppearance(id object)
{
    if (!object) return nil;
    SEL sel = @selector(effectiveAppearance);
    if ([object respondsToSelector:sel])
        return ((id (*)(id, SEL))objc_msgSend)(object, sel);
    sel = @selector(appearance);
    if ([object respondsToSelector:sel])
        return ((id (*)(id, SEL))objc_msgSend)(object, sel);
    return nil;
}

/* The process/system appearance ignoring any pushed drawing appearance. */
BOOL PearThemeSystemIsDark(void)
{
    /* 2. Explicit process environment override (also used by QEMU tests). */
    BOOL envDark = NO;
    if (PearThemeEnvDark(&envDark))
        return envDark;

    /* 3/4. System preference (cached), then SkyLight fallback. */
    return PearThemeSystemDarkCached();
}

BOOL PearThemeIsDark(void)
{
    /* The first drawing query also installs the theme-change observers, so a
     * running process repaints when the system appearance flips.  Never during
     * early dyld constructors: this is lazy and cheap (dispatch_once). */
    if (PearAppearanceInstallObservers) PearAppearanceInstallObservers();

    /* 1. The appearance currently pushed for drawing (per-window redraws). */
    NSAppearance *drawing = [NSAppearance currentDrawingAppearance];
    if (drawing) {
        /* An explicit drawing appearance wins in both directions so a light
         * window stays light inside a dark system theme. */
        return PearThemeAppearanceIsDark(drawing);
    }

    return PearThemeSystemIsDark();
}

BOOL PearThemeObjectIsDark(id object)
{
    if (!object) return PearThemeIsDark();
    id appearance = PearThemeLookupAppearance(object);
    if (appearance)
        return PearThemeAppearanceIsDark(appearance);
    return PearThemeIsDark();
}

BOOL PearThemeWindowIsDark(NSWindow *window)
{
    if (window) {
        id appearance = PearThemeLookupAppearance(window);
        if (appearance)
            return PearThemeAppearanceIsDark(appearance);
    }
    NSApplication *app = nil;
    if ([NSApplication respondsToSelector:@selector(sharedApplication)])
        app = [NSApplication sharedApplication];
    if (app) {
        id appearance = PearThemeLookupAppearance(app);
        if (appearance)
            return PearThemeAppearanceIsDark(appearance);
    }
    return PearThemeIsDark();
}

NSAppearance *PearThemePushWindowAppearance(NSWindow *window)
{
    NSAppearance *previous = [NSAppearance currentDrawingAppearance];
    NSAppearance *appearance = nil;
    if (window)
        appearance = PearThemeLookupAppearance(window);
    if (!appearance) {
        NSApplication *app = nil;
        if ([NSApplication respondsToSelector:@selector(sharedApplication)])
            app = [NSApplication sharedApplication];
        if (app)
            appearance = PearThemeLookupAppearance(app);
    }
    if (!appearance)
        appearance = PearThemeSystemAppearance();
    if (appearance)
        [NSAppearance setCurrentDrawingAppearance:appearance];
    return previous;
}

void PearThemePopAppearance(NSAppearance *previous)
{
    [NSAppearance setCurrentDrawingAppearance:previous];
}

NSColor *PearThemeColor(CGFloat lightWhite, CGFloat darkWhite, CGFloat alpha)
{
    CGFloat white = PearThemeIsDark() ? darkWhite : lightWhite;
    return [NSColor colorWithCalibratedWhite:white alpha:alpha];
}

NSColor *PearThemeLabelColor(void)
{
    return PearThemeColor(0.0, 1.0, 0.85);
}

NSColor *PearThemeSecondaryLabelColor(void)
{
    return PearThemeColor(0.0, 1.0, 0.55);
}

NSColor *PearThemeWindowBackgroundColor(void)
{
    if (!PearThemeIsDark())
        return [NSColor colorWithCalibratedRed:236.0 / 255.0 green:236.0 / 255.0 blue:236.0 / 255.0 alpha:1];
    return [NSColor colorWithCalibratedRed:30.0 / 255.0 green:30.0 / 255.0 blue:30.0 / 255.0 alpha:1];
}

NSColor *PearThemeTextBackgroundColor(void)
{
    if (!PearThemeIsDark())
        return [NSColor colorWithCalibratedRed:1 green:1 blue:1 alpha:1];
    return [NSColor colorWithCalibratedRed:23.0 / 255.0 green:24.0 / 255.0 blue:25.0 / 255.0 alpha:1];
}

NSColor *PearThemeSeparatorColor(void)
{
    return PearThemeColor(0.0, 1.0, 0.098);
}

static void PearThemeMarkViewTree(NSView *view)
{
    if (!view) return;
    @try {
        [view setNeedsDisplay:YES];
        for (NSView *child in [view subviews])
            PearThemeMarkViewTree(child);
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static void PearThemeDisplayWindow(NSWindow *window)
{
    if (!window) return;
    /* The open backend exposes OpenWindowDisplay; resolving it dynamically lets
     * this helper link even when the theme source is reused by tools. */
    static void (*displayFn)(NSWindow *);
    static BOOL tried;
    if (!tried) {
        tried = YES;
        displayFn = (void (*)(NSWindow *))dlsym(RTLD_DEFAULT, "OpenWindowDisplay");
    }
    @try {
        if (displayFn) {
            displayFn(window);
            return;
        }
        if ([window respondsToSelector:@selector(display)]) {
            ((void (*)(id, SEL))objc_msgSend)(window, @selector(display));
            return;
        }
        NSView *content = [window contentView];
        if (content && [content respondsToSelector:@selector(display)])
            [content display];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

void PearThemeRedrawAllWindows(void)
{
    NSArray<NSWindow *> *windows = nil;
    @try {
        if ([NSApplication respondsToSelector:@selector(sharedApplication)])
            windows = [[NSApplication sharedApplication] windows];
    } @catch (NSException *ex) {
        (void)ex;
        windows = nil;
    }
    if (![windows isKindOfClass:[NSArray class]]) return;
    for (NSWindow *window in windows) {
        PearThemeMarkViewTree([window contentView]);
        PearThemeDisplayWindow(window);
    }
}
