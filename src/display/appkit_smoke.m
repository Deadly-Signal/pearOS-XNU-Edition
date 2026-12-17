/*
 * Exercise the AppKit -> CoreGraphics -> WindowServer path in the guest.
 * A keyboard event changes the view's fill, so QEMU can verify both drawing
 * and input delivery without relying on fonts or window-server internals.
 */
#import <Foundation/Foundation.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/CALayer.h>
#include <stdio.h>
#include <stdlib.h>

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
