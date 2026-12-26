/* SPDX-License-Identifier: MIT
 * Item-based NSBrowser support for the open AppKit backend.
 *
 * Keep the compatibility state out of the pinned AppKit class layout. Finder's
 * column browser is delegate driven, so each visible column is derived from
 * the selected item in the preceding column and can be rebuilt independently.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSBrowser.h>
#import <AppKit/NSScrollView.h>
#import <AppKit/NSClipView.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>

@interface NSBrowser (PearBrowserCompatibilityAPI)
@property (nullable, weak) id delegate;
@property (readonly) NSInteger lastColumn;
@property (readonly) NSInteger selectedColumn;
@property BOOL hasHorizontalScroller;
@property BOOL allowsMultipleSelection;
- (void)loadColumnZero;
- (void)addColumn;
- (void)setLastColumn:(NSInteger)column;
- (void)selectRow:(NSInteger)row inColumn:(NSInteger)column;
@end

@interface NSView (PearBrowserViewAPI)
- (void)scrollToPoint:(NSPoint)point;
- (void)reflectScrolledClipView:(NSClipView *)clipView;
- (NSPoint)convertPoint:(NSPoint)point fromView:(nullable NSView *)view;
- (NSRect)convertRect:(NSRect)rect toView:(nullable NSView *)view;
@end

@interface NSAttributedString (PearBrowserDrawingAPI)
- (NSString *)string;
- (NSDictionary *)attributesAtIndex:(NSUInteger)index
                      effectiveRange:(NSRangePointer)range;
@end

@interface NSString (PearBrowserStringDrawingAPI)
- (void)drawInRect:(NSRect)rect withAttributes:(NSDictionary *)attributes;
@end

static const void *PearBrowserStateKey = &PearBrowserStateKey;
/* NSBrowser's column width is the full pitch, including its 11 pt resize
 * gutter. Keep the gutter in the pitch so scrolling and hit testing use the
 * native geometry, but reserve it from row contents. */
static const CGFloat PearBrowserColumnDividerWidth = 12.0;

@interface PearBrowserState : NSObject
@property (nonatomic, weak) id delegate;
@property (nonatomic, weak) id target;
@property (nonatomic) SEL doubleAction;
@property (nonatomic) NSInteger resizingType;
@property (nonatomic) CGFloat columnWidth;
@property (nonatomic) CGFloat rowHeight;
@property (nonatomic) NSInteger clickedRow;
@property (nonatomic) NSInteger clickedColumn;
@property (nonatomic) NSInteger selectedColumn;
@property (nonatomic, strong) NSMutableArray<NSArray *> *columns;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *selectedRows;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSView *documentView;
@property (nonatomic, strong) NSMutableSet<NSIndexPath *> *selectionPaths;
@end

@implementation PearBrowserState
- (instancetype)init
{
    self = [super init];
    if (self) {
        _columnWidth = 200.0;
        _rowHeight = 20.0;
        _clickedRow = -1;
        _clickedColumn = -1;
        _selectedColumn = -1;
        _columns = [NSMutableArray array];
        _selectedRows = [NSMutableArray array];
        _selectionPaths = [NSMutableSet set];
    }
    return self;
}
@end

static PearBrowserState *PearBrowserGetState(NSBrowser *browser)
{
    PearBrowserState *state = objc_getAssociatedObject(browser, PearBrowserStateKey);
    if (!state) {
        state = [PearBrowserState new];
        objc_setAssociatedObject(browser, PearBrowserStateKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static id PearBrowserRoot(NSBrowser *browser)
{
    id delegate = PearBrowserGetState(browser).delegate;
    SEL selector = @selector(rootItemForBrowser:);
    if ([delegate respondsToSelector:selector])
        return ((id (*)(id, SEL, id))objc_msgSend)(delegate, selector, browser);
    return nil;
}

static NSInteger PearBrowserChildCount(NSBrowser *browser, id item)
{
    id delegate = PearBrowserGetState(browser).delegate;
    SEL selector = @selector(browser:numberOfChildrenOfItem:);
    if ([delegate respondsToSelector:selector])
        return MAX(0, ((NSInteger (*)(id, SEL, id, id))objc_msgSend)(
            delegate, selector, browser, item));

    return 0;
}

static id PearBrowserChild(NSBrowser *browser, NSInteger index, id item)
{
    id delegate = PearBrowserGetState(browser).delegate;
    SEL selector = @selector(browser:child:ofItem:);
    if (![delegate respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL, id, NSInteger, id))objc_msgSend)(
        delegate, selector, browser, index, item);
}

static BOOL PearBrowserIsLeaf(NSBrowser *browser, id item)
{
    id delegate = PearBrowserGetState(browser).delegate;
    SEL selector = @selector(browser:isLeafItem:);
    if ([delegate respondsToSelector:selector])
        return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
            delegate, selector, browser, item);
    return PearBrowserChildCount(browser, item) == 0;
}

static NSArray *PearBrowserChildren(NSBrowser *browser, id parent)
{
    NSInteger count = PearBrowserChildCount(browser, parent);
    /* Bound delegate output so a faulty provider cannot monopolize the UI. */
    count = MIN(count, 10000);
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (NSInteger index = 0; index < count; ++index) {
        id child = PearBrowserChild(browser, index, parent);
        [items addObject:child ?: [NSNull null]];
    }
    return items;
}

static id PearBrowserSelectedItem(NSBrowser *browser, NSInteger column)
{
    PearBrowserState *state = PearBrowserGetState(browser);
    if (column < 0 || column >= (NSInteger)state.columns.count) return nil;
    NSInteger row = [state.selectedRows[(NSUInteger)column] integerValue];
    NSArray *items = state.columns[(NSUInteger)column];
    return row >= 0 && row < (NSInteger)items.count ? items[(NSUInteger)row] : nil;
}

static void PearBrowserSetDocumentSize(NSBrowser *browser)
{
    PearBrowserState *state = PearBrowserGetState(browser);
    CGFloat pitch = MAX(1.0, state.columnWidth);
    NSInteger count = MAX(1, (NSInteger)state.columns.count);
    NSRect frame = NSMakeRect(0, 0, pitch * count, MAX(1.0, browser.bounds.size.height));
    [state.documentView setFrame:frame];
    [state.documentView setNeedsDisplay:YES];
}

/* The open Foundation attributed-string class has no drawing implementation.
 * Render its plain string through AppKit's NSString/CoreText drawing category,
 * retaining the first run's font and foreground colour when available. */
static void PearBrowserDrawValue(id value, NSRect rect, NSColor *fallbackColor)
{
    NSString *string = nil;
    NSDictionary *attributes = nil;
    if ([value isKindOfClass:[NSAttributedString class]]) {
        NSAttributedString *attributed = value;
        SEL stringSelector = @selector(string);
        if ([attributed respondsToSelector:stringSelector])
            string = ((id (*)(id, SEL))objc_msgSend)(attributed, stringSelector);
        SEL attributesSelector = @selector(attributesAtIndex:effectiveRange:);
        if (string.length && [attributed respondsToSelector:attributesSelector])
            attributes = ((id (*)(id, SEL, NSUInteger, NSRangePointer))objc_msgSend)(
                attributed, attributesSelector, 0, NULL);
    } else if ([value isKindOfClass:[NSString class]]) {
        string = value;
    }
    if (![string isKindOfClass:[NSString class]] || !string.length) return;

    NSMutableDictionary *drawingAttributes = [NSMutableDictionary dictionary];
    id font = attributes[NSFontAttributeName];
    id color = attributes[NSForegroundColorAttributeName];
    drawingAttributes[NSFontAttributeName] =
        [font isKindOfClass:[NSFont class]] ? font : [NSFont systemFontOfSize:13];
    drawingAttributes[NSForegroundColorAttributeName] =
        [color isKindOfClass:[NSColor class]] ? color : fallbackColor;
    SEL drawSelector = @selector(drawInRect:withAttributes:);
    if ([string respondsToSelector:drawSelector])
        ((void (*)(id, SEL, NSRect, id))objc_msgSend)(
            string, drawSelector, rect, drawingAttributes);
}

static void PearBrowserRebuildColumn(NSBrowser *browser, NSInteger column)
{
    PearBrowserState *state = PearBrowserGetState(browser);
    if (column < 0 || column >= 256) return;

    id parent = column == 0 ? PearBrowserRoot(browser)
                            : PearBrowserSelectedItem(browser, column - 1);
    while ((NSInteger)state.columns.count <= column) {
        [state.columns addObject:@[]];
        [state.selectedRows addObject:@(-1)];
    }
    state.columns[(NSUInteger)column] = PearBrowserChildren(browser, parent);
    if ([state.selectedRows[(NSUInteger)column] integerValue] >=
        (NSInteger)[state.columns[(NSUInteger)column] count])
        state.selectedRows[(NSUInteger)column] = @(-1);
    while ((NSInteger)state.columns.count > column + 1) {
        [state.columns removeLastObject];
        [state.selectedRows removeLastObject];
    }
    state.selectedColumn = -1;
    for (NSInteger index = 0; index < (NSInteger)state.selectedRows.count; ++index)
        if ([state.selectedRows[(NSUInteger)index] integerValue] >= 0)
            state.selectedColumn = index;
    [browser setLastColumn:(NSInteger)state.columns.count - 1];
    PearBrowserSetDocumentSize(browser);
}

static void PearBrowserRebuildPath(NSBrowser *browser, NSIndexPath *path)
{
    PearBrowserState *state = PearBrowserGetState(browser);
    if (!state.columns.count) PearBrowserRebuildColumn(browser, 0);
    if (!path) return;
    NSUInteger length = MIN(path.length, 255);
    for (NSUInteger column = 0; column < length; ++column) {
        PearBrowserRebuildColumn(browser, (NSInteger)column);
        NSUInteger row = [path indexAtPosition:column];
        NSArray *items = state.columns[column];
        if (row >= items.count) break;
        state.selectedRows[column] = @(row);
        state.selectedColumn = (NSInteger)column;
    }
    if (length) PearBrowserRebuildColumn(browser, (NSInteger)length);
}

@interface PearBrowserDocumentView : NSView
@property (nonatomic, weak) NSBrowser *browser;
@end

@implementation PearBrowserDocumentView
- (BOOL)isFlipped { return YES; }

- (void)drawRect:(NSRect)dirty
{
    (void)dirty;
    NSBrowser *browser = self.browser;
    if (!browser) return;
    PearBrowserState *state = PearBrowserGetState(browser);
    CGFloat width = MAX(1.0, state.columnWidth);
    CGFloat height = MAX(1.0, state.rowHeight);
    NSColor *text = [NSColor blackColor];
    NSColor *selected = [NSColor colorWithCalibratedRed:0.20 green:0.48 blue:0.88 alpha:0.9];
    for (NSInteger column = 0; column < (NSInteger)state.columns.count; ++column) {
        CGFloat x = column * width;
        NSArray *items = state.columns[(NSUInteger)column];
        NSInteger selectedRow = [state.selectedRows[(NSUInteger)column] integerValue];
        for (NSInteger row = 0; row < (NSInteger)items.count; ++row) {
            NSRect rowFrame = NSMakeRect(x + 1, row * height,
                MAX(1.0, width - PearBrowserColumnDividerWidth - 2), height);
            id item = items[(NSUInteger)row];
            id delegate = state.delegate;
            if (row == selectedRow) {
                [selected setFill];
                NSRectFill(NSInsetRect(rowFrame, 2, 1));
            }
            if (item == [NSNull null]) continue;
            SEL viewSelector = @selector(browser:viewForItem:);
            if ([delegate respondsToSelector:viewSelector]) {
                NSView *rowView = ((id (*)(id, SEL, id, id))objc_msgSend)(
                    delegate, viewSelector, browser, item);
                if ([rowView isKindOfClass:[NSView class]]) {
                    [rowView setFrame:NSInsetRect(rowFrame, 5, 0)];
                    if (rowView.superview != self) [self addSubview:rowView];
                    continue;
                }
            }
            SEL valueSelector = @selector(browser:objectValueForItem:);
            id value = [delegate respondsToSelector:valueSelector]
                ? ((id (*)(id, SEL, id, id))objc_msgSend)(
                    delegate, valueSelector, browser, item)
                : [item description];
            NSRect textRect = NSInsetRect(rowFrame, 8, 2);
            PearBrowserDrawValue(value, textRect, text);
            if (!PearBrowserIsLeaf(browser, item)) {
                NSDictionary *attributes = @{
                    NSFontAttributeName: [NSFont systemFontOfSize:12],
                    NSForegroundColorAttributeName: text
                };
                [@"›" drawInRect:NSMakeRect(x + width - 20, row * height + 2, 14, height - 4)
                  withAttributes:attributes];
            }
        }
        /* Match AppKit's full-width column gutter: Finder uses a 245 pt pitch
         * made from a 234 pt item area and an 11 pt divider/resize handle. */
        [[NSColor colorWithCalibratedWhite:0.95 alpha:1] setFill];
        NSRectFill(NSMakeRect(x + width - PearBrowserColumnDividerWidth, 0,
            PearBrowserColumnDividerWidth, self.bounds.size.height));
    }
}

- (void)mouseDown:(NSEvent *)event
{
    NSBrowser *browser = self.browser;
    if (!browser) return;
    PearBrowserState *state = PearBrowserGetState(browser);
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat width = MAX(1.0, state.columnWidth);
    CGFloat height = MAX(1.0, state.rowHeight);
    NSInteger column = (NSInteger)(point.x / width);
    NSInteger row = (NSInteger)(point.y / height);
    if (column < 0 || column >= (NSInteger)state.columns.count) return;
    NSArray *items = state.columns[(NSUInteger)column];
    if (row < 0 || row >= (NSInteger)items.count) return;

    id delegate = state.delegate;
    NSIndexSet *proposed = [NSIndexSet indexSetWithIndex:(NSUInteger)row];
    SEL filterSelector = @selector(browser:selectionIndexesForProposedSelection:inColumn:);
    if ([delegate respondsToSelector:filterSelector]) {
        NSIndexSet *filtered = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
            delegate, filterSelector, browser, proposed, column);
        if (![filtered containsIndex:(NSUInteger)row]) return;
    }
    state.clickedColumn = column;
    state.clickedRow = row;
    state.selectedRows[(NSUInteger)column] = @(row);
    while ((NSInteger)state.columns.count > column + 1) {
        [state.columns removeLastObject];
        [state.selectedRows removeLastObject];
    }
    state.selectedColumn = column;
    PearBrowserRebuildColumn(browser, column + 1);
    state.selectionPaths = [NSMutableSet set];
    NSUInteger indexes[256];
    for (NSInteger i = 0; i <= column; ++i)
        indexes[i] = [state.selectedRows[(NSUInteger)i] unsignedIntegerValue];
    NSIndexPath *path = [NSIndexPath indexPathWithIndexes:indexes length:(NSUInteger)column + 1];
    [state.selectionPaths addObject:path];
    [self setNeedsDisplay:YES];
    SEL changed = @selector(browserSelectionDidChange:);
    if ([delegate respondsToSelector:changed])
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, changed, browser);

    if (event.clickCount == 2 && state.doubleAction && state.target) {
        SEL send = @selector(sendAction:to:);
        if ([browser respondsToSelector:send])
            ((BOOL (*)(id, SEL, SEL, id))objc_msgSend)(
                browser, send, state.doubleAction, state.target);
        else if ([state.target respondsToSelector:state.doubleAction])
            ((void (*)(id, SEL, id))objc_msgSend)(state.target, state.doubleAction, browser);
    }
}
@end

@implementation NSBrowser (PearBrowserCompatibility)
- (id)delegate { return PearBrowserGetState(self).delegate; }
- (void)setDelegate:(id)delegate
{
    PearBrowserState *state = PearBrowserGetState(self);
    state.delegate = delegate;
    if (!state.scrollView) {
        state.scrollView = [[NSScrollView alloc] initWithFrame:self.bounds];
        state.scrollView.hasHorizontalScroller = self.hasHorizontalScroller;
        state.scrollView.hasVerticalScroller = NO;
        state.documentView = [[PearBrowserDocumentView alloc] initWithFrame:self.bounds];
        ((PearBrowserDocumentView *)state.documentView).browser = self;
        state.scrollView.documentView = state.documentView;
        [self addSubview:state.scrollView];
        PearBrowserSetDocumentSize(self);
    }
    if (state.columns.count) PearBrowserRebuildColumn(self, 0);
}
- (NSInteger)lastColumn { return (NSInteger)PearBrowserGetState(self).columns.count - 1; }
- (NSInteger)selectedColumn { return PearBrowserGetState(self).selectedColumn; }
- (NSInteger)clickedColumn { return PearBrowserGetState(self).clickedColumn; }
- (NSInteger)clickedRow { return PearBrowserGetState(self).clickedRow; }
- (NSInteger)columnResizingType { return PearBrowserGetState(self).resizingType; }
- (void)setColumnResizingType:(NSInteger)value { PearBrowserGetState(self).resizingType = value; }
- (CGFloat)defaultColumnWidth { return PearBrowserGetState(self).columnWidth; }
- (void)setDefaultColumnWidth:(CGFloat)value
{
    if (value <= 0 || !isfinite(value)) return;
    PearBrowserGetState(self).columnWidth = value;
    PearBrowserSetDocumentSize(self);
    [self setNeedsDisplay:YES];
}
- (CGFloat)rowHeight { return PearBrowserGetState(self).rowHeight; }
- (void)setRowHeight:(CGFloat)value
{
    if (value <= 0 || !isfinite(value)) return;
    PearBrowserGetState(self).rowHeight = value;
    [PearBrowserGetState(self).documentView setNeedsDisplay:YES];
}
- (id)target { return PearBrowserGetState(self).target; }
- (void)setTarget:(id)target { PearBrowserGetState(self).target = target; }
- (SEL)doubleAction { return PearBrowserGetState(self).doubleAction; }
- (void)setDoubleAction:(SEL)action { PearBrowserGetState(self).doubleAction = action; }
- (NSArray<NSIndexPath *> *)selectionIndexPaths
{
    return [PearBrowserGetState(self).selectionPaths allObjects];
}
- (void)setSelectionIndexPaths:(NSArray<NSIndexPath *> *)paths
{
    PearBrowserState *state = PearBrowserGetState(self);
    [state.selectionPaths removeAllObjects];
    for (NSIndexPath *path in paths) {
        if (![path isKindOfClass:[NSIndexPath class]] || !path.length) continue;
        PearBrowserRebuildPath(self, path);
        [state.selectionPaths addObject:path];
    }
    [state.documentView setNeedsDisplay:YES];
}
- (id)itemAtIndexPath:(NSIndexPath *)path
{
    if (!path.length) return nil;
    PearBrowserState *state = PearBrowserGetState(self);
    NSUInteger column = path.length - 1;
    if (column >= state.columns.count) return nil;
    NSUInteger row = [path indexAtPosition:column];
    NSArray *items = state.columns[column];
    return row < items.count && items[row] != [NSNull null] ? items[row] : nil;
}
- (id)itemAtRow:(NSInteger)row inColumn:(NSInteger)column
{
    PearBrowserState *state = PearBrowserGetState(self);
    if (column < 0 || column >= (NSInteger)state.columns.count ||
        row < 0 || row >= (NSInteger)[state.columns[(NSUInteger)column] count]) return nil;
    id item = state.columns[(NSUInteger)column][(NSUInteger)row];
    return item == [NSNull null] ? nil : item;
}
- (id)parentForItemsInColumn:(NSInteger)column
{
    return column <= 0 ? PearBrowserRoot(self) : PearBrowserSelectedItem(self, column - 1);
}
- (NSRect)frameOfRow:(NSInteger)row inColumn:(NSInteger)column
{
    PearBrowserState *state = PearBrowserGetState(self);
    if (column < 0 || column >= (NSInteger)state.columns.count ||
        row < 0 || row >= (NSInteger)[state.columns[(NSUInteger)column] count])
        return NSZeroRect;
    NSRect documentRect = NSMakeRect(column * state.columnWidth,
        row * state.rowHeight,
        MAX(1.0, state.columnWidth - PearBrowserColumnDividerWidth),
        state.rowHeight);
    return [state.documentView convertRect:documentRect toView:self];
}
- (void)loadColumnZero
{
    PearBrowserState *state = PearBrowserGetState(self);
    [state.columns removeAllObjects];
    [state.selectedRows removeAllObjects];
    [state.selectionPaths removeAllObjects];
    state.selectedColumn = -1;
    PearBrowserRebuildColumn(self, 0);
    [state.documentView setNeedsDisplay:YES];
}
- (void)reloadColumn:(NSInteger)column
{
    PearBrowserRebuildColumn(self, column);
    [PearBrowserGetState(self).documentView setNeedsDisplay:YES];
}
- (void)addColumn { PearBrowserRebuildColumn(self, (NSInteger)PearBrowserGetState(self).columns.count); }
- (void)setLastColumn:(NSInteger)column
{
    PearBrowserState *state = PearBrowserGetState(self);
    if (column < -1) column = -1;
    while ((NSInteger)state.columns.count > column + 1) {
        [state.columns removeLastObject];
        [state.selectedRows removeLastObject];
    }
    PearBrowserSetDocumentSize(self);
}
- (void)selectRow:(NSInteger)row inColumn:(NSInteger)column
{
    PearBrowserState *state = PearBrowserGetState(self);
    if (column < 0 || column >= (NSInteger)state.columns.count ||
        row < 0 || row >= (NSInteger)[state.columns[(NSUInteger)column] count]) return;
    state.selectedRows[(NSUInteger)column] = @(row);
    state.selectedColumn = column;
    PearBrowserRebuildColumn(self, column + 1);
    [state.documentView setNeedsDisplay:YES];
}
- (void)scrollColumnToVisible:(NSInteger)column
{
    PearBrowserState *state = PearBrowserGetState(self);
    if (!state.scrollView || column < 0) return;
    NSView *clip = state.scrollView.contentView;
    if (!clip || ![clip respondsToSelector:@selector(bounds)] ||
        ![clip respondsToSelector:@selector(setBounds:)]) return;
    NSRect clipBounds = clip.bounds;
    NSRect documentFrame = state.documentView.frame;
    CGFloat right = (column + 1) * state.columnWidth;
    CGFloat maxX = MAX(0, documentFrame.size.width - clipBounds.size.width);
    CGFloat x = MIN(maxX, MAX(0, right - clipBounds.size.width));
    clipBounds.origin.x = x;
    /* NSClipView's scrollToPoint: is absent in this AppKit build. setBounds:
     * is implemented by NSView and drives the clip/document coordinate space. */
    clip.bounds = clipBounds;
    [clip setNeedsDisplay:YES];
    SEL reflect = @selector(reflectScrolledClipView:);
    if ([state.scrollView respondsToSelector:reflect])
        ((void (*)(id, SEL, id))objc_msgSend)(state.scrollView, reflect, clip);
}
- (void)resizeSubviewsWithOldSize:(NSSize)oldSize
{
    (void)oldSize;
    PearBrowserState *state = PearBrowserGetState(self);
    [state.scrollView setFrame:self.bounds];
    PearBrowserSetDocumentSize(self);
}
@end
