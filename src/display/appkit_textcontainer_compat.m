/*
 * Bridge the modern pearOS NSTextContainer implementation to the classic
 * TextKit 1 layout classes imported from PureDarwin.
 *
 * TextKit 1 keeps its NSLayoutManager and NSTextView links non-owning. Store
 * them in a weak associated state object so these links do not retain either
 * side or leave dangling pointers when a view is torn down.
 */
#import <AppKit/NSTextContainer.h>
#import <AppKit/NSTextView.h>
#import <AppKit/NSLayoutManager.h>
#import <AppKit/NSTextStorage.h>
#import <objc/runtime.h>

typedef NS_ENUM(NSUInteger, PearTextLineSweepDirection) {
	PearTextLineSweepUp,
	PearTextLineSweepDown,
	PearTextLineSweepLeft,
	PearTextLineSweepRight,
};

typedef NS_ENUM(NSUInteger, PearTextLineMovementDirection) {
	PearTextLineDoesNotMove,
	PearTextLineMovesUp,
	PearTextLineMovesDown,
	PearTextLineMovesLeft,
	PearTextLineMovesRight,
};

@interface PearTextContainerState : NSObject
@property (nonatomic, weak) NSLayoutManager *layoutManager;
@property (nonatomic, weak) NSTextView *textView;
@end

@implementation PearTextContainerState
@end

/*
 * PureDarwin TextKit 1's ruler and layout paths ask NSTextView for the origin
 * of its text container. The current pearOS class exposes the inset but not
 * this legacy accessor; preserve the upstream coordinate contract.
 */
@interface NSTextView (PearLegacyTextContainerOrigin)
- (NSPoint)textContainerOrigin;
@end

@implementation NSTextView (PearLegacyTextContainerOrigin)

- (NSPoint)textContainerOrigin
{
	CGSize inset = [self textContainerInset];
	return NSMakePoint(inset.width, inset.height);
}

@end

static char pearTextContainerStateKey;

static PearTextContainerState *
pear_text_container_state(NSTextContainer *container)
{
	PearTextContainerState *state = objc_getAssociatedObject(container,
	    &pearTextContainerStateKey);
	if (state == nil) {
		state = [[PearTextContainerState alloc] init];
		objc_setAssociatedObject(container, &pearTextContainerStateKey, state,
		    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	return state;
}

@interface NSTextContainer (PearLegacyTextKit)
- (instancetype)initWithContainerSize:(CGSize)size;
- (CGSize)containerSize;
- (void)setContainerSize:(CGSize)size;
- (NSTextView *)textView;
- (void)setTextView:(NSTextView *)textView;
- (NSLayoutManager *)layoutManager;
- (void)setLayoutManager:(NSLayoutManager *)layoutManager;
- (void)replaceLayoutManager:(NSLayoutManager *)layoutManager;
- (BOOL)isSimpleRectangularTextContainer;
- (BOOL)containsPoint:(NSPoint)point;
- (NSRect)lineFragmentRectForProposedRect:(NSRect)proposed
    sweepDirection:(PearTextLineSweepDirection)sweep
    movementDirection:(PearTextLineMovementDirection)movement
    remainingRect:(NSRectPointer)remaining;
@end

@implementation NSTextContainer (PearLegacyTextKit)

- (instancetype)initWithContainerSize:(CGSize)size
{
	/*
	 * Current TextKit clients use this name; pearOS's NSTextContainer exposes
	 * the same TextKit 1 initializer as initWithSize:.
	 */
	return [self initWithSize:size];
}

- (CGSize)containerSize
{
	return [self size];
}

- (void)setContainerSize:(CGSize)size
{
	if (CGSizeEqualToSize([self size], size))
		return;
	[self setSize:size];
	[[pear_text_container_state(self) layoutManager]
	    textContainerChangedGeometry:self];
}

- (NSTextView *)textView
{
	return pear_text_container_state(self).textView;
}

- (void)setTextView:(NSTextView *)textView
{
	pear_text_container_state(self).textView = textView;
	[textView setTextContainer:self];
}

- (NSLayoutManager *)layoutManager
{
	return pear_text_container_state(self).layoutManager;
}

- (void)setLayoutManager:(NSLayoutManager *)layoutManager
{
	pear_text_container_state(self).layoutManager = layoutManager;
}

- (void)replaceLayoutManager:(NSLayoutManager *)layoutManager
{
	NSLayoutManager *current = [self layoutManager];
	if (current == layoutManager)
		return;

	NSArray<NSTextContainer *> *containers = [current textContainers];
	NSUInteger index = [containers indexOfObjectIdenticalTo:self];
	if (index != NSNotFound) {
		[layoutManager addTextContainer:self];
		[current removeTextContainerAtIndex:index];
	}

	NSTextStorage *storage = [current textStorage];
	if (storage != nil) {
		[storage addLayoutManager:layoutManager];
		[storage removeLayoutManager:current];
	}
}

- (BOOL)isSimpleRectangularTextContainer
{
	return YES;
}

- (BOOL)containsPoint:(NSPoint)point
{
	return NSPointInRect(point,
	    NSMakeRect(0, 0, [self size].width, [self size].height));
}

- (NSRect)lineFragmentRectForProposedRect:(NSRect)proposed
    sweepDirection:(PearTextLineSweepDirection)sweep
    movementDirection:(PearTextLineMovementDirection)movement
    remainingRect:(NSRectPointer)remaining
{
	NSSize size = [self size];
	NSRect bounds = NSMakeRect(0, 0,
	    size.width > 0 ? size.width : 1e7,
	    size.height > 0 ? size.height : 1e7);
	NSRect result = NSIntersectionRect(bounds, proposed);
	if (sweep != PearTextLineSweepRight ||
	    movement != PearTextLineMovesDown)
		return NSZeroRect;
	if (size.width > 0 && NSMaxX(result) > size.width)
		result.size.width = size.width - result.origin.x;
	if (result.size.width <= 0 || result.size.height <= 0)
		result = NSZeroRect;
	if (remaining != NULL)
		*remaining = NSZeroRect;
	return result;
}

@end
