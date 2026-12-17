/*
 * Local NSEvent monitors for the source-built pearOS AppKit subset.
 *
 * AppKit's event loop is the only event source here, so matching monitors are
 * applied immediately before NSApplication dispatches each event. Handlers run
 * newest-first and may return nil to consume the event, matching AppKit's
 * local-monitor contract.
 */
#import <AppKit/AppKit.h>
#import <objc/runtime.h>

typedef unsigned long long NSEventMask;
typedef NSEvent *(^PearEventMonitorHandler)(NSEvent *);

@interface NSEvent (PearOSLocalMonitorDeclarations)
+ (id)addLocalMonitorForEventsMatchingMask:(NSEventMask)mask
	handler:(NSEvent *(^)(NSEvent *))handler;
+ (void)removeMonitor:(id)monitor;
@end

@interface PearEventMonitor : NSObject {
@public
	NSEventMask mask;
	PearEventMonitorHandler handler;
}
@end

@implementation PearEventMonitor @end

static NSMutableArray *PearEventMonitors;
static IMP PearOriginalSendEvent;

static void PearSendEvent(NSApplication *application, SEL selector,
	NSEvent *event)
{
	NSEvent *current = event;
	NSArray *monitors = [PearEventMonitors copy];
	for (PearEventMonitor *monitor in [monitors reverseObjectEnumerator]) {
		if ((monitor->mask & (1ULL << current.type)) == 0)
			continue;
		current = monitor->handler(current);
		if (!current)
			return;
	}
	((void (*)(id, SEL, id))PearOriginalSendEvent)(application, selector,
	    current);
}

@implementation NSEvent (PearOSLocalMonitor)

+ (id)addLocalMonitorForEventsMatchingMask:(NSEventMask)mask
	handler:(NSEvent *(^)(NSEvent *))handler
{
	if (!handler)
		return nil;
	if (!PearEventMonitors)
		PearEventMonitors = [[NSMutableArray alloc] init];
	PearEventMonitor *monitor = [[PearEventMonitor alloc] init];
	monitor->mask = mask;
	monitor->handler = [handler copy];
	[PearEventMonitors addObject:monitor];
	return monitor;
}

+ (void)removeMonitor:(id)monitor
{
	[PearEventMonitors removeObjectIdenticalTo:monitor];
}

+ (void)load
{
	Method method = class_getInstanceMethod([NSApplication class],
	    @selector(sendEvent:));
	if (method) {
		PearOriginalSendEvent = method_getImplementation(method);
		class_replaceMethod([NSApplication class], @selector(sendEvent:),
		    (IMP)PearSendEvent, method_getTypeEncoding(method));
	}
}

@end
