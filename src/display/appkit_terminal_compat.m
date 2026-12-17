/* Additional public selectors for the open AppKit backend. Keep state off
 * the SDK's ivars: the implementation has its own private object layout. */
#import "NSFont.h"
#import "NSView.h"
#import "NSWindow.h"
#import <objc/runtime.h>

static char autoresizesSubviewsKey;
static char representedURLKey;

@implementation NSView (PearOSFrameSizing)

- (void)setFrameSize:(CGSize)size
{
	/* Use the backend's frame validation and bounds synchronization. */
	CGRect frame = [self frame];
	frame.size = size;
	[self setFrame:frame];
}

- (BOOL)autoresizesSubviews
{
	NSNumber *flag = objc_getAssociatedObject(self, &autoresizesSubviewsKey);
	return flag ? [flag boolValue] : YES;
}

- (void)setAutoresizesSubviews:(BOOL)enabled
{
	/* Like autoresizingMask, retain the policy for the layout engine.
	 * Views opting out, such as Terminal's root, lay out children manually. */
	objc_setAssociatedObject(self, &autoresizesSubviewsKey, @(enabled),
		OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@end

@implementation NSWindow (PearOSRepresentedFile)

- (NSURL *)representedURL
{
	return objc_getAssociatedObject(self, &representedURLKey);
}

- (void)setRepresentedURL:(NSURL *)url
{
	objc_setAssociatedObject(self, &representedURLKey, url,
		OBJC_ASSOCIATION_COPY_NONATOMIC);
}

/* Keep the legacy filename API in sync without changing the window title. */
- (NSString *)representedFilename
{
	NSURL *url = [self representedURL];
	return [url isFileURL] ? ([url path] ?: @"") : @"";
}

- (void)setRepresentedFilename:(NSString *)path
{
	[self setRepresentedURL:[path length] ? [NSURL fileURLWithPath:path] : nil];
}

@end

@interface NSFont (PearOSBackendFontFactory)
+ (NSFont *)_uiFont:(CTFontUIFontType)type size:(CGFloat)size;
@end

@implementation NSFont (PearOSFixedPitch)

+ (NSFont *)userFixedPitchFontOfSize:(CGFloat)size
{
	/* Let CoreText choose the platform's fixed-pitch face. */
	return [self _uiFont:kCTFontUIFontUserFixedPitch size:size];
}

@end
