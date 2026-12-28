/*
 * Narrow declarations missing from the pinned PureDarwin public AppKit
 * headers. The implementations, where present, remain in the staged AppKit.
 */
#import <AppKit/AppKit.h>

extern NSString *const NSStrikethroughStyleAttributeName;

/* Declare the floating-point width explicitly: an implicit C declaration
 * passes an integer argument in the wrong register on x86-64. */
extern void NSFrameRectWithWidth(NSRect rect, CGFloat width);

@protocol NSTextViewDelegate <NSObject>
@optional
- (void)textDidChange:(NSNotification *)notification;
@end

@protocol NSDraggingInfo <NSObject>
- (NSPasteboard *)draggingPasteboard;
@end

typedef NSUInteger NSDragOperation;
enum { NSDragOperationNone = 0, NSDragOperationCopy = 1 };

#ifndef NSCommandKeyMask
#define NSCapsLockKeyMask NSEventModifierFlagCapsLock
#define NSShiftKeyMask NSEventModifierFlagShift
#define NSControlKeyMask NSEventModifierFlagControl
#define NSAlternateKeyMask NSEventModifierFlagOption
#define NSCommandKeyMask NSEventModifierFlagCommand
#endif

#ifndef NSTitledWindowMask
#define NSTitledWindowMask NSWindowStyleMaskTitled
#define NSClosableWindowMask NSWindowStyleMaskClosable
#define NSMiniaturizableWindowMask NSWindowStyleMaskMiniaturizable
#define NSResizableWindowMask NSWindowStyleMaskResizable
#define NSUtilityWindowMask (1UL << 4)
#endif

#ifndef NSOKButton
#define NSOKButton 1
#define NSAlertFirstButtonReturn 1000
#endif

#ifndef NSOnState
#define NSOnState 1
#define NSOffState 0
#endif

#ifndef NSRoundedBezelStyle
#define NSRoundedBezelStyle 1
#endif
#ifndef NSSwitchButton
#define NSSwitchButton 3
#endif
#ifndef NSControlSizeSmall
#define NSControlSizeSmall 1
#endif

#ifndef NSCalibratedRGBColorSpace
#define NSCalibratedRGBColorSpace @"NSCalibratedRGBColorSpace"
#endif

#ifndef NSCenterTextAlignment
#define NSCenterTextAlignment NSTextAlignmentCenter
#endif

#ifndef NSCompositeSourceOver
#define NSCompositeSourceOver 2
#define NSCompositeCopy 1
#endif

#ifndef NSWindowBelow
#define NSWindowOut 0
#define NSWindowAbove 1
#define NSWindowBelow (-1)
#endif

#ifndef NSStringPboardType
#define NSStringPboardType NSPasteboardTypeString
#define NSFilenamesPboardType @"NSFilenamesPboardType"
#endif

#ifndef NSUpArrowFunctionKey
#define NSUpArrowFunctionKey 0xF700
#define NSDownArrowFunctionKey 0xF701
#define NSLeftArrowFunctionKey 0xF702
#define NSRightArrowFunctionKey 0xF703
#define NSF1FunctionKey 0xF704
#define NSF2FunctionKey 0xF705
#define NSF3FunctionKey 0xF706
#define NSF4FunctionKey 0xF707
#define NSF5FunctionKey 0xF708
#define NSF6FunctionKey 0xF709
#define NSF7FunctionKey 0xF70A
#define NSF8FunctionKey 0xF70B
#define NSF9FunctionKey 0xF70C
#define NSF10FunctionKey 0xF70D
#define NSF11FunctionKey 0xF70E
#define NSF12FunctionKey 0xF70F
#define NSHomeFunctionKey 0xF729
#define NSEndFunctionKey 0xF72B
#define NSPageUpFunctionKey 0xF72C
#define NSPageDownFunctionKey 0xF72D
#define NSDeleteFunctionKey 0xF728
#endif

@interface NSWorkspace (PearOSOpenURLCompat)
+ (instancetype)sharedWorkspace;
- (BOOL)openURL:(NSURL *)url;
@end

@interface NSColor (PearOSLegacyColorSpaceCompat)
- (NSColor *)colorUsingColorSpaceName:(NSString *)name;
@end

@interface NSColor (PearOSTexturedColorCompat)
+ (instancetype)colorWithCalibratedWhite:(CGFloat)white alpha:(CGFloat)alpha;
@end

@interface NSTextField (PearOSValueCompat)
- (void)setStringValue:(NSString *)value;
@end

@interface NSWindow (PearOSLegacyWindowCompat)
- (void)setReleasedWhenClosed:(BOOL)flag;
- (void)setAcceptsMouseMovedEvents:(BOOL)flag;
- (void)setMinSize:(NSSize)size;
@end

@interface NSView (PearOSCoordinateConversionCompat)
- (NSPoint)convertPoint:(NSPoint)point fromView:(NSView *)view;
- (NSPoint)convertPoint:(NSPoint)point toView:(NSView *)view;
- (void)addSubview:(NSView *)view positioned:(NSInteger)place
        relativeTo:(NSView *)otherView;
@end

@interface NSEvent (PearOSScrollCompat)
@property (readonly) CGFloat deltaX;
@property (readonly) CGFloat deltaY;
@end

@interface NSFontManager (PearOSFontListCompat)
- (NSArray<NSString *> *)availableFontFamilies;
@end

@interface NSNumber (PearOSDockValueCompat)
- (unsigned int)unsignedIntValue;
- (unsigned long long)unsignedLongLongValue;
@end
