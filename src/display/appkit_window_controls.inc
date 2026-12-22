/* Included by OpenBackend.m to share the window map and its owning connection. */
#include "sls_msgids.h"
#include "pear_dock_client.h"
#include <unistd.h>

/* Resolve a WindowServer window id (from CoreDock SelectWindow) back to its
 * NSWindow so AppKit can deminiaturize it. Exported to appkit_launchservices. */
@interface NSWindow (PearMiniatureDecl) - (BOOL)isMiniaturized; - (void)deminiaturize:(id)sender; @end

NSWindow *PearOpenWindowForServerID(uint32_t wid)
{
    for (NSNumber *k in [sWindows keyEnumerator]) {
        NSWindow *candidate = [sWindows objectForKey:k];
        OpenWin *o = candidate ? OpenWinOf(candidate, NO) : nil;
        if (o && o->win.id == wid) return candidate;
    }
    return nil;
}

static void PearDockRestoreWindow(uint32_t wid, void *context)
{
    (void)context;
    NSWindow *w = PearOpenWindowForServerID(wid);
    if (w) { [w deminiaturize:nil]; return; }
    /* If Dock cannot map the window id, restore a miniaturized window of
     * this application so the minimized tile still returns to the screen. */
    for (NSNumber *k in [sWindows keyEnumerator]) {
        NSWindow *candidate = [sWindows objectForKey:k];
        if (candidate.isMiniaturized) [candidate deminiaturize:nil];
    }
}

static int OpenBeginDrag(OpenWin *o, const ws_event *e)
{
    /* Replaying queued window-local deltas after a move counts movement
     * twice. Give the server the original grab point and let it track it. */
    uint8_t request[0x34] = {0};
    float point[] = { e->x, e->y };
    ws_raw_header(request, sizeof request, SLS_MSG_PackagesDragWindowRelativeToMouse);
    memcpy(request + 0x20, &o->win.id, 4);
    memcpy(request + 0x24, point, sizeof point);
    return ws_raw_simple(sConn, request, sizeof request);
}

@interface NSWindow (PearFrame)
- (void)_openSetFrame:(CGRect)frame;
- (CGSize)minSize;
- (CGSize)maxSize;
- (void)pearReplaceFrame:(CGRect)next zoomed:(BOOL)zoomed;
@end

/* WindowServer targets the original id until the last button is up, even
 * when its surface is ordered out. Keep only that surface and the latest
 * visible one; intermediate frames can be retired immediately. */
static OpenWin *resizeGrab;
static void PearRetireSurface(OpenWin *surface)
{
    surface->shown = NO;
    [sWindows removeObjectForKey:@(surface->win.id)];
    if (surface->cg) CGContextRelease(surface->cg);
    ws_win_release(sConn, &surface->win);
}

static void PearEndResize(void)
{
    if (resizeGrab && !resizeGrab->shown) PearRetireSurface(resizeGrab);
    resizeGrab = nil;
}

@implementation NSWindow (PearControls)
- (void)pearSyncOrigin
{
    OpenWin *o = OpenWinOf(self, NO);
    ws_rect r;
    if (!o || ws_win_get_bounds(sConn, &o->win, &r)) return;
    CGRect f = [self _openFrame];
    f.origin = CGPointMake(r.x, sScreenH - r.y - r.h);
    [self _openSetFrame:f];
}

- (BOOL)isMiniaturized { OpenWin *o = OpenWinOf(self, NO); return o && o->mini; }
- (void)deminiaturize:(id)sender
{
    OpenWin *o = OpenWinOf(self, NO);
    if (!o || !o->mini) return;
    o->mini = NO;
    [self makeKeyAndOrderFront:sender];
}
- (void)performMiniaturize:(id)sender
{
    OpenWin *o = OpenWinOf(self, NO);
    if (!o || !o->shown || !([self styleMask] & 4)) return;
    /* Register with the Dock once and install the SelectWindow restore
     * callback; the Dock tile carries this application's icon and path. */
    PearDockSetRestoreCallback(PearDockRestoreWindow, NULL);
    NSString *title = [self title] ?: @"Window";
    if (!PearDockMinimizeWindow(o->win.id, [title UTF8String], true)) {
        /* Fall back to the distributed notification reopen path if the Dock
         * is not reachable (unit tests or an image without Dock). */
        static id observer;
        if (!observer) observer = [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:@"com.wsbsd.dock.reopen" object:nil queue:nil
            usingBlock:^(NSNotification *note) {
                NSDictionary *info = [note userInfo];
                int pid = [info[@"pid"] intValue];
                if (pid ? pid != getpid() : ![info[@"path"] isEqual:[[NSBundle mainBundle] bundlePath]]) return;
                for (NSWindow *w in [[sWindows objectEnumerator] allObjects])
                    [w deminiaturize:nil];
            }];
    }
    o->mini = YES;
    [self orderOut:nil];
}
- (void)miniaturize:(id)sender { [self performMiniaturize:sender]; }
- (void)performZoom:(id)sender
{
    OpenWin *old = OpenWinOf(self, NO);
    if (!old || !old->shown || !([self styleMask] & 8)) return;
    [self pearSyncOrigin];
    CGRect next = old->zoomed ? old->normal :
        CGRectMake(0, 0, sScreenW, sScreenH - 30 - old->tb);
    [self pearReplaceFrame:next zoomed:!old->zoomed];
}
- (void)pearReplaceFrame:(CGRect)next zoomed:(BOOL)zoomed
{
    OpenWin *old = OpenWinOf(self, NO);
    CGRect before = [self _openFrame];
    /* ShapeWindow alone cannot resize a client's shared memory mapping.
     * Prepare a replacement backing before retiring the visible window. */
    [self _openSetFrame:next];
    objc_setAssociatedObject(self, kOpenWinKey, nil, OBJC_ASSOCIATION_RETAIN);
    OpenWin *fresh = OpenWinOf(self, YES);
    if (fresh && fresh->cg) {
        fresh->zoomed = zoomed;
        fresh->normal = before;
        [[self contentView] setFrame:(CGRect){CGPointZero, [self _openFrame].size}];
        id delegate = [self delegate];
        if ([delegate respondsToSelector:@selector(windowDidResize:)])
            [delegate performSelector:@selector(windowDidResize:) withObject:
                [NSNotification notificationWithName:@"NSWindowDidResizeNotification" object:self]];
        /* Content bounds changed; anchor toolbar controls to the new top. */
        extern void PearInstallWindowToolbar(NSWindow *);
        PearInstallWindowToolbar(self);
        OpenWindowOrderFront(self);
    }
    if (!fresh || !fresh->shown) {
        objc_setAssociatedObject(self, kOpenWinKey, old, OBJC_ASSOCIATION_RETAIN);
        [self _openSetFrame:before];
        [[self contentView] setFrame:(CGRect){CGPointZero, before.size}];
        if (!fresh) return;
        old = fresh;
    }
    if (old == resizeGrab) {
        ws_win_order(sConn, &old->win, WS_OUT, 0);
        old->shown = NO;
    } else {
        PearRetireSurface(old);
    }
}
- (void)zoom:(id)sender { [self performZoom:sender]; }
@end

/* All motion is relative to the initial grab, never the last redraw. */
static BOOL PearTrackResize(NSWindow *w, OpenWin *o, const ws_event *e)
{
    static CGRect initial;
    static CGPoint start;
    if (e->type == WS_EV_MOUSE_DOWN && resizeGrab) PearEndResize();
    if (!o || !o->tb || !([w styleMask] & 8)) return NO;
    if (e->type == WS_EV_MOUSE_DOWN) {
        if (!(e->buttons & 1) || e->x < o->win.px->w - 12 || e->y < o->win.px->h - 12)
            return NO;
        [w pearSyncOrigin];
        resizeGrab = o;
        initial = [w _openFrame];
        start = CGPointMake(e->x, e->y);
        return YES;
    }
    if (!resizeGrab || resizeGrab->win.id != e->wid) return NO;
    if (e->type != WS_EV_MOUSE_UP && e->type != WS_EV_MOUSE_MOVE) return NO;
    CGRect f = initial;
    CGSize lo = [w minSize], hi = [w maxSize];
    CGFloat top = CGRectGetMaxY(f);
    /* Constrain the moving corner, keeping the opposite corner fixed. */
    CGFloat width = MIN(sScreenW - f.origin.x - 12, MIN(hi.width,
        MAX(MAX(78, lo.width), f.size.width + e->x - start.x)));
    CGFloat height = MIN(top, MIN(hi.height - o->tb,
        MAX(MAX(1, lo.height - o->tb), f.size.height + e->y - start.y)));
    CGSize current = [w _openFrame].size;
    if (width > 0 && height > 0 && (width != current.width || height != current.height))
        [w pearReplaceFrame:CGRectMake(f.origin.x, top - height, width, height) zoomed:NO];
    if (e->type == WS_EV_MOUSE_UP) PearEndResize();
    return YES;
}
