/* Included by OpenBackend.m to share the window map and its owning connection. */
#include "sls_msgids.h"
#include <unistd.h>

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
@end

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
- (void)deminiaturize:(id)sender { if ([self isMiniaturized]) [self makeKeyAndOrderFront:nil]; }
- (void)performMiniaturize:(id)sender
{
    OpenWin *o = OpenWinOf(self, NO);
    if (!o || !o->shown || !([self styleMask] & 4)) return;
    /* Dock supplies a bundle path even when process lookup is unavailable. */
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
    o->mini = YES;
    [self orderOut:nil];
}
- (void)miniaturize:(id)sender { [self performMiniaturize:sender]; }
- (void)performZoom:(id)sender
{
    OpenWin *old = OpenWinOf(self, NO);
    if (!old || !old->shown || !([self styleMask] & 8)) return;
    [self pearSyncOrigin];
    CGRect before = [self _openFrame];
    CGRect next = old->zoomed ? old->normal :
        CGRectMake(0, 0, sScreenW, sScreenH - 30 - old->tb);
    /* ShapeWindow alone cannot resize a client's shared memory mapping.
     * Prepare a replacement backing before retiring the visible window. */
    [self _openSetFrame:next];
    objc_setAssociatedObject(self, kOpenWinKey, nil, OBJC_ASSOCIATION_RETAIN);
    OpenWin *fresh = OpenWinOf(self, YES);
    if (fresh && fresh->cg) {
        fresh->zoomed = !old->zoomed;
        fresh->normal = before;
        [[self contentView] setFrame:(CGRect){CGPointZero, next.size}];
        id delegate = [self delegate];
        if ([delegate respondsToSelector:@selector(windowDidResize:)])
            [delegate performSelector:@selector(windowDidResize:) withObject:
                [NSNotification notificationWithName:@"NSWindowDidResizeNotification" object:self]];
        OpenWindowOrderFront(self);
    }
    if (!fresh || !fresh->shown) {
        objc_setAssociatedObject(self, kOpenWinKey, old, OBJC_ASSOCIATION_RETAIN);
        [self _openSetFrame:before];
        [[self contentView] setFrame:(CGRect){CGPointZero, before.size}];
        if (!fresh) return;
        old = fresh;
    }
    old->shown = NO;
    [sWindows removeObjectForKey:@(old->win.id)];
    if (old->cg) CGContextRelease(old->cg);
    ws_win_release(sConn, &old->win);
}
- (void)zoom:(id)sender { [self performZoom:sender]; }
@end
