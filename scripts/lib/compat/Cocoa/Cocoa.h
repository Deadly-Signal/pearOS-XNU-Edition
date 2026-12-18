#pragma once
#include <CoreText/CoreText.h>
#include <AppKit/AppKit.h>
#include <Foundation/Foundation.h>
#include <Foundation/NSCache.h>
#include <QuartzCore/QuartzCore.h>
#include <string.h>
/* Some open SDK builds hide this declaration behind feature-test macros. */
extern char *strchr(const char *string, int character);
/* Public AppKit/CoreGraphics APIs used by upstream apps but omitted by the
 * smaller PureDarwin headers; their matching framework implementations remain
 * runtime dependencies and are verified after staging. */
extern const CFStringRef kCGColorSpaceGenericLab;
/* The pinned open Security headers omit this certificate property OID even
 * though the matching Security framework exports it. */
extern const CFStringRef kSecOIDX509V1ValidityNotAfter;

/*
 * Open AppKit headers are deliberately smaller than Apple's current SDK. Keep
 * compile-time declarations for selectors used by upstream apps in a separate
 * overlay; this does not claim that the staged AppKit runtime implements them.
 */
typedef NSString *NSToolbarItemIdentifier;
typedef const struct __DCSDictionary *DCSDictionaryRef;
@protocol NSToolbarDelegate
@end
@protocol NSToolbarItemValidation
@end
@protocol NSSearchFieldDelegate
@end
@protocol NSMenuItemValidation
@end
@protocol NSTextViewDelegate
@end
@protocol NSSplitViewDelegate
@end
@protocol NSOutlineViewDataSource
@end
@protocol NSOutlineViewDelegate
@end

@interface NSColor (PearOSAppSDKCompatibility)
+ (instancetype)colorWithWhite:(CGFloat)white alpha:(CGFloat)alpha;
+ (instancetype)colorWithRed:(CGFloat)red green:(CGFloat)green
                        blue:(CGFloat)blue alpha:(CGFloat)alpha;
+ (instancetype)colorWithHue:(CGFloat)hue saturation:(CGFloat)saturation
                  brightness:(CGFloat)brightness alpha:(CGFloat)alpha;
+ (instancetype)systemTealColor;
+ (instancetype)colorWithColorSpace:(NSColorSpace *)space
                          components:(const CGFloat *)components
                               count:(NSInteger)count;
@end

@interface NSTableColumn (PearOSAppSDKCompatibility)
@property (copy) NSString *title;
@property (strong) id sortDescriptorPrototype;
@end

@interface NSWindow (PearOSAppSDKCompatibility)
@property (copy) NSString *subtitle;
@property BOOL restorable;
- (void)layoutIfNeeded;
@end

@interface NSControl (PearOSAppSDKCompatibility)
@property (copy) NSString *identifier;
@property NSControlSize controlSize;
@end

@interface NSObject (PearOSAppSDKCompatibility)
@property BOOL active;
@property BOOL needsDisplay;
@property BOOL collapsed;
@end

@interface CALayer (PearOSAppSDKCompatibility)
@property (copy) NSString *cornerCurve;
@end

#ifndef kCACornerCurveContinuous
#define kCACornerCurveContinuous @"continuous"
#endif

@interface NSView (PearOSAppSDKCompatibility)
@property (getter=isHidden) BOOL hidden;
@property (copy) NSString *identifier;
@end

@interface NSScrollView (PearOSAppSDKCompatibility)
@property BOOL automaticallyAdjustsContentInsets;
@property NSEdgeInsets contentInsets;
@end

typedef NS_ENUM(NSInteger, PearOSAppNSTableViewColumnAutoresizingStyle) {
    NSTableViewUniformColumnAutoresizingStyle = 1
};
@interface NSTableView (PearOSAppSDKCompatibility)
@property NSInteger columnAutoresizingStyle;
@property NSInteger rowSizeStyle;
@property BOOL floatsGroupRows;
- (NSView *)makeViewWithIdentifier:(NSString *)identifier
                             owner:(id)owner;
@end

@interface NSTextView (PearOSAppSDKCompatibility)
@property BOOL usesFindBar;
@end

@interface NSFileHandle (PearOSAppSDKCompatibility)
@property (copy) void (^readabilityHandler)(NSFileHandle *fileHandle);
@end

@interface NSMutableData (PearOSAppSDKCompatibility)
- (NSRange)rangeOfData:(NSData *)data options:(NSUInteger)options
                 range:(NSRange)searchRange;
@end

typedef NS_ENUM(NSInteger, PearOSAppNSToolbarItemGroupSelectionMode) {
    NSToolbarItemGroupSelectionModeSelectOne = 0,
    NSToolbarItemGroupSelectionModeSelectAny = 1,
    NSToolbarItemGroupSelectionModeMomentary = 2
};
@interface NSToolbarItemGroup (PearOSAppSDKCompatibility)
@property NSInteger selectedIndex;
+ (instancetype)groupWithItemIdentifier:(NSToolbarItemIdentifier)identifier
                                  images:(NSArray<NSImage *> *)images
                          selectionMode:(NSInteger)selectionMode
                                 labels:(NSArray<NSString *> *)labels
                                 target:(id)target action:(SEL)action;
+ (instancetype)groupWithItemIdentifier:(NSToolbarItemIdentifier)identifier
                                  titles:(NSArray<NSString *> *)titles
                          selectionMode:(NSInteger)selectionMode
                                 labels:(NSArray<NSString *> *)labels
                                 target:(id)target action:(SEL)action;
@end

@interface NSSplitViewItem (PearOSAppSDKCompatibility)
@property (getter=isCollapsed) BOOL collapsed;
@end

#ifndef NSTableViewNoColumnAutoresizing
#define NSTableViewNoColumnAutoresizing 0
#endif
#ifndef NSTableViewLastColumnOnlyAutoresizingStyle
#define NSTableViewLastColumnOnlyAutoresizingStyle 3
#endif
#ifndef NSToolbarSidebarTrackingSeparatorItemIdentifier
#define NSToolbarSidebarTrackingSeparatorItemIdentifier @"NSToolbarSidebarTrackingSeparatorItemIdentifier"
#endif

#ifndef NSTextAlignmentLeft
#define NSTextAlignmentLeft 0
#define NSTextAlignmentCenter 2
#endif
#ifndef NSTextAlignmentRight
#define NSTextAlignmentRight 1
#endif
#ifndef NSTextAlignmentNatural
#define NSTextAlignmentNatural 4
#endif
#ifndef NSWindingRuleNonZero
#define NSWindingRuleNonZero 0
#endif

@interface NSFont (PearOSAppSDKCompatibility)
+ (instancetype)monospacedDigitSystemFontOfSize:(CGFloat)size
                                          weight:(CGFloat)weight;
@end

@interface NSTableCellView (PearOSAppSDKCompatibility)
@property (copy) NSString *identifier;
@end

@interface NSBitmapImageRep (PearOSAppSDKCompatibility)
@property (strong, readonly) NSColorSpace *colorSpace;
@end

@interface NSTextField (PearOSAppSDKCompatibility)
@property NSLineBreakMode lineBreakMode;
@property NSInteger maximumNumberOfLines;
@end

@protocol NSCollectionViewDataSource
@end
@protocol NSCollectionViewElement
@end
@protocol NSCollectionViewDelegate
@end
@protocol NSCollectionViewDelegateFlowLayout <NSCollectionViewDelegate>
@end
extern NSString *const NSCollectionElementKindSectionHeader;
@class NSCollectionViewLayout;
@interface NSCollectionView (PearOSAppSDKCompatibility)
@property (weak) id<NSCollectionViewDataSource> dataSource;
@property (weak) id delegate;
@property (strong) NSCollectionViewLayout *collectionViewLayout;
- (void)registerClass:(Class)itemClass
 forItemWithIdentifier:(NSString *)identifier;
- (void)registerClass:(Class)viewClass
 forSupplementaryViewOfKind:(NSString *)kind
       withIdentifier:(NSString *)identifier;
- (NSCollectionViewItem *)makeItemWithIdentifier:(NSString *)identifier
                                     forIndexPath:(NSIndexPath *)indexPath;
- (NSView *)makeSupplementaryViewOfKind:(NSString *)kind
                         withIdentifier:(NSString *)identifier
                           forIndexPath:(NSIndexPath *)indexPath;
- (NSSet<NSIndexPath *> *)selectionIndexPaths;
- (NSIndexPath *)indexPathForItem:(NSCollectionViewItem *)item;
- (void)deselectAll:(id)sender;
- (void)reloadData;
@end

#ifndef NSToolbarToggleSidebarItemIdentifier
#define NSToolbarToggleSidebarItemIdentifier @"NSToolbarToggleSidebarItemIdentifier"
#endif

@interface NSImageView (PearOSAppSDKCompatibility)
+ (instancetype)imageViewWithImage:(NSImage *)image;
@property (strong) NSImageSymbolConfiguration *symbolConfiguration;
@property (strong) NSColor *contentTintColor;
@end

@interface NSButton (PearOSAppSDKCompatibility)
@property (getter=isHighlighted, readonly) BOOL highlighted;
@property (strong) NSColor *contentTintColor;
@property (strong) NSImageSymbolConfiguration *symbolConfiguration;
@property BOOL bordered;
@property NSInteger imageScaling;
@end

@interface NSToolbarItem (PearOSAppSDKCompatibility)
@property BOOL bordered;
@end

@interface NSSegmentedControl (PearOSAppSDKCompatibility)
@property (strong) NSColor *selectedSegmentBezelColor;
@end

/* Alias the newer alert-style names to the values used by the open AppKit. */
#ifndef NSAlertStyleWarning
#define NSAlertStyleWarning NSWarningAlertStyle
#define NSAlertStyleInformational NSInformationalAlertStyle
#define NSAlertStyleCritical NSCriticalAlertStyle
#endif

@interface NSString (PearOSAppSDKCompatibility)
- (NSString *)stringByAppendingFormat:(NSString *)format, ...;
@end

typedef NS_ENUM(NSUInteger, PearOSAppNumberFormatterRoundingMode) {
    NSNumberFormatterRoundHalfUp = 6
};
@interface NSNumberFormatter (PearOSAppSDKCompatibility)
@property BOOL usesGroupingSeparator;
@property NSUInteger roundingMode;
@property NSUInteger maximumSignificantDigits;
@property (copy) NSString *exponentSymbol;
@end

@interface NSMenuToolbarItem : NSToolbarItem
@property (strong) NSMenu *menu;
@end

#ifndef NSEdgeInsetsZero
#define NSEdgeInsetsZero ((NSEdgeInsets){ 0, 0, 0, 0 })
#endif
