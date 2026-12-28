/*
 * Compatibility helpers for the pinned pearOS BSD AppKit sources.
 *
 * These symbols are private in Apple's AppKit and are not provided by
 * PureDarwin Foundation. Keep the behavior needed by the BSD implementation
 * in our own adapter instead of leaving unresolved private imports in the
 * staged framework.
 */
#import <Foundation/Foundation.h>
#import <Foundation/NSKeyValueObserving.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSView.h>
#include <math.h>
#include <stdlib.h>

/*
 * Public font-weight constants are part of AppKit's ABI. PureDarwin declares
 * them in its AppKit headers, while the pearOS BSD implementation only
 * provides NSFont's methods, so keep the numeric values in the framework
 * compatibility object that is linked into AppKit.
 */
const CGFloat NSFontWeightUltraLight = -0.8;
const CGFloat NSFontWeightThin = -0.6;
const CGFloat NSFontWeightLight = -0.4;
const CGFloat NSFontWeightRegular = 0.0;
const CGFloat NSFontWeightMedium = 0.23;
const CGFloat NSFontWeightSemibold = 0.3;
const CGFloat NSFontWeightBold = 0.4;
const CGFloat NSFontWeightHeavy = 0.56;
const CGFloat NSFontWeightBlack = 0.62;

/*
 * The BSD AppKit source subset does not include PureDarwin's toolbar,
 * accessibility-role, and URL-pasteboard constant translation units.
 */
NSString * const NSToolbarFlexibleSpaceItemIdentifier =
    @"NSToolbarFlexibleSpaceItem";
NSString * const NSToolbarSpaceItemIdentifier = @"NSToolbarSpaceItem";
NSString * const NSAccessibilityGroupRole = @"NSAccessibilityGroupRole";
NSString * const NSAccessibilityImageRole = @"NSAccessibilityImageRole";
NSString * const NSAccessibilitySystemDialogSubrole =
    @"NSAccessibilitySystemDialogSubrole";
NSString * const NSPasteboardTypeFileURL = @"public.file-url";
NSString * const NSPasteboardURLReadingFileURLsOnlyKey =
    @"NSPasteboardURLReadingFileURLsOnlyKey";
NSString * const NSPasteboardTypePNG = @"public.png";
NSString * const NSPasteboardTypeRTF = @"public.rtf";
NSString * const NSPasteboardTypeRTFD = @"com.apple.flat-rtfd";

/*
 * The BSD responder implementation preserves the private owner object used
 * by AppKit's KVO dependency hooks. Foundation supplies the actual observation
 * machinery; this per-responder object gives the hook a stable owner identity.
 */
@interface NSKeyValueDependencyInfo : NSObject
- (instancetype)initWithOwner:(id)owner;
@end

@implementation NSKeyValueDependencyInfo {
	__weak id _owner;
}

- (instancetype)initWithOwner:(id)owner
{
	self = [super init];
	if (self)
		_owner = owner;
	return self;
}

@end

CGRect
_NSViewValidateRect(CGRect rect)
{
	if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y) ||
	    !isfinite(rect.size.width) || !isfinite(rect.size.height))
		return CGRectZero;

	/* PureDarwin's current public geometry header omits this Apple inline. */
	if (rect.size.width < 0) {
		rect.origin.x += rect.size.width;
		rect.size.width = -rect.size.width;
	}
	if (rect.size.height < 0) {
		rect.origin.y += rect.size.height;
		rect.size.height = -rect.size.height;
	}
	if (!isfinite(rect.origin.x + rect.size.width) ||
	    !isfinite(rect.origin.y + rect.size.height))
		return CGRectZero;

	return rect;
}

/*
 * AppKit getters register which component keys affect their aggregate value.
 * Foundation implements the public class-level dependency table; translate
 * the private helper's component key to the corresponding public dependent key.
 */
void
_NSAddKeyValueDependency(id object, NSString *key)
{
	if (!object || !key)
		return;

	NSString *dependentKey = nil;
	if ([key isEqualToString:@"frameOrigin"] ||
	    [key isEqualToString:@"frameSize"])
		dependentKey = @"frame";
	else if ([key isEqualToString:@"boundsOrigin"] ||
	    [key isEqualToString:@"boundsSize"])
		dependentKey = @"bounds";

	if (dependentKey)
		[[object class] setKeys:@[key]
		    triggerChangeNotificationsForDependentKey:dependentKey];
}

/*
 * Map between a view and its superview, preserving the independent flipped
 * coordinate systems AppKit permits at every level of the hierarchy. Frames
 * are expressed in the parent; bounds are expressed in the child.
 */
static CGPoint
NSViewPointToSuperview(NSView *view, CGPoint point)
{
	CGRect frame = view.frame;
	CGRect bounds = view.bounds;
	CGFloat xScale = bounds.size.width != 0
		? frame.size.width / bounds.size.width : 1;
	CGFloat yScale = bounds.size.height != 0
		? frame.size.height / bounds.size.height : 1;
	CGFloat x = point.x - bounds.origin.x;
	CGFloat y = point.y - bounds.origin.y;
	BOOL parentFlipped = view.superview ? view.superview.isFlipped : NO;
	if (view.isFlipped != parentFlipped)
		y = bounds.size.height - y;
	return CGPointMake(frame.origin.x + x * xScale,
	                   frame.origin.y + y * yScale);
}

static CGPoint
NSSuperviewPointToView(NSView *view, CGPoint point)
{
	CGRect frame = view.frame;
	CGRect bounds = view.bounds;
	CGFloat xScale = frame.size.width != 0
		? bounds.size.width / frame.size.width : 1;
	CGFloat yScale = frame.size.height != 0
		? bounds.size.height / frame.size.height : 1;
	CGFloat x = point.x - frame.origin.x;
	CGFloat y = point.y - frame.origin.y;
	BOOL parentFlipped = view.superview ? view.superview.isFlipped : NO;
	if (view.isFlipped != parentFlipped)
		y = frame.size.height - y;
	return CGPointMake(bounds.origin.x + x * xScale,
	                   bounds.origin.y + y * yScale);
}

static CGPoint
NSViewPointToWindow(NSView *view, CGPoint point)
{
	for (NSView *current = view; current; current = current.superview)
		point = NSViewPointToSuperview(current, point);
	return point;
}

static CGPoint
NSWindowPointToView(NSView *view, CGPoint point)
{
	NSMutableArray<NSView *> *chain = [NSMutableArray array];
	for (NSView *current = view; current; current = current.superview)
		[chain addObject:current];
	for (NSView *current in [chain reverseObjectEnumerator])
		point = NSSuperviewPointToView(current, point);
	return point;
}

@implementation NSView (PearOSCoordinateConversionCompat)

- (CGPoint)convertPoint:(CGPoint)point fromView:(NSView *)view
{
	if (view)
		point = NSViewPointToWindow(view, point);
	return NSWindowPointToView(self, point);
}

- (CGPoint)convertPoint:(CGPoint)point toView:(NSView *)view
{
	point = NSViewPointToWindow(self, point);
	return view ? NSWindowPointToView(view, point) : point;
}

@end

NSString *const NSStrikethroughStyleAttributeName = @"NSStrikethrough";

/*
 * The selected BSD AppKit source set omits several small public constant
 * translation units present in PureDarwin. Keep their documented ABI strings
 * available to clients instead of leaving flat-namespace imports unresolved.
 */
NSString * const NSDocumentTypeDocumentAttribute = @"DocumentType";
NSString * const NSPlainTextDocumentType = @"NSPlainText";
NSString * const NSHTMLTextDocumentType = @"NSHTML";
NSString * const NSRTFTextDocumentType = @"NSRTF";
NSString * const NSRTFDTextDocumentType = @"NSRTFD";
NSString * const NSCharacterEncodingDocumentAttribute = @"CharacterEncoding";

/* AppKit's document importer lives outside Foundation. Implement the plain
 * text format here; reject other formats instead of silently treating rich
 * text or binary documents as UTF-8. */
@implementation NSAttributedString (PearPlainTextDocumentReading)
- (instancetype)initWithData:(NSData *)data
                     options:(NSDictionary *)options
          documentAttributes:(NSDictionary **)documentAttributes
                       error:(NSError **)error
{
	NSString *type = options[NSDocumentTypeDocumentAttribute];
	if (type && ![type isEqualToString:NSPlainTextDocumentType]) {
		if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain
			code:NSFileReadUnknownError userInfo:nil];
		return nil;
	}
	NSNumber *requestedEncoding = options[NSCharacterEncodingDocumentAttribute];
	NSStringEncoding encoding = requestedEncoding ? requestedEncoding.unsignedIntegerValue : NSUTF8StringEncoding;
	const unsigned char *bytes = data.bytes;
	if (!requestedEncoding && data.length >= 2 &&
	    ((bytes[0] == 0xff && bytes[1] == 0xfe) || (bytes[0] == 0xfe && bytes[1] == 0xff)))
		encoding = NSUnicodeStringEncoding;
	NSString *text = [[NSString alloc] initWithData:data encoding:encoding];
	if (!text) {
		if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain
			code:NSFileReadInapplicableStringEncodingError userInfo:nil];
		return nil;
	}
	if (documentAttributes)
		*documentAttributes = @{NSDocumentTypeDocumentAttribute: NSPlainTextDocumentType,
			NSCharacterEncodingDocumentAttribute: @(encoding)};
	return [self initWithString:text];
}
@end

NSString * const NSStrokeWidthAttributeName = @"NSStrokeWidthAttributeName";
NSString * const NSFontTraitsAttribute = @"NSFontTraitsAttribute";
NSString * const NSFontWeightTrait = @"NSFontWeightTrait";
NSString * const NSObservedObjectKey = @"NSObservedObject";
NSString * const NSObservedKeyPathKey = @"NSObservedKeyPath";
NSString * const NSOptionsKey = @"NSOptions";
NSString * const NSImageNameApplicationIcon = @"NSApplicationIcon";
NSString * const NSImageNameCaution = @"NSCaution";
NSString * const NSImageNameNetwork = @"NSNetwork";
NSString * const NSCollectionElementKindSectionHeader =
    @"UICollectionElementKindSectionHeader";
NSString * const NSSharingServiceNameComposeEmail =
    @"com.apple.share.Mail.compose";
NSString * const NSTableViewSelectionDidChangeNotification =
    @"NSTableViewSelectionDidChangeNotification";
NSString * const NSViewFrameDidChangeNotification =
    @"NSViewFrameDidChangeNotification";
NSString * const NSWindowDidBecomeKeyNotification =
    @"NSWindowDidBecomeKeyNotification";
NSString * const NSWindowDidResignKeyNotification =
    @"NSWindowDidResignKeyNotification";

/*
 * PureDarwin's service registry is not implemented yet; preserve its explicit
 * no-op contract until a real per-user services registry is available.
 */
void
NSUpdateDynamicServices(void)
{
}

/*
 * NSGraphics.m's public clipping helper is not in the selected BSD sources.
 * Use the active graphics context just as the upstream implementation does.
 */
void
NSRectClip(CGRect rect)
{
	CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
	if (context)
		CGContextClipToRect(context, rect);
}

/*
 * Terminal's renderer uses the legacy public NSGraphicsContext accessor;
 * this open backend exposes the same drawing context as `CGContext`.
 */
@implementation NSGraphicsContext (PearOSGraphicsPortCompat)

- (CGContextRef)graphicsPort
{
	return [self CGContext];
}

@end

extern void NSFrameRectWithWidthUsingOperation(CGRect, CGFloat, NSInteger);
void NSFrameRectWithWidth(CGRect rect, CGFloat width)
{
	/* Opt-in diagnostics help distinguish bad caller geometry from rendering. */
	if (getenv("PEAROS_DEBUG_FRAME_RECT")) {
		NSLog(@"appkit-frame: rect=(%.3f,%.3f %.3fx%.3f) width=%.3f",
		      rect.origin.x, rect.origin.y, rect.size.width, rect.size.height, width);
	}
	/* Match PureDarwin NSGraphics: the default operation is NSCompositeCopy. */
	NSFrameRectWithWidthUsingOperation(rect, width, 1);
}

/* Finder's drag and selection outlines use AppKit's current stroke color. */
void
NSFrameRect(CGRect rect)
{
	CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
	if (context)
		CGContextStrokeRect(context, rect);
}
