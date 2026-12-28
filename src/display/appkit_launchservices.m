/* SPDX-License-Identifier: MIT
 * AppKit integration with the pearOS LaunchServices session daemon and the
 * Dock reopen notification.
 *
 * When an application reaches -[NSApplication run], register it with
 * launchservicesd (XPC command 500), mark it frontable (510) and ready (520).
 * Dock's DockRunning.m then sees the application in its running list, and a
 * second launch from the Dock reaches this process as a reopen notification
 * instead of spawning another instance.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSWindow.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>

#include "pear_launchservices_client.h"

/* Resolve the LaunchServices client symbols from the staged CoreServices
 * framework at runtime, so AppKit does not gain a hard link-time dependency
 * on a framework that is built after AppKit in the userland build order. */
typedef CFTypeID (*PearLSASNGetTypeIDFn)(void);
typedef LSASNRef (*PearLSASNCreateWithPidFn)(CFAllocatorRef, pid_t);
typedef LSASNRef (*PearLSGetCurrentASNFn)(void);
typedef CFDictionaryRef (*PearLSCheckInFn)(int, CFDictionaryRef);
typedef Boolean (*PearLSSetInfoFn)(int, LSASNRef, CFDictionaryRef, CFDictionaryRef *);
typedef Boolean (*PearLSSignalReadyFn)(int, LSASNRef);
typedef int (*PearLSQuittingFn)(int, LSASNRef, int);
typedef LSASNRef (*PearLSASNCreateFn)(uint32_t, uint32_t);
typedef Boolean (*PearLSASNExtractFn)(LSASNRef, uint32_t *, uint32_t *);
static void *sLSLibrary;
static PearLSCheckInFn sLSCheckIn;
static PearLSSetInfoFn sLSSetInfo;
static PearLSSignalReadyFn sLSSignalReady;
static PearLSGetCurrentASNFn sLSGetCurrentASN;
static PearLSASNCreateFn sLSASNCreate;
static PearLSASNExtractFn sLSASNExtract;

static void PearLSLoadSymbols(void)
{
    if (sLSLibrary) return;
    sLSLibrary = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_GLOBAL);
    if (!sLSLibrary) sLSLibrary = dlopen("/System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices", RTLD_LAZY | RTLD_GLOBAL);
    if (!sLSLibrary) return;
    /* dlsym takes C identifiers: the LaunchServices SPIs keep their leading
     * underscore (nm shows __LSApplicationCheckIn for C _LSApplicationCheckIn);
     * our own client helper has no leading underscore. */
    sLSCheckIn = (PearLSCheckInFn)dlsym(sLSLibrary, "_LSApplicationCheckIn");
    sLSSetInfo = (PearLSSetInfoFn)dlsym(sLSLibrary, "_LSSetApplicationInformation");
    sLSSignalReady = (PearLSSignalReadyFn)dlsym(sLSLibrary, "_LSSignalApplicationReady");
    sLSGetCurrentASN = (PearLSGetCurrentASNFn)dlsym(sLSLibrary, "_LSGetCurrentApplicationASN");
    sLSASNCreate = (PearLSASNCreateFn)dlsym(sLSLibrary, "PearLSASNCreate");
    sLSASNExtract = (PearLSASNExtractFn)dlsym(sLSLibrary, "_LSASNExtractHighAndLowParts");
}

extern uint32_t notify_register_dispatch(const char *name, int *out_token,
    dispatch_queue_t queue, void (^handler)(int token));
extern uint32_t notify_get_state(int token, uint64_t *state64);

@interface NSApplication (PearLSPrivate)
- (void)_openAddWindow:(NSWindow *)window;
- (void)activateIgnoringOtherApps:(BOOL)flag;
- (NSArray *)windows;
- (id)delegate;
- (BOOL)sendAction:(SEL)action to:(id)target from:(id)sender;
+ (NSApplication *)sharedApplication;
@end

static LSASNRef sAppASN;
static BOOL sRegistered;
static BOOL sReopenObserversInstalled;

static NSString *PearLSEffectiveBundlePath(void)
{
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *path = [bundle bundlePath];
    if (path.length) return path;
    /* Command-line tools have no bundle; use the executable directory as a
     * stable identifier so the Dock finds them. */
    NSString *exe = [[NSProcessInfo processInfo] arguments].firstObject;
    return exe ? [exe stringByDeletingLastPathComponent] : @"";
}

static NSString *PearLSBundleIdentifier(void)
{
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *bid = [bundle bundleIdentifier];
    if (bid.length) return bid;
    NSString *proc = [[NSProcessInfo processInfo] processName] ?: @"app";
    proc = [proc stringByReplacingOccurrencesOfString:@" " withString:@"-"];
    return [NSString stringWithFormat:@"org.pearos.commandline.%@", proc];
}

static NSString *PearLSApplicationType(void)
{
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    if ([info[@"LSBackgroundOnly"] boolValue]) return @"BackgroundOnly";
    if ([info[@"LSUIElement"] boolValue]) return @"UIElement";
    /* Command-line helpers and menu-bar-only tools have no .app bundle.
     * Registering them as Foreground adds a running tile for their executable
     * directory (e.g. /usr/libexec/pearos), which Dock cannot render. */
    NSString *path = PearLSEffectiveBundlePath();
    if (path.length && ![path hasSuffix:@".app"]) return @"UIElement";
    NSInteger policy = 0;
    @try {
        id app = [NSApplication sharedApplication];
        if ([app respondsToSelector:@selector(activationPolicy)])
            policy = (NSInteger)[app performSelector:@selector(activationPolicy)];
    } @catch (id e) { }
    if (policy == 2) return @"BackgroundOnly";
    if (policy == 1) return @"UIElement";
    return @"Foreground";
}

static void PearLSHandleReopen(void);

static void PearLSRegister(void)
{
    if (sRegistered) return;
    sRegistered = YES;
    /* Distinguish an application that never enters its run loop from one
     * blocked preparing metadata, loading the client, or waiting for XPC. */
    fprintf(stderr, "appkit-ls: pid=%d registration begin\n", getpid());
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *bundlePath = PearLSEffectiveBundlePath();
    NSString *exe = [[NSProcessInfo processInfo] arguments].firstObject ?:
        [bundle executablePath] ?: @"";
    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?:
        [bundle objectForInfoDictionaryKey:@"CFBundleName"] ?:
        [[NSProcessInfo processInfo] processName] ?: @"Application";
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"LSDisplayName"] = name;
    info[@"CFBundleName"] = name;
    info[@"CFBundleIdentifier"] = PearLSBundleIdentifier();
    info[@"LSBundlePath"] = bundlePath;
    info[@"CFBundleExecutablePath"] = exe;
    info[@"LSExecutableFileName"] = [exe lastPathComponent] ?: name;
    info[@"ApplicationType"] = PearLSApplicationType();
    info[@"CFBundleSignature"] = @"????";
    info[@"CFBundlePackageType"] = @"APPL";
    info[@"LSArchitecture"] = @"x86_64";
    info[@"LSDYLDPlatformKey"] = @1;
    info[@"Flavor"] = @3;
    info[@"LSExecutableSDKVersion"] = @"26.5";
    fprintf(stderr, "appkit-ls: pid=%d loading client name=%s bundle=%s type=%s\n",
        getpid(), name.UTF8String, bundlePath.UTF8String,
        [info[@"ApplicationType"] UTF8String]);
    PearLSLoadSymbols();
    if (!sLSCheckIn) { fprintf(stderr, "appkit-ls: LaunchServices client unavailable\n"); return; }
    fprintf(stderr, "appkit-ls: pid=%d check-in request begin\n", getpid());
    CFDictionaryRef checkedIn = sLSCheckIn(kPearLSDefaultSessionID, (__bridge CFDictionaryRef)info);
    fprintf(stderr, "appkit-ls: pid=%d check-in request returned result=%p\n",
        getpid(), (void *)checkedIn);
    if (!checkedIn) {
        fprintf(stderr, "appkit-ls: launchservicesd check-in failed for %s\n", name.UTF8String);
        return;
    }
    CFTypeRef asnValue = CFDictionaryGetValue(checkedIn, CFSTR("LSASN"));
    if (asnValue && CFGetTypeID(asnValue) == CFDictionaryGetTypeID() && sLSASNCreate) {
        CFDictionaryRef asnDict = (CFDictionaryRef)asnValue;
        CFTypeRef loValue = CFDictionaryGetValue(asnDict, CFSTR("com.apple.coreservices.asn.lo"));
        CFTypeRef hiValue = CFDictionaryGetValue(asnDict, CFSTR("com.apple.coreservices.asn.hi"));
        uint32_t lo = 0, hi = 0;
        if (loValue && CFGetTypeID(loValue) == CFNumberGetTypeID()) CFNumberGetValue(loValue, kCFNumberSInt32Type, &lo);
        if (hiValue && CFGetTypeID(hiValue) == CFNumberGetTypeID()) CFNumberGetValue(hiValue, kCFNumberSInt32Type, &hi);
        sAppASN = sLSASNCreate(hi, lo);
    }
    if (!sAppASN && sLSGetCurrentASN) sAppASN = sLSGetCurrentASN();

    /* LSNotifyApplicationFrontable adds the app to the visible front-to-back
     * list Dock reads (both dock-runnning list and visible order). */
    BOOL frontable = YES;
    NSString *type = info[@"ApplicationType"];
    if (![type isEqualToString:@"Foreground"]) frontable = NO;
    if (frontable && sAppASN) {
        NSDictionary *set = @{ @"LSNotifyApplicationFrontable": @YES };
        fprintf(stderr, "appkit-ls: pid=%d frontable request begin\n", getpid());
        if (sLSSetInfo) sLSSetInfo(kPearLSDefaultSessionID, sAppASN, (__bridge CFDictionaryRef)set, NULL);
        fprintf(stderr, "appkit-ls: pid=%d frontable request returned\n", getpid());
    }
    if (sAppASN && sLSSignalReady) {
        fprintf(stderr, "appkit-ls: pid=%d ready request begin\n", getpid());
        sLSSignalReady(kPearLSDefaultSessionID, sAppASN);
        fprintf(stderr, "appkit-ls: pid=%d ready request returned\n", getpid());
    }
    fprintf(stderr, "appkit-ls: checked in %s (%s) asn=%p type=%s\n",
        name.UTF8String, PearLSBundleIdentifier().UTF8String, (void *)sAppASN, type.UTF8String);
    /* Keep release separate from observer registration in launch traces: a
     * stalled application may otherwise appear to be stuck in either step. */
    if (checkedIn) {
        fprintf(stderr, "appkit-ls: pid=%d check-in result release begin\n", getpid());
        CFRelease(checkedIn);
        fprintf(stderr, "appkit-ls: pid=%d check-in result release complete\n", getpid());
    }

    /* Listen for the LaunchServices reopen notification. PureDarwin's
     * LSOpenCFURLRef sets notify state to the target pid before posting. */
    if (!sReopenObserversInstalled) {
        sReopenObserversInstalled = YES;
        int token = 0;
        fprintf(stderr, "appkit-ls: pid=%d reopen notification registration begin\n", getpid());
        uint32_t status = notify_register_dispatch("org.puredarwin.appkit.reopen", &token,
            dispatch_get_main_queue(), ^(int t) {
                uint64_t target = 0;
                if (notify_get_state(t, &target) == 0 && (pid_t)target == getpid()) {
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"PearAppKitReopenRequest"
                        object:nil];
                }
            });
        fprintf(stderr, "appkit-ls: pid=%d reopen notification registration returned status=%u token=%d\n",
            getpid(), status, token);
        /* Dock's Quit item sets the target pid and posts this notification.
         * Routing it through -terminate: preserves applicationShouldTerminate:
         * so apps can veto or clean up before exiting. */
        int quitToken = 0;
        fprintf(stderr, "appkit-ls: pid=%d quit notification registration begin\n", getpid());
        uint32_t quitStatus = notify_register_dispatch("org.puredarwin.appkit.quit", &quitToken,
            dispatch_get_main_queue(), ^(int t) {
                uint64_t target = 0;
                uint32_t state = notify_get_state(t, &target);
                if (state == 0 && (pid_t)target == getpid()) {
                    NSApplication *app = [NSApplication sharedApplication];
                    if ([app respondsToSelector:@selector(terminate:)]) {
                        fprintf(stderr, "appkit-ls: Dock quit request pid=%d\n", getpid());
                        ((void (*)(id, SEL, id))objc_msgSend)(app, @selector(terminate:), nil);
                    } else {
                        fprintf(stderr, "appkit-ls: Dock quit unavailable pid=%d (NSApplication has no terminate:)\n", getpid());
                    }
                } else if (state != 0) {
                    fprintf(stderr, "appkit-ls: Dock quit state read failed status=%u\n", state);
                }
            });
        fprintf(stderr, "appkit-ls: pid=%d quit notification registration returned status=%u token=%d\n",
            getpid(), quitStatus, quitToken);
        fprintf(stderr, "appkit-ls: pid=%d reopen observer registration begin\n", getpid());
        [[NSNotificationCenter defaultCenter] addObserverForName:@"PearAppKitReopenRequest"
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                (void)note;
                @try {
                    PearLSHandleReopen();
                } @catch (NSException *exception) {
                    NSLog(@"appkit-ls: reopen exception %@: %@", exception.name, exception.reason);
                    @throw;
                }
            }];
        fprintf(stderr, "appkit-ls: pid=%d reopen observer registration complete\n", getpid());
    }
    fprintf(stderr, "appkit-ls: pid=%d registration complete\n", getpid());
}

static void PearLSHandleReopen(void)
{
    NSApplication *app = [NSApplication sharedApplication];
    if ([app respondsToSelector:@selector(activateIgnoringOtherApps:)])
        [app activateIgnoringOtherApps:YES];
    NSArray *windows = [app respondsToSelector:@selector(windows)] ? [app windows] : @[];
    BOOL anyMini = NO, anyVisible = NO;
    for (NSWindow *w in windows) {
        @try {
            if ([w respondsToSelector:@selector(isMiniaturized)] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(w, @selector(isMiniaturized))) {
                anyMini = YES;
                if ([w respondsToSelector:@selector(deminiaturize:)])
                    ((void (*)(id, SEL, id))objc_msgSend)(w, @selector(deminiaturize:), nil);
            }
            if ([w isVisible]) anyVisible = YES;
        } @catch (NSException *e) { }
    }
    id delegate = [app delegate];
    /* Without a delegate override AppKit performs its default reopen. */
    BOOL handled = YES;
    if ([delegate respondsToSelector:@selector(applicationShouldHandleReopen:hasVisibleWindows:)]) {
        handled = ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(delegate,
            @selector(applicationShouldHandleReopen:hasVisibleWindows:), app, anyVisible);
    }
    if (!handled || anyVisible || anyMini) return;
    /* Single-window delegates retain their primary window after closing.
     * Prefer that window over an arbitrary hidden panel or a new document. */
    if ([delegate respondsToSelector:@selector(window)]) {
        NSWindow *primary = ((id (*)(id, SEL))objc_msgSend)(delegate, @selector(window));
        if ([primary isKindOfClass:[NSWindow class]] && ([primary styleMask] & 1)) {
            [primary makeKeyAndOrderFront:nil];
            NSLog(@"appkit-ls: reopened primary window %@ visible=%d", [primary title], [primary isVisible]);
            return;
        }
    }
    /* No visible/minimized window: send the usual new-window action. */
    for (NSString *name in @[ @"newDocument:", @"newWindow:", @"newTerminalWindow:", @"newBrowserWindow:" ]) {
        if ([app sendAction:NSSelectorFromString(name) to:nil from:nil]) break;
    }
}

static void PearLSPostWindowDidBecomeKey(NSWindow *w)
{
    /* AppKit posts NSWindowDidBecomeKeyNotification so -performKeyEquivalent:
     * can see Command-key shortcuts held outside the active window. The open
     * backend already invokes the delegate directly; post the public
     * notification so NSApplication's registered handlers (shortcut routing)
     * are reached too. */
    if (!w) return;
    @try {
        [[NSNotificationCenter defaultCenter] postNotificationName:@"NSWindowDidBecomeKeyNotification" object:w];
    } @catch (NSException *e) { }
}

/* Install a +load hook: a timer (scheduled in common modes) does the actual
 * LaunchServices check-in right before the application enters its event loop.
 * Doing work in +load avoids recursion into AppKit while classes load. */
@interface PearLSBootstrap : NSObject @end
@implementation PearLSBootstrap
+ (void)load
{
    /* Defer to -[NSApplication run] via swizzling so no LS check-in happens
     * for processes that never run an AppKit application. */
    Method original = class_getInstanceMethod([NSApplication class], @selector(run));
    if (!original) return;
    IMP originalIMP = method_getImplementation(original);
    IMP replacement = imp_implementationWithBlock(^(NSApplication *app) {
        PearLSRegister();
        fprintf(stderr, "appkit-ls: pid=%d entering application run\n", getpid());
        ((void (*)(id, SEL))originalIMP)(app, @selector(run));
    });
    method_setImplementation(original, replacement);
    fprintf(stderr, "appkit-ls: pid=%d run hook installed\n", getpid());
}
@end
