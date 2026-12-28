/*
 * NSGlassEffectView bridge for the open AppKit backend.
 *
 * WindowServer owns the backdrop and rounded-rectangle effect. AppKit only
 * publishes view geometry here and leaves the corresponding backing pixels
 * transparent; the view's ordinary subviews still paint above the glass.
 */
static const void *kOpenGlassSlotKey = &kOpenGlassSlotKey;

static void OpenGlassReleaseSlot(NSWindow *window, OpenWin *openWindow,
                                 uint32_t slot)
{
    if (!window || !openWindow || slot >= 16)
        return;

    ws_win_glass_slot(sConn, &openWindow->win, (int)slot,
                      (ws_rect){0, 0, 0, 0}, 0, 0);
    openWindow->glassSlots &= (uint16_t)~(1u << slot);
}

static CGPoint OpenGlassPointToSuperview(NSView *view, CGPoint point)
{
    CGRect frame = [view frame];
    CGRect bounds = [view bounds];
    CGFloat sx = bounds.size.width != 0
        ? frame.size.width / bounds.size.width : 1;
    CGFloat sy = bounds.size.height != 0
        ? frame.size.height / bounds.size.height : 1;
    CGPoint translated = CGPointMake(
        frame.origin.x + (point.x - bounds.origin.x) * sx,
        frame.origin.y + (point.y - bounds.origin.y) * sy);
    NSView *parent = [view superview];

    if ([view isFlipped] != [parent isFlipped])
        translated.y = frame.origin.y + frame.size.height -
            (translated.y - frame.origin.y);
    return translated;
}

static CGRect OpenGlassRectInWindow(NSView *view, NSView *root,
                                    CGFloat titlebarHeight)
{
    CGRect bounds = [view bounds];
    CGPoint points[4] = {
        CGPointMake(CGRectGetMinX(bounds), CGRectGetMinY(bounds)),
        CGPointMake(CGRectGetMaxX(bounds), CGRectGetMinY(bounds)),
        CGPointMake(CGRectGetMinX(bounds), CGRectGetMaxY(bounds)),
        CGPointMake(CGRectGetMaxX(bounds), CGRectGetMaxY(bounds))
    };

    for (NSView *current = view; current && current != root;
         current = [current superview]) {
        for (NSUInteger i = 0; i < 4; i++)
            points[i] = OpenGlassPointToSuperview(current, points[i]);
    }

    CGFloat minX = points[0].x, maxX = points[0].x;
    CGFloat minY = points[0].y, maxY = points[0].y;
    for (NSUInteger i = 1; i < 4; i++) {
        minX = MIN(minX, points[i].x);
        maxX = MAX(maxX, points[i].x);
        minY = MIN(minY, points[i].y);
        maxY = MAX(maxY, points[i].y);
    }
    CGFloat y = [root isFlipped]
        ? minY : [root bounds].size.height - maxY;
    return CGRectMake(minX, titlebarHeight + y, maxX - minX,
                      maxY - minY);
}

void OpenViewGlassPublish(NSView *view, CGFloat radius, NSInteger style,
                          BOOL remove)
{
    if (!view)
        return;

    NSArray *previous = objc_getAssociatedObject(view, kOpenGlassSlotKey);
    NSWindow *window = [view window];
    OpenWin *openWindow = window ? OpenWinOf(window, YES) : nil;

    if (previous && (!openWindow ||
        [previous[0] unsignedIntValue] != openWindow->win.id)) {
        uint32_t oldID = [previous[0] unsignedIntValue];
        NSWindow *oldWindow = [sWindows objectForKey:@(oldID)];
        OpenWin *oldOpenWindow = oldWindow ? OpenWinOf(oldWindow, NO) : nil;
        /* During backing replacement both IDs map to the same NSWindow.
         * Leave the retiring backing intact and never clear the new slot. */
        if (oldOpenWindow && oldOpenWindow->win.id == oldID)
            OpenGlassReleaseSlot(oldWindow, oldOpenWindow,
                                 [previous[1] unsignedIntValue]);
        objc_setAssociatedObject(view, kOpenGlassSlotKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        previous = nil;
    }

    if (remove || !window || !openWindow) {
        if (previous) {
            NSWindow *oldWindow = [sWindows objectForKey:previous[0]];
            OpenWin *oldOpenWindow = oldWindow ? OpenWinOf(oldWindow, NO) : nil;
            OpenGlassReleaseSlot(oldWindow, oldOpenWindow,
                                 [previous[1] unsignedIntValue]);
            objc_setAssociatedObject(view, kOpenGlassSlotKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    uint32_t slot = previous ? [previous[1] unsignedIntValue] : 16;
    if (slot >= 16) {
        for (uint32_t candidate = 0; candidate < 16; candidate++) {
            if (!(openWindow->glassSlots & (uint16_t)(1u << candidate))) {
                slot = candidate;
                break;
            }
        }
        if (slot >= 16) {
            NSLog(@"open: no free WindowServer glass slot for view %p",
                  (__bridge void *)view);
            return;
        }
        objc_setAssociatedObject(view, kOpenGlassSlotKey,
            @[@(openWindow->win.id), @(slot)],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    NSView *root = [window contentView];
    if (!root || ![view isDescendantOf:root])
        return;
    CGRect rect = OpenGlassRectInWindow(view, root, openWindow->tb);
    ws_rect serverRect = {
        (int)lrint(rect.origin.x), (int)lrint(rect.origin.y),
        (int)lrint(rect.size.width), (int)lrint(rect.size.height)
    };
    if (!isfinite(radius))
        radius = 0;
    CGFloat maxRadius = MIN(MAX(0, rect.size.width),
                            MAX(0, rect.size.height)) * 0.5;
    radius = MIN(MAX(0, radius), maxRadius);
    /* Regular NSGlassEffectView uses the compositor's blurred Liquid Glass
     * material, not its legacy unblurred lens. Clear glass retains the clear
     * lens material until a distinct clear blurred material is available. */
    int mode = style == 1 ? 2 : 9;
    if (ws_win_glass_slot(sConn, &openWindow->win, (int)slot, serverRect,
                          (int)lrint(radius), mode) != 0) {
        NSLog(@"open: WindowServer rejected glass slot %u for window %u",
              slot, openWindow->win.id);
        return;
    }

    openWindow->glassSlots |= (uint16_t)(1u << slot);
    if (getenv("OPEN_GLASS_DEBUG"))
        fprintf(stderr, "open glass: window=%u slot=%u rect=%d,%d %dx%d "
            "radius=%d mode=%d\n", openWindow->win.id, slot,
            serverRect.x, serverRect.y, serverRect.w, serverRect.h,
            (int)lrint(radius), mode);
}

static void OpenGlassRefreshSubtree(NSView *view, BOOL hiddenAncestor)
{
    if (!view)
        return;

    BOOL hidden = hiddenAncestor || [view isHidden];
    SEL radiusSelector = sel_registerName("cornerRadius");
    SEL styleSelector = sel_registerName("style");
    if ([view respondsToSelector:radiusSelector] &&
        [view respondsToSelector:styleSelector]) {
        CGFloat radius = ((CGFloat (*)(id, SEL))objc_msgSend)(
            view, radiusSelector);
        NSInteger style = ((NSInteger (*)(id, SEL))objc_msgSend)(
            view, styleSelector);
        OpenViewGlassPublish(view, radius, style, hidden);
    }

    for (NSView *child in [view subviews])
        OpenGlassRefreshSubtree(child, hidden);
}

void OpenWindowGlassRefresh(NSView *root)
{
    OpenGlassRefreshSubtree(root, NO);
}

void OpenWindowGlassReset(NSWindow *window)
{
    OpenWin *surface = OpenWinOf(window, NO);
    if (!surface)
        return;
    /* A failed swap leaves slots on the old backing, while the views now
     * refer to the replacement's slots. Start the restored layout clean. */
    for (uint32_t slot = 0; slot < 16; slot++) {
        if (surface->glassSlots & (uint16_t)(1u << slot))
            OpenGlassReleaseSlot(window, surface, slot);
    }
}
