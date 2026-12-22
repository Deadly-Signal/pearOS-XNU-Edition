/* SPDX-License-Identifier: MIT
 * Shared NSToolbar presentation for the open AppKit window backend.
 *
 * NSToolbar currently models its identifiers and delegate-created items but
 * NSWindow does not install a toolbar view.  Keep window attachment, sizing,
 * and the common item controls in this compatibility layer so applications do
 * not need Finder-specific toolbar code.
 */
#import <AppKit/AppKit.h>
#import <AppKit/NSToolbar.h>
#import <AppKit/NSToolbarItem.h>
#import <AppKit/NSToolbarItemGroup.h>
#import <AppKit/NSButton.h>
#import <AppKit/NSPopUpButton.h>
#import <AppKit/NSSearchToolbarItem.h>
#import <objc/message.h>
#import <objc/runtime.h>

extern void OpenWindowDisplay(NSWindow *window);

static const void *kPearToolbarHostKey = &kPearToolbarHostKey;
static const void *kPearToolbarButtonItemKey = &kPearToolbarButtonItemKey;
static const void *kPearToolbarButtonIndexKey = &kPearToolbarButtonIndexKey;
static const void *kPearToolbarItemsReadyKey = &kPearToolbarItemsReadyKey;

@interface PearToolbarHost : NSView
@property (nonatomic, strong) NSToolbar *toolbar;
- (void)reloadToolbarItems;
- (void)layoutToolbarItems;
- (void)activateToolbarItem:(NSButton *)button;
@end

static id PearToolbarValue(id object, SEL selector)
{
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static void PearInvokeToolbarItem(id item, NSInteger index)
{
    id target = PearToolbarValue(item, @selector(target));
    SEL action = NULL;
    if ([item respondsToSelector:@selector(action)])
        action = ((SEL (*)(id, SEL))objc_msgSend)(item, @selector(action));
    if (target && action && [target respondsToSelector:action]) {
        ((void (*)(id, SEL, id))objc_msgSend)(target, action, item);
        return;
    }

    /* Some toolbar delegates attach the target/action to a view item (not the
     * NSToolbarItem). Preserve that action when presenting a shared button. */
    NSView *view = PearToolbarValue(item, @selector(view));
    SEL setSegment = @selector(setSelectedSegment:);
    if (index >= 0 && [view respondsToSelector:setSegment])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(view, setSegment, index);
    target = PearToolbarValue(view, @selector(target));
    if ([view respondsToSelector:@selector(action)])
        action = ((SEL (*)(id, SEL))objc_msgSend)(view, @selector(action));
    if (target && action && [target respondsToSelector:action])
        ((void (*)(id, SEL, id))objc_msgSend)(target, action, view);
}

@implementation PearToolbarHost {
    NSMutableArray<NSView *> *_toolbarControls;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self) _toolbarControls = [NSMutableArray array];
    return self;
}

- (void)setToolbar:(NSToolbar *)toolbar
{
    if (_toolbar == toolbar) return;
    _toolbar = toolbar;
    [self reloadToolbarItems];
}

- (void)reloadToolbarItems
{
    for (NSView *view in _toolbarControls) [view removeFromSuperview];
    [_toolbarControls removeAllObjects];
    if (!_toolbar) return;

    id rawItems = PearToolbarValue(_toolbar, @selector(items));
    NSArray<NSToolbarItem *> *items = [rawItems isKindOfClass:[NSArray class]]
        ? rawItems : @[];
    for (NSToolbarItem *item in items) {
        NSString *itemID = item.itemIdentifier ?: @"";
        if ([itemID containsString:@"FlexibleSpaceItemIdentifier"] ||
            [itemID isEqualToString:@"NSToolbarFlexibleSpaceItem"])
            continue;
        if ([itemID containsString:@"SpaceItemIdentifier"] ||
            [itemID isEqualToString:@"NSToolbarSpaceItem"])
            continue;

        Class groupClass = NSClassFromString(@"NSToolbarItemGroup");
        if (groupClass && [item isKindOfClass:groupClass]) {
            NSArray *subitems = PearToolbarValue(item, @selector(subitems));
            NSInteger count = (NSInteger)[subitems count];
            for (NSInteger index = 0; index < count; index++) {
                NSToolbarItem *subitem = subitems[(NSUInteger)index];
                NSString *title = subitem.label ?: @"";
                if ([title hasPrefix:@"as "]) title = [title substringFromIndex:3];
                NSButton *button = [self _newButtonWithTitle:title item:item index:index];
                [_toolbarControls addObject:button];
                [self addSubview:button];
            }
            continue;
        }

        NSView *view = item.view;
        Class searchClass = NSClassFromString(@"NSSearchToolbarItem");
        if (searchClass && [item isKindOfClass:searchClass]) {
            view = PearToolbarValue(item, @selector(searchField));
            if (view) {
                [_toolbarControls addObject:view];
                [self addSubview:view];
                continue;
            }
        }
        Class popupClass = NSClassFromString(@"NSPopUpButton");
        if (view && popupClass && [view isKindOfClass:popupClass]) {
            SEL setTitle = @selector(setTitle:);
            if ([view respondsToSelector:setTitle])
                ((void (*)(id, SEL, id))objc_msgSend)(view, setTitle, item.label);
            [_toolbarControls addObject:view];
            [self addSubview:view];
            continue;
        }
        if ([view isKindOfClass:[NSButton class]]) {
            NSButton *button = (NSButton *)view;
            if (!button.title.length) button.title = item.label;
            [_toolbarControls addObject:button];
            [self addSubview:button];
            continue;
        }

        if ([itemID containsString:@"BACK"] && view &&
            [view respondsToSelector:@selector(segmentCount)]) {
            NSInteger count = ((NSInteger (*)(id, SEL))objc_msgSend)(
                view, @selector(segmentCount));
            for (NSInteger index = 0; index < count; index++) {
                NSButton *button = [self _newButtonWithTitle:
                    (index == 0 ? @"Back" : @"Forward") item:item index:index];
                [_toolbarControls addObject:button];
                [self addSubview:button];
            }
            continue;
        }

        /* The open backend does not draw image-only toolbar button cells yet.
         * A labelled native button keeps the item visible and actionable
         * instead of letting a non-rendering image leave a blank toolbar slot. */
        NSButton *button = [self _newButtonWithTitle:item.label item:item index:-1];
        [_toolbarControls addObject:button];
        [self addSubview:button];
    }
    [self layoutToolbarItems];
}

- (NSButton *)_newButtonWithTitle:(NSString *)title item:(NSToolbarItem *)item
                            index:(NSInteger)index
{
    NSButton *button = [[NSButton alloc] initWithFrame:NSZeroRect];
    button.title = title.length ? title : item.label;
    button.target = self;
    button.action = @selector(activateToolbarItem:);
    button.enabled = item.isEnabled;
    objc_setAssociatedObject(button, kPearToolbarButtonItemKey, item,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(button, kPearToolbarButtonIndexKey, @(index),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSView *view = item.view;
    SEL segmentEnabled = @selector(isEnabledForSegment:);
    if (index >= 0 && [view respondsToSelector:segmentEnabled]) {
        BOOL enabled = ((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(
            view, segmentEnabled, index);
        button.enabled = item.isEnabled && enabled;
    }
    return button;
}

- (void)layoutToolbarItems
{
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    CGFloat x = 10;
    CGFloat y = floor((height - 34) / 2);
    for (NSView *view in _toolbarControls) {
        CGFloat itemWidth = 68;
        if ([view isKindOfClass:[NSButton class]]) {
            NSButton *button = (NSButton *)view;
            id item = objc_getAssociatedObject(button, kPearToolbarButtonItemKey);
            NSArray *subitems = PearToolbarValue(item, @selector(subitems));
            if (subitems.count > 1) {
                itemWidth = subitems.count == 2 ? 46 : 48;
            } else {
                NSString *identifier = PearToolbarValue(item, @selector(itemIdentifier));
                NSString *label = button.title;
                if ([identifier containsString:@"SRCH"]) itemWidth = 190;
                else if ([label isEqualToString:@"Back/Forward"]) itemWidth = 92;
                else if ([label isEqualToString:@"Group"] ||
                         [label isEqualToString:@"Action"]) itemWidth = 78;
                else if (label.length > 7) itemWidth = 84;
                else itemWidth = 64;
            }
        } else {
            itemWidth = 190; /* search field or an open pop-up control */
        }
        if (x + itemWidth > width - 8) itemWidth = MAX(32, width - x - 8);
        [view setFrame:NSMakeRect(x, y, itemWidth, 34)];
        x += itemWidth + 7;
    }
}

- (void)setFrame:(NSRect)newFrame
{
    [super setFrame:newFrame];
    [self layoutToolbarItems];
}

- (void)drawRect:(NSRect)dirty
{
    (void)dirty;
    [[NSColor colorWithCalibratedWhite:0.12 alpha:0.96] setFill];
    NSRectFill(self.bounds);
    [[NSColor colorWithCalibratedWhite:0.65 alpha:0.18] setFill];
    NSRectFill(NSMakeRect(0, 0, self.bounds.size.width, 1));
}

- (void)activateToolbarItem:(NSButton *)button
{
    id item = objc_getAssociatedObject(button, kPearToolbarButtonItemKey);
    NSInteger index = [objc_getAssociatedObject(button, kPearToolbarButtonIndexKey)
        integerValue];
    if (index >= 0 && [item respondsToSelector:@selector(setSelectedIndex:)])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            item, @selector(setSelectedIndex:), index);
    PearInvokeToolbarItem(item, index);
    [self setNeedsDisplay:YES];
}

@end

static void PearBuildToolbarItems(NSToolbar *toolbar)
{
    if (!toolbar || [objc_getAssociatedObject(toolbar, kPearToolbarItemsReadyKey) boolValue])
        return;
    SEL itemsSelector = @selector(items);
    NSArray *items = [toolbar respondsToSelector:itemsSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(toolbar, itemsSelector) : @[];
    id delegate = PearToolbarValue(toolbar, @selector(delegate));
    SEL defaultsSelector = @selector(toolbarDefaultItemIdentifiers:);
    if (items.count == 0 && [delegate respondsToSelector:defaultsSelector]) {
        NSArray *identifiers = ((id (*)(id, SEL, id))objc_msgSend)(
            delegate, defaultsSelector, toolbar);
        SEL insertSelector = @selector(insertItemWithItemIdentifier:atIndex:);
        for (NSString *identifier in identifiers) {
            if ([toolbar respondsToSelector:insertSelector])
                ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(
                    toolbar, insertSelector, identifier, (NSInteger)items.count);
            items = [toolbar respondsToSelector:itemsSelector]
                ? ((id (*)(id, SEL))objc_msgSend)(toolbar, itemsSelector) : @[];
        }
    }
    objc_setAssociatedObject(toolbar, kPearToolbarItemsReadyKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void PearInstallWindowToolbar(NSWindow *window)
{
    if (!window) return;
    NSToolbar *toolbar = PearToolbarValue(window, @selector(toolbar));
    NSView *content = PearToolbarValue(window, @selector(contentView));
    PearToolbarHost *host = objc_getAssociatedObject(window, kPearToolbarHostKey);
    if (!toolbar || !content) {
        [host removeFromSuperview];
        return;
    }

    PearBuildToolbarItems(toolbar);
    if (!host) {
        host = [[PearToolbarHost alloc] initWithFrame:NSZeroRect];
        objc_setAssociatedObject(window, kPearToolbarHostKey, host,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    host.toolbar = toolbar;
    if (host.superview != content) {
        [host removeFromSuperview];
        [content addSubview:host];
    }
    CGFloat height = MIN((CGFloat)52, content.bounds.size.height);
    CGFloat y = [content isFlipped] ? 0 : content.bounds.size.height - height;
    host.frame = NSMakeRect(0, y, content.bounds.size.width, height);
    [host layoutToolbarItems];
    [host setNeedsDisplay:YES];
    OpenWindowDisplay(window);
}
