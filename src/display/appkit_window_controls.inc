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
static CGRect pendingResizeFrame;
static BOOL resizeScheduled;
static void PearRetireSurface(OpenWin *surface);

static void PearNotifyWindowResized(NSWindow *window)
{
    id delegate = [window delegate];
    if ([delegate respondsToSelector:@selector(windowDidResize:)])
        [delegate performSelector:@selector(windowDidResize:) withObject:
            [NSNotification notificationWithName:@"NSWindowDidResizeNotification" object:window]];
}

/* The backing store is a fixed-size mapping. A model-only frame change
 * lets glass grow past the bitmap, clipping newly revealed content. */
void PearSetWindowFrame(NSWindow *window, CGRect frame, BOOL display)
{
    CGRect previous = [window _openFrame];
    OpenWin *surface = OpenWinOf(window, NO);
    BOOL resize = !CGSizeEqualToSize(previous.size, frame.size);
    if (resize && surface && surface->shown) {
        [window pearReplaceFrame:frame zoomed:NO];
        return;
    }
    if (resize && surface) {
        /* Hidden panels get a correctly sized mapping when next ordered in. */
        objc_setAssociatedObject(window, kOpenWinKey, nil, OBJC_ASSOCIATION_RETAIN);
        PearRetireSurface(surface);
        surface = nil;
    }
    [window _openSetFrame:frame];
    if (resize) {
        [[window contentView] setFrame:(CGRect){CGPointZero, frame.size}];
        PearNotifyWindowResized(window);
    }
    if (display && surface && surface->shown) [[window contentView] setNeedsDisplay:YES];
}
static void PearRetireSurface(OpenWin *surface)
{
    surface->shown = NO;
    [sWindows removeObjectForKey:@(surface->win.id)];
    if (surface->cg) CGContextRelease(surface->cg);
    ws_win_release(sConn, &surface->win);
}

/* Edge bits for the eight-direction resize hit zone. */
enum { PearResizeLeft = 1, PearResizeRight = 2, PearResizeTop = 4, PearResizeBottom = 8 };
static int resizeEdges;

static int PearResizeEdgesAt(OpenWin *o, const ws_event *e)
{
    if (!o || !o->shown || !o->win.px) return 0;
    int w = o->win.px->w, h = o->win.px->h, m = 8, edges = 0;
    if (e->x >= 0 && e->x <= m) edges |= PearResizeLeft;
    else if (e->x >= w - m && e->x <= w) edges |= PearResizeRight;
    if (e->y >= 0 && e->y <= 6) edges |= PearResizeTop;
    else if (e->y >= h - m && e->y <= h) edges |= PearResizeBottom;
    return edges;
}

static int PearResizeCursorShape(int edges)
{
    BOOL l = (edges & PearResizeLeft) != 0, r = (edges & PearResizeRight) != 0;
    BOOL t = (edges & PearResizeTop) != 0, b = (edges & PearResizeBottom) != 0;
    if ((l && t) || (r && b)) return 6;     /* NW-SE */
    if ((r && t) || (l && b)) return 7;     /* NE-SW */
    if (l || r) return 4;                   /* left-right */
    if (t || b) return 5;                   /* up-down */
    return 0;
}

static void PearEndResize(void)
{
    if (resizeGrab && !resizeGrab->shown) PearRetireSurface(resizeGrab);
    resizeGrab = nil;
    resizeScheduled = NO;
    resizeEdges = 0;
    ws_cursor_set_shape(sConn, 0);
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
        /* Lay out clients against the hidden replacement, before publishing it. */
        PearNotifyWindowResized(self);
        /* Content bounds changed; anchor toolbar controls to the new top. */
        extern void PearInstallWindowToolbar(NSWindow *);
        PearInstallWindowToolbar(self);
        /* A replacement surface starts with no slots. Republish the existing
         * view hierarchy before its first paint, including hidden panels. */
        extern void OpenWindowGlassRefresh(NSView *);
        OpenWindowGlassRefresh([self contentView]);
        /* Paint while hidden, then replace the old surface in one server
         * request. Ordering it first and retiring the old surface later lets
         * slow compositing expose both at once, especially for glass panels. */
        OpenWindowDisplay(self);
        const ws_win *windows[] = { &fresh->win, &old->win };
        const int operations[] = { WS_ABOVE, WS_OUT };
        const ws_wid relatives[] = { old->win.id, 0 };
        int swapRC = ws_win_order_list(sConn, windows, operations, relatives, 2);
        if (swapRC) {
            NSLog(@"open: surface swap failed old=%u new=%u rc=%d",
                  old->win.id, fresh->win.id, swapRC);
        } else {
            fresh->shown = YES;
            fresh->mini = NO;
            old->shown = NO;
            if (sKeyWindow == self) {
                int keyRC = ws_win_set_key(sConn, &fresh->win);
                if (keyRC)
                    NSLog(@"open: surface swap focus failed old=%u new=%u rc=%d",
                          old->win.id, fresh->win.id, keyRC);
            }
            if (getenv("OPEN_DEBUG"))
                fprintf(stderr, "open: surface swap old=%u new=%u frame=%.0f,%.0f %.0fx%.0f\n",
                        old->win.id, fresh->win.id, next.origin.x, next.origin.y,
                        next.size.width, next.size.height);
        }
        if (fresh->shown && sKeyWindow == self) {
            /* Keep the old keyboard target until input reaches the new id.
             * Mouse coordinates and focus changes remain surface-specific. */
            fresh->priorKeyIDs = old->priorKeyIDs ?: [NSMutableSet set];
            [fresh->priorKeyIDs addObject:@(old->win.id)];
        }
    }
    if (!fresh || !fresh->shown) {
        objc_setAssociatedObject(self, kOpenWinKey, old, OBJC_ASSOCIATION_RETAIN);
        [self _openSetFrame:before];
        [[self contentView] setFrame:(CGRect){CGPointZero, before.size}];
        if (fresh && fresh->cg) {
            extern void OpenWindowGlassReset(NSWindow *);
            extern void OpenWindowGlassRefresh(NSView *);
            OpenWindowGlassReset(self);
            PearNotifyWindowResized(self);
            OpenWindowGlassRefresh([self contentView]);
            OpenWindowDisplay(self);
        }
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

/* All motion is relative to the initial grab, never the last redraw.  The
 * eight edge/corner zones keep the opposite edge fixed and preserve the
 * content frame's coordinate system (origin lower-left in AppKit). */
static BOOL PearTrackResize(NSWindow *w, OpenWin *o, const ws_event *e)
{
    static CGRect initial;
    static CGPoint start;
    if (!o || !o->tb || !([w styleMask] & 8)) return NO;
    if (e->type == WS_EV_MOUSE_MOVE && !resizeGrab) {
        /* Hover feedback over any edge of a resizable window. */
        ws_cursor_set_shape(sConn, PearResizeCursorShape(PearResizeEdgesAt(o, e)));
        return NO;
    }
    if (e->type == WS_EV_MOUSE_DOWN) {
        if (resizeGrab) PearEndResize();
        if (!(e->buttons & 1)) return NO;
        int edges = PearResizeEdgesAt(o, e);
        if (!edges) return NO;
        [w pearSyncOrigin];
        resizeGrab = o;
        resizeEdges = edges;
        initial = [w _openFrame];
        start = CGPointMake(e->x, e->y);
        ws_cursor_set_shape(sConn, PearResizeCursorShape(edges));
        return YES;
    }
    if (!resizeGrab || resizeGrab->win.id != e->wid) return NO;
    if (e->type != WS_EV_MOUSE_UP && e->type != WS_EV_MOUSE_MOVE) return NO;
    CGRect f = initial;
    CGSize lo = [w minSize], hi = [w maxSize];
    CGFloat loW = MAX(78, lo.width);
    CGFloat loH = MAX(1, lo.height - o->tb);
    CGFloat hiW = hi.width > 0 ? hi.width : sScreenW;
    CGFloat hiH = hi.height > 0 ? hi.height - o->tb : sScreenH;
    CGFloat dx = e->x - start.x, dy = e->y - start.y;
    CGFloat width = f.size.width, height = f.size.height;
    CGFloat x = f.origin.x, y = f.origin.y;
    /* Horizontal. */
    if (resizeEdges & PearResizeLeft) {
        CGFloat right = f.origin.x + f.size.width;
        width = MIN(MAX(width - dx, loW), MIN(hiW, right - 12));
        x = right - width;
    } else if (resizeEdges & PearResizeRight) {
        width = MIN(MAX(width + dx, loW), MIN(hiW, sScreenW - 12 - f.origin.x));
    }
    /* Vertical: AppKit's origin is the bottom edge, so moving the top keeps
     * y fixed while moving the bottom keeps the top edge fixed. */
    if (resizeEdges & PearResizeTop) {
        height = MIN(MAX(height - dy, loH), MIN(hiH, sScreenH - 30 - y));
        y = f.origin.y;
    } else if (resizeEdges & PearResizeBottom) {
        CGFloat top = f.origin.y + f.size.height;
        height = MIN(MAX(height + dy, loH), MIN(hiH, top));
        y = top - height;
    }
    CGRect next = CGRectMake(x, y, width, height);
    if (e->type == WS_EV_MOUSE_MOVE) {
        /* The input thread queues each sample on the main run loop. Drain
         * that batch before allocating and painting a replacement surface.
         * Mouse-up commits synchronously and cancels any deferred paint. */
        pendingResizeFrame = next;
        if (!resizeScheduled) {
            resizeScheduled = YES;
            OpenWin *grab = resizeGrab;
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                if (!resizeScheduled || resizeGrab != grab) return;
                resizeScheduled = NO;
                if (!CGRectEqualToRect(pendingResizeFrame, [w _openFrame]))
                    [w pearReplaceFrame:pendingResizeFrame zoomed:NO];
            });
        }
        return YES;
    }
    CGRect current = [w _openFrame];
    if (!CGRectEqualToRect(next, current))
        [w pearReplaceFrame:next zoomed:NO];
    if (e->type == WS_EV_MOUSE_UP) PearEndResize();
    return YES;
}
