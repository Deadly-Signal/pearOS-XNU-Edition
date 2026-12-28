/* SPDX-License-Identifier: MIT
 * Shared view-based outline support for the open AppKit implementation.
 *
 * NSOutlineView in the pinned AppKit source currently contains only its
 * geometry/flag accessors.  Finder's source-list sidebar exercises the normal
 * data-source, expansion, row lookup, reuse, selection, and drawing contract;
 * keep that support here as an ABI-safe category rather than modifying the
 * third-party checkout.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSOutlineView.h>
#import <AppKit/NSTableColumn.h>
#import <AppKit/NSScrollView.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>

@interface NSView (PearOutlineCoordinateConversion)
- (NSPoint)convertPoint:(NSPoint)point fromView:(nullable NSView *)view;
@end

@interface NSBezierPath (PearOutlineDrawing)
- (void)fill;
@end

static const void *kPearOutlineStateKey = &kPearOutlineStateKey;
static const void *kPearScrollStyleKey = &kPearScrollStyleKey;

@interface PearOutlineState : NSObject
@property (nonatomic, weak) id dataSource;
@property (nonatomic, weak) id delegate;
@property (nonatomic, strong) NSView *headerView;
@property (nonatomic, strong) NSColor *backgroundColor;
@property (nonatomic, strong) NSMutableSet *expandedItems;
@property (nonatomic, strong) NSMutableArray *items;
@property (nonatomic, strong) NSMutableArray *parents;
@property (nonatomic, strong) NSMutableArray *levels;
@property (nonatomic, strong) NSMutableArray *cells;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<NSView *> *> *reusePool;
@property (nonatomic, strong) NSMutableIndexSet *selectedRows;
@property (nonatomic) NSInteger style;
@property (nonatomic) NSInteger rowSizeStyle;
@property (nonatomic) NSInteger selectionHighlightStyle;
@property (nonatomic) BOOL floatsGroupRows;
@property (nonatomic) BOOL allowsEmptySelection;
@property (nonatomic) BOOL rowsDirty;
@property (nonatomic) SEL doubleAction;
@property (nonatomic, weak) id target;
@property (nonatomic) SEL action;
@property (nonatomic) NSInteger clickedRow;
@property (nonatomic) NSInteger clickedColumn;
@end

@implementation PearOutlineState
- (instancetype)init
{
    self = [super init];
    if (self) {
        _expandedItems = [NSMutableSet set];
        _items = [NSMutableArray array];
        _parents = [NSMutableArray array];
        _levels = [NSMutableArray array];
        _cells = [NSMutableArray array];
        _reusePool = [NSMutableDictionary dictionary];
        _selectedRows = [NSMutableIndexSet indexSet];
        _rowsDirty = YES;
        _clickedRow = -1;
        _clickedColumn = -1;
    }
    return self;
}
@end

static PearOutlineState *PearState(NSOutlineView *view)
{
    PearOutlineState *state = objc_getAssociatedObject(view, kPearOutlineStateKey);
    if (!state) {
        state = [PearOutlineState new];
        objc_setAssociatedObject(view, kPearOutlineStateKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static NSInteger PearChildCount(NSOutlineView *view, id item)
{
    id source = PearState(view).dataSource;
    SEL selector = @selector(outlineView:numberOfChildrenOfItem:);
    if (![source respondsToSelector:selector]) return 0;
    NSInteger count = ((NSInteger (*)(id, SEL, id, id))objc_msgSend)(
        source, selector, view, item);
    return count > 0 ? count : 0;
}

static id PearChildAt(NSOutlineView *view, NSInteger index, id item)
{
    id source = PearState(view).dataSource;
    SEL selector = @selector(outlineView:child:ofItem:);
    if (![source respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL, id, NSInteger, id))objc_msgSend)(
        source, selector, view, index, item);
}

static BOOL PearExpandable(NSOutlineView *view, id item)
{
    PearOutlineState *state = PearState(view);
    SEL selector = @selector(outlineView:isItemExpandable:);
    id source = state.dataSource;
    if ([source respondsToSelector:selector])
        return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
            source, selector, view, item);
    id delegate = state.delegate;
    if ([delegate respondsToSelector:selector])
        return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
            delegate, selector, view, item);
    return PearChildCount(view, item) > 0;
}

static void PearAppendRows(NSOutlineView *view, id item, id parent,
                           NSInteger level, NSHashTable *ancestors)
{
    PearOutlineState *state = PearState(view);
    /* A malformed data source must not recurse forever or allocate unbounded
     * row state while the GUI thread is trying to paint. */
    if (!item || level > 64 || state.items.count >= 10000 ||
        [ancestors containsObject:item])
        return;

    [state.items addObject:item];
    [state.parents addObject:parent ?: [NSNull null]];
    [state.levels addObject:@(level)];

    if (![state.expandedItems containsObject:item] || !PearExpandable(view, item))
        return;

    [ancestors addObject:item];
    NSInteger count = PearChildCount(view, item);
    for (NSInteger index = 0; index < count && state.items.count < 10000; index++) {
        id child = PearChildAt(view, index, item);
        if (child) PearAppendRows(view, child, item, level + 1, ancestors);
    }
    [ancestors removeObject:item];
}

static void PearRebuildRows(NSOutlineView *view)
{
    PearOutlineState *state = PearState(view);
    [state.items removeAllObjects];
    [state.parents removeAllObjects];
    [state.levels removeAllObjects];
    NSHashTable *ancestors = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
    NSInteger count = PearChildCount(view, nil);
    for (NSInteger index = 0; index < count && state.items.count < 10000; index++) {
        id item = PearChildAt(view, index, nil);
        if (item) PearAppendRows(view, item, nil, 0, ancestors);
    }
    state.rowsDirty = NO;
    CGFloat rowHeight = view.rowHeight > 0 ? view.rowHeight : 24;
    CGFloat viewportHeight = view.superview
        ? view.superview.bounds.size.height : view.bounds.size.height;
    CGFloat contentHeight = MAX(viewportHeight, state.items.count * rowHeight);
    NSRect frame = view.frame;
    if (fabs(frame.size.height - contentHeight) > 0.5) {
        /* A scroll view uses the document view's frame to establish its
         * scrollable extent; keep the full row model reachable as it grows. */
        frame.size.height = contentHeight;
        [view setFrame:frame];
    }
    NSIndexSet *selection = [state.selectedRows copy];
    NSUInteger selected = selection.firstIndex;
    while (selected != NSNotFound) {
        if (selected >= state.items.count)
            [state.selectedRows removeIndex:selected];
        selected = [selection indexGreaterThanIndex:selected];
    }
}

static void PearRecycleCells(NSOutlineView *view)
{
    PearOutlineState *state = PearState(view);
    for (id candidate in state.cells) {
        if (candidate == [NSNull null] || ![candidate isKindOfClass:[NSView class]])
            continue;
        NSView *cell = candidate;
        NSString *identifier = nil;
        SEL getIdentifier = @selector(identifier);
        if ([cell respondsToSelector:getIdentifier])
            identifier = ((id (*)(id, SEL))objc_msgSend)(cell, getIdentifier);
        if (identifier.length) {
            NSMutableArray *pool = state.reusePool[identifier];
            if (!pool) {
                pool = [NSMutableArray array];
                state.reusePool[identifier] = pool;
            }
            [pool addObject:cell];
        }
        [cell removeFromSuperview];
    }
    [state.cells removeAllObjects];
}

@interface NSOutlineView (PearOutlineCompatibility)
@property (nullable, strong) NSView *headerView;
@property NSInteger style;
@property NSInteger rowSizeStyle;
@property BOOL floatsGroupRows;
@property (nullable, strong) NSColor *backgroundColor;
@property NSInteger selectionHighlightStyle;
@property BOOL allowsEmptySelection;
@property (nullable, weak) id dataSource;
@property (nullable, weak) id delegate;
@property (readonly) NSInteger numberOfRows;
@property (readonly) NSInteger selectedRow;
@property SEL doubleAction;
@property (readonly) NSInteger clickedRow;
@property (readonly) NSInteger clickedColumn;
@property (readonly, copy) NSIndexSet *selectedRowIndexes;
- (void)reloadData;
- (void)expandItem:(nullable id)item;
- (void)expandItem:(nullable id)item expandChildren:(BOOL)expandChildren;
- (void)collapseItem:(nullable id)item;
- (void)collapseItem:(nullable id)item collapseChildren:(BOOL)collapseChildren;
- (nullable id)itemAtRow:(NSInteger)row;
- (NSInteger)rowForItem:(nullable id)item;
- (nullable id)parentForItem:(nullable id)item;
- (NSInteger)levelForRow:(NSInteger)row;
- (NSInteger)levelForItem:(nullable id)item;
- (BOOL)isExpandable:(nullable id)item;
- (BOOL)isItemExpanded:(nullable id)item;
- (void)selectRowIndexes:(NSIndexSet *)indexes byExtendingSelection:(BOOL)extend;
- (void)deselectAll:(nullable id)sender;
- (nullable NSView *)makeViewWithIdentifier:(NSString *)identifier owner:(nullable id)owner;
@end

@implementation NSOutlineView (PearOutlineCompatibility)

- (BOOL)isFlipped
{
    /* Table rows are indexed from the top in AppKit. A flipped document view
     * keeps row zero visible at the initial scroll position as the outline
     * grows beyond its clip view. */
    return YES;
}

- (SEL)doubleAction { return PearState(self).doubleAction; }
- (void)setDoubleAction:(SEL)action { PearState(self).doubleAction = action; }
/* View-based outlines have no action cell in the pinned core. Keep their
 * target/action independently instead of silently sending setters to nil. */
- (id)target { return PearState(self).target; }
- (void)setTarget:(id)target { PearState(self).target = target; }
- (SEL)action { return PearState(self).action; }
- (void)setAction:(SEL)action { PearState(self).action = action; }
- (NSInteger)clickedRow { return PearState(self).clickedRow; }
- (NSInteger)clickedColumn { return PearState(self).clickedColumn; }

- (NSView *)headerView { return PearState(self).headerView; }
- (void)setHeaderView:(NSView *)view
{
    PearState(self).headerView = view;
    [self setNeedsDisplay:YES];
}
- (NSInteger)style { return PearState(self).style; }
- (void)setStyle:(NSInteger)value { PearState(self).style = value; [self setNeedsDisplay:YES]; }
- (NSInteger)rowSizeStyle { return PearState(self).rowSizeStyle; }
- (void)setRowSizeStyle:(NSInteger)value { PearState(self).rowSizeStyle = value; [self setNeedsDisplay:YES]; }
- (BOOL)floatsGroupRows { return PearState(self).floatsGroupRows; }
- (void)setFloatsGroupRows:(BOOL)value { PearState(self).floatsGroupRows = value; }
- (NSColor *)backgroundColor { return PearState(self).backgroundColor; }
- (void)setBackgroundColor:(NSColor *)color
{
    PearState(self).backgroundColor = color;
    [self setNeedsDisplay:YES];
}
- (NSInteger)selectionHighlightStyle { return PearState(self).selectionHighlightStyle; }
- (void)setSelectionHighlightStyle:(NSInteger)value
{
    PearState(self).selectionHighlightStyle = value;
    [self setNeedsDisplay:YES];
}
- (BOOL)allowsEmptySelection { return PearState(self).allowsEmptySelection; }
- (void)setAllowsEmptySelection:(BOOL)value { PearState(self).allowsEmptySelection = value; }
- (id)dataSource { return PearState(self).dataSource; }
- (void)setDataSource:(id)source { PearState(self).dataSource = source; [self reloadData]; }
- (id)delegate { return PearState(self).delegate; }
- (void)setDelegate:(id)delegate { PearState(self).delegate = delegate; [self reloadData]; }

- (NSInteger)numberOfRows
{
    PearOutlineState *state = PearState(self);
    if (state.rowsDirty) PearRebuildRows(self);
    return (NSInteger)state.items.count;
}

- (id)itemAtRow:(NSInteger)row
{
    if (row < 0 || row >= self.numberOfRows) return nil;
    return PearState(self).items[(NSUInteger)row];
}

- (NSInteger)rowForItem:(id)item
{
    if (!item) return -1;
    PearOutlineState *state = PearState(self);
    if (state.rowsDirty) PearRebuildRows(self);
    NSUInteger index = [state.items indexOfObjectIdenticalTo:item];
    return index == NSNotFound ? -1 : (NSInteger)index;
}

- (id)parentForItem:(id)item
{
    NSInteger row = [self rowForItem:item];
    if (row < 0) return nil;
    id parent = PearState(self).parents[(NSUInteger)row];
    return parent == [NSNull null] ? nil : parent;
}

- (NSInteger)levelForRow:(NSInteger)row
{
    if (row < 0 || row >= self.numberOfRows) return -1;
    return [PearState(self).levels[(NSUInteger)row] integerValue];
}

- (NSInteger)levelForItem:(id)item { return [self levelForRow:[self rowForItem:item]]; }
- (BOOL)isExpandable:(id)item { return PearExpandable(self, item); }
- (BOOL)isItemExpanded:(id)item { return item && [PearState(self).expandedItems containsObject:item]; }
- (NSInteger)selectedRow { return (NSInteger)PearState(self).selectedRows.firstIndex; }
- (NSIndexSet *)selectedRowIndexes { return [PearState(self).selectedRows copy]; }

- (void)reloadData
{
    PearOutlineState *state = PearState(self);
    PearRecycleCells(self);
    state.rowsDirty = YES;
    [self setNeedsDisplay:YES];
}

- (void)expandItem:(id)item { [self expandItem:item expandChildren:NO]; }
- (void)expandItem:(id)item expandChildren:(BOOL)expandChildren
{
    PearOutlineState *state = PearState(self);
    if (!item) {
        NSInteger count = PearChildCount(self, nil);
        for (NSInteger index = 0; index < count; index++)
            [self expandItem:PearChildAt(self, index, nil) expandChildren:expandChildren];
        return;
    }
    if (!PearExpandable(self, item)) return;
    [state.expandedItems addObject:item];
    if (expandChildren) {
        NSInteger count = PearChildCount(self, item);
        for (NSInteger index = 0; index < count; index++)
            [self expandItem:PearChildAt(self, index, item) expandChildren:YES];
    }
    [self reloadData];
}
- (void)collapseItem:(id)item { [self collapseItem:item collapseChildren:NO]; }
- (void)collapseItem:(id)item collapseChildren:(BOOL)collapseChildren
{
    PearOutlineState *state = PearState(self);
    if (!item) {
        [state.expandedItems removeAllObjects];
    } else {
        [state.expandedItems removeObject:item];
        if (collapseChildren) {
            NSInteger count = PearChildCount(self, item);
            for (NSInteger index = 0; index < count; index++)
                [self collapseItem:PearChildAt(self, index, item) collapseChildren:YES];
        }
    }
    [self reloadData];
}

- (NSView *)makeViewWithIdentifier:(NSString *)identifier owner:(id)owner
{
    (void)owner;
    NSMutableArray<NSView *> *pool = PearState(self).reusePool[identifier];
    NSView *view = pool.lastObject;
    if (view) [pool removeLastObject];
    return view;
}

- (void)_pearNotifySelectionDidChange
{
    NSNotification *notification = [NSNotification
        notificationWithName:@"NSOutlineViewSelectionDidChangeNotification"
                      object:self];
    id delegate = PearState(self).delegate;
    SEL selector = @selector(outlineViewSelectionDidChange:);
    if ([delegate respondsToSelector:selector])
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, selector, notification);
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"NSOutlineViewSelectionDidChangeNotification"
                      object:self];
}

- (void)selectRowIndexes:(NSIndexSet *)indexes byExtendingSelection:(BOOL)extend
{
    PearOutlineState *state = PearState(self);
    if (state.rowsDirty) PearRebuildRows(self);
    NSMutableIndexSet *selection = extend
        ? [state.selectedRows mutableCopy] : [NSMutableIndexSet indexSet];
    NSUInteger index = indexes.firstIndex;
    while (index != NSNotFound) {
        if (index < state.items.count) [selection addIndex:index];
        index = [indexes indexGreaterThanIndex:index];
    }
    if (!selection.count && !state.allowsEmptySelection) return;
    if ([selection isEqualToIndexSet:state.selectedRows]) return;
    state.selectedRows = selection;
    [self setNeedsDisplay:YES];
    [self _pearNotifySelectionDidChange];
}

- (void)deselectAll:(id)sender
{
    (void)sender;
    PearOutlineState *state = PearState(self);
    if (!state.allowsEmptySelection || !state.selectedRows.count) return;
    state.selectedRows = [NSMutableIndexSet indexSet];
    [self setNeedsDisplay:YES];
    [self _pearNotifySelectionDidChange];
}

- (void)drawRect:(CGRect)dirty
{
    (void)dirty;
    PearOutlineState *state = PearState(self);
    if (state.rowsDirty) PearRebuildRows(self);

    CGRect bounds = [self bounds];
    NSColor *background = state.backgroundColor;
    if (background) {
        [background setFill];
        NSRectFill(bounds);
    }

    NSUInteger rowCount = state.items.count;
    while (state.cells.count < rowCount) [state.cells addObject:[NSNull null]];
    while (state.cells.count > rowCount) {
        id extra = state.cells.lastObject;
        if (extra != [NSNull null]) [extra removeFromSuperview];
        [state.cells removeLastObject];
    }

    CGFloat rowHeight = self.rowHeight > 0 ? self.rowHeight : 24;
    /* Source-list sidebars inset their rows from the leading edge the way
     * the pearOS reference Finder does (icon 28 pt from the window edge
     * including the material inset). Plain
     * outline views keep the historical flush layout. */
    CGFloat leadingInset = state.style == 3 ? 16.0 : 0.0;   /* NSTableViewStyleSourceList = 3 in this SDK */
    id delegate = state.delegate;
    SEL viewSelector = @selector(outlineView:viewForTableColumn:item:);
    NSTableColumn *column = self.outlineTableColumn ?: self.tableColumns.firstObject;
    for (NSUInteger row = 0; row < rowCount; row++) {
        CGFloat y = [self isFlipped]
            ? bounds.origin.y + row * rowHeight
            : CGRectGetMaxY(bounds) - (row + 1) * rowHeight;
        CGRect rowFrame = CGRectMake(bounds.origin.x, y, bounds.size.width,
                                     rowHeight);
        /* Real table views materialize only visible rows. Apart from avoiding
         * needless cell construction, this keeps off-screen cell drawing code
         * from running until its row is actually scrolled into view. */
        if (!CGRectIntersectsRect(rowFrame, dirty)) continue;
        if ([state.selectedRows containsIndex:row]) {
            [[NSColor colorWithCalibratedWhite:0.55 alpha:0.24] setFill];
            if (leadingInset > 0) {
                /* Keep the full-height highlight inside the row on both
                 * axes so its corners survive clipping at the viewport edge. */
                CGFloat pillHeight = rowHeight - 4.0;
                CGFloat pillY = CGRectGetMinY(rowFrame) + 2.0;
                CGFloat pillRight = CGRectGetMaxX(rowFrame);
                if ([self.superview isKindOfClass:[NSClipView class]])
                    pillRight = CGRectGetMinX(rowFrame) + MIN(rowFrame.size.width,
                        ((NSClipView *)self.superview).bounds.size.width);
                CGFloat pillX = CGRectGetMinX(rowFrame) + leadingInset - 8;
                CGRect pill = CGRectMake(pillX, pillY, pillRight - pillX - 8, pillHeight);
                /* Source lists use a rounded selection inside the sidebar,
                 * not the square selection used by ordinary outline views. */
                if (pill.size.width > 0 && pill.size.height > 0) {
                    CGFloat radius = MIN(6.0, pill.size.height / 2.0);
                    [[NSBezierPath bezierPathWithRoundedRect:pill
                                                   xRadius:radius
                                                   yRadius:radius] fill];
                }
            } else {
                NSRectFill(CGRectInset(rowFrame, 4, 2));
            }
        }

        id cell = state.cells[row];
        if (cell == [NSNull null] && [delegate respondsToSelector:viewSelector]) {
            cell = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
                delegate, viewSelector, self, column, state.items[row]);
            if (cell) {
                state.cells[row] = cell;
                if ([cell isKindOfClass:[NSView class]] && [cell superview] != self)
                    [self addSubview:cell];
            }
        }
        if (![cell isKindOfClass:[NSView class]]) continue;

        CGFloat width = bounds.size.width;
        if (column && column.width > 0 && column.width < width) width = column.width;
        [(NSView *)cell setFrame:CGRectMake(bounds.origin.x + leadingInset, y,
                                            MAX(0.0, width - leadingInset),
                                            rowHeight)];
        SEL layoutSelector = @selector(layout);
        if ([cell respondsToSelector:layoutSelector])
            ((void (*)(id, SEL))objc_msgSend)(cell, layoutSelector);
    }
    [state.reusePool removeAllObjects];
}

- (void)mouseDown:(NSEvent *)event
{
    /* Convert through every ancestor's frame and bounds. A scroll view moves
     * its document by changing bounds.origin, so subtracting frame origins
     * alone selects the wrong row after the first scroll. */
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    CGRect bounds = self.bounds;
    if (!CGRectContainsPoint(bounds, point)) return;
    CGFloat rowHeight = self.rowHeight > 0 ? self.rowHeight : 24;
    NSInteger row = [self isFlipped]
        ? (NSInteger)((point.y - CGRectGetMinY(bounds)) / rowHeight)
        : (NSInteger)((CGRectGetMaxY(bounds) - point.y) / rowHeight);
    id item = [self itemAtRow:row];
    PearOutlineState *state = PearState(self);
    state.clickedRow = item ? row : -1;
    state.clickedColumn = -1;
    if (!item) return;
    CGFloat columnX = bounds.origin.x;
    NSInteger columnIndex = 0;
    for (NSTableColumn *column in self.tableColumns) {
        if (point.x >= columnX && point.x < columnX + column.width) {
            state.clickedColumn = columnIndex;
            break;
        }
        columnX += column.width;
        ++columnIndex;
    }

    id delegate = PearState(self).delegate;
    SEL shouldSelect = @selector(outlineView:shouldSelectItem:);
    if ([delegate respondsToSelector:shouldSelect] &&
        !((BOOL (*)(id, SEL, id, id))objc_msgSend)(
            delegate, shouldSelect, self, item))
        return;
    [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
        byExtendingSelection:NO];
    /* Selection notifications precede target/action, and the clicked row is
     * available to handlers even when the selection delegate changes focus. */
    SEL action = event.clickCount == 2 ? state.doubleAction : self.action;
    if (action) [self sendAction:action to:self.target];
}

@end

@interface NSScrollView (PearScrollStyleCompatibility)
@property NSInteger scrollerStyle;
@end

@implementation NSScrollView (PearScrollStyleCompatibility)
- (NSInteger)scrollerStyle
{
    return [objc_getAssociatedObject(self, kPearScrollStyleKey) integerValue];
}
- (void)setScrollerStyle:(NSInteger)style
{
    NSNumber *value = @(style);
    objc_setAssociatedObject(self, kPearScrollStyleKey, value,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
@end
