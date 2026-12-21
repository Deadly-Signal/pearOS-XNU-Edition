/*
 * Exercise the AppKit -> CoreGraphics -> WindowServer path in the guest.
 * A keyboard event changes the view's fill, so QEMU can verify both drawing
 * and input delivery without relying on fonts or window-server internals.
 */
#import <Foundation/Foundation.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSFont.h>
#import <AppKit/NSLayoutManager.h>
#import <AppKit/NSTextContainer.h>
#import <AppKit/NSTextStorage.h>
#import <AppKit/NSTextView.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/CALayer.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

@interface NSTextView (AppKitSmokeTextContainerOrigin)
- (NSPoint)textContainerOrigin;
@end

@interface AppKitSmokeView : NSView {
	@private
	BOOL _receivedKey;
}
@property(nonatomic, readonly) BOOL receivedKey;
- (BOOL)acceptsFirstResponder;
- (void)keyDown:(NSEvent *)event;
@end

@implementation AppKitSmokeView

- (BOOL)receivedKey
{
	return _receivedKey;
}

- (BOOL)acceptsFirstResponder
{
	return YES;
}

- (void)drawRect:(CGRect)dirtyRect
{
	(void)dirtyRect;
	CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
	if (!context)
		return;

	/* Large, exact-color fills make the guest scanout easy to verify. */
	if (_receivedKey)
		CGContextSetRGBFillColor(context, 0.12, 0.32, 0.86, 1.0);
	else
		CGContextSetRGBFillColor(context, 0.12, 0.72, 0.24, 1.0);
	CGContextFillRect(context, self.bounds);

	/*
	 * Render the inset through the staged QuartzCore implementation. The
	 * outer view is a CoreGraphics fill; this swatch exercises layer creation,
	 * geometry, color ownership and renderInContext: in the guest.
	 */
	CALayer *layer = [CALayer layer];
	layer.frame = CGRectMake(32, 28, 96, 64);
	CGColorRef layerColor = CGColorCreateSRGB(_receivedKey ? 1.0 : 0.95,
	    _receivedKey ? 0.78 : 0.18, 0.08, 1.0);
	layer.backgroundColor = layerColor;
	[layer renderInContext:context];
	CGColorRelease(layerColor);
}

- (void)keyDown:(NSEvent *)event
{
	_receivedKey = YES;
	fprintf(stderr, "AppKitSmokeTest: PASS key-code=%u\n",
	    (unsigned)[event keyCode]);
	[self display];
}

@end

@interface AppKitSmokeController : NSObject {
	@private
	AppKitSmokeView *_view;
}
- (instancetype)initWithView:(AppKitSmokeView *)view;
- (void)finish:(NSTimer *)timer;
@end

@implementation AppKitSmokeController

- (instancetype)initWithView:(AppKitSmokeView *)view
{
	self = [super init];
	if (self)
		_view = view;
	return self;
}

- (void)finish:(NSTimer *)timer
{
	(void)timer;
	if (!_view.receivedKey)
		fprintf(stderr, "AppKitSmokeTest: FAIL no key event before timeout\n");
	exit(_view.receivedKey ? 0 : 1);
}

@end

int main(void)
{
	@autoreleasepool {
		fprintf(stderr, "AppKitSmokeTest: step=shared-application\n");
		[NSApplication sharedApplication];

		/*
		 * Exercise the classic TextKit path used by TextEdit. Checking a real
		 * glyph range and measured line width catches missing class exports and
		 * implementations that merely satisfy Objective-C class lookup.
		 */
		fprintf(stderr, "AppKitSmokeTest: step=textkit-layout\n");
		if (NSClassFromString(@"NSRangeArray") == Nil) {
			fprintf(stderr, "AppKitSmokeTest: FAIL missing NSRangeArray class\n");
			return 1;
		}
		NSFont *textFont = [NSFont systemFontOfSize:12.0];
		SEL fontSelectors[] = {
			@selector(getGlyphs:forCharacters:length:),
			@selector(defaultLineHeightForFont),
			@selector(advancementForGlyph:),
			@selector(positionOfGlyph:precededByGlyph:isNominal:),
			@selector(getAdvancements:forGlyphs:count:),
			@selector(setInContext:),
			@selector(set),
		};
		for (size_t i = 0; i < sizeof(fontSelectors) / sizeof(fontSelectors[0]); i++) {
			if (textFont == nil || ![textFont respondsToSelector:fontSelectors[i]]) {
				fprintf(stderr, "AppKitSmokeTest: FAIL missing TextKit font selector %s\n",
				    sel_getName(fontSelectors[i]));
				return 1;
			}
		}
		fprintf(stderr,
		    "AppKitSmokeTest: PASS TextKit runtime classes and font selectors\n");
		NSTextView *textView = [[NSTextView alloc]
		    initWithFrame:CGRectMake(0, 0, 160, 100)];
		[textView setTextContainerInset:CGSizeMake(7, 11)];
		NSPoint textOrigin = [textView textContainerOrigin];
		if (textOrigin.x != 7 || textOrigin.y != 11) {
			fprintf(stderr,
			    "AppKitSmokeTest: FAIL TextKit text-container origin "
			    "(%.2f, %.2f)\n", textOrigin.x, textOrigin.y);
			return 1;
		}
		fprintf(stderr, "AppKitSmokeTest: PASS TextKit text-container origin\n");
		NSTextStorage *storage = [[NSTextStorage alloc]
		    initWithString:@"pearOS TextKit"];
		[storage addAttribute:NSFontAttributeName
		    value:textFont
		    range:NSMakeRange(0, [storage length])];
		NSLayoutManager *layoutManager = [[NSLayoutManager alloc] init];
		NSTextContainer *textContainer = [[NSTextContainer alloc]
		    initWithSize:CGSizeMake(320, 180)];
		[layoutManager addTextContainer:textContainer];
		[storage addLayoutManager:layoutManager];
		[layoutManager ensureLayoutForTextContainer:textContainer];
		NSRange glyphRange =
		    [layoutManager glyphRangeForTextContainer:textContainer];
		CGRect usedTextRect =
		    [layoutManager usedRectForTextContainer:textContainer];
		if (glyphRange.length == 0 || usedTextRect.size.width <= 0) {
			fprintf(stderr,
			    "AppKitSmokeTest: FAIL TextKit produced no glyph layout "
			    "(glyphs=%lu width=%.2f)\n",
			    (unsigned long)glyphRange.length, usedTextRect.size.width);
			return 1;
		}
		fprintf(stderr,
		    "AppKitSmokeTest: PASS TextKit glyphs=%lu width=%.2f\n",
		    (unsigned long)glyphRange.length, usedTextRect.size.width);

		/*
		 * The framebuffer-backed adapter must report the live display and its
		 * supported modes through CoreGraphics, not just its private client API.
		 */
		uint32_t activeDisplayCount = 0;
		CGError displayError =
		    CGGetActiveDisplayList(0, NULL, &activeDisplayCount);
		CFArrayRef displayModes =
		    CGDisplayCopyAllDisplayModes(CGMainDisplayID(), NULL);
		if (displayError != kCGErrorSuccess || activeDisplayCount == 0 ||
		    displayModes == NULL || CFArrayGetCount(displayModes) == 0) {
			fprintf(stderr,
			    "AppKitSmokeTest: FAIL CoreGraphics display modes "
			    "(error=%d displays=%u)\n",
			    displayError, activeDisplayCount);
			if (displayModes != NULL)
				CFRelease(displayModes);
			return 1;
		}
		CGDisplayModeRef currentMode =
		    (CGDisplayModeRef)CFArrayGetValueAtIndex(displayModes, 0);
		size_t modeWidth = CGDisplayModeGetWidth(currentMode);
		size_t modeHeight = CGDisplayModeGetHeight(currentMode);
		CFRelease(displayModes);
		if (modeWidth == 0 || modeHeight == 0) {
			fprintf(stderr,
			    "AppKitSmokeTest: FAIL CoreGraphics returned an empty mode\n");
			return 1;
		}
		fprintf(stderr,
		    "AppKitSmokeTest: PASS CoreGraphics display-mode=%zux%zu\n",
		    modeWidth, modeHeight);

		fprintf(stderr, "AppKitSmokeTest: step=create-view\n");
		AppKitSmokeView *view = [[AppKitSmokeView alloc]
		    initWithFrame:CGRectMake(0, 0, 360, 220)];
		fprintf(stderr, "AppKitSmokeTest: step=create-window\n");
		NSWindow *window = [[NSWindow alloc]
		    initWithContentRect:CGRectMake(140, 120, 360, 220)
		    styleMask:NSWindowStyleMaskTitled
		    backing:NSBackingStoreBuffered
		    defer:NO];
		fprintf(stderr, "AppKitSmokeTest: step=set-title-and-content\n");
		[window setTitle:@"pearOS AppKit"];
		[window setContentView:view];
		fprintf(stderr, "AppKitSmokeTest: step=focus-and-show\n");
		[window makeFirstResponder:view];
		[window makeKeyAndOrderFront:nil];

		fprintf(stderr, "AppKitSmokeTest: READY visible=%d\n",
		    (int)[window isVisible]);
		AppKitSmokeController *controller =
		    [[AppKitSmokeController alloc] initWithView:view];
		[NSTimer scheduledTimerWithTimeInterval:30.0
		    target:controller selector:@selector(finish:)
		    userInfo:nil repeats:NO];
		[NSApp run];
	}
	return 0;
}
