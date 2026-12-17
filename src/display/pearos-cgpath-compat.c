/*
 * Missing public CoreGraphics helpers used by pearOS BSD GUI clients.
 */
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGPath.h>

#include <pthread.h>

void
CGPathAddRoundedRect(CGMutablePathRef path, const CGAffineTransform *transform,
    CGRect rect, CGFloat cornerWidth, CGFloat cornerHeight)
{
	if (!path) {
		return;
	}

	CGPathRef rounded = CGPathCreateWithRoundedRect(rect, cornerWidth,
	    cornerHeight, transform);
	if (!rounded) {
		return;
	}
	/* The creation call already applies the requested transform. */
	CGPathAddPath(path, NULL, rounded);
	CGPathRelease(rounded);
}

static pthread_once_t image_type_id_once = PTHREAD_ONCE_INIT;
static CFTypeID image_type_id;

static void
initialize_image_type_id(void)
{
	CGColorSpaceRef color_space = CGColorSpaceCreateDeviceRGB();
	if (!color_space) {
		return;
	}

	/*
	 * O2Image is the concrete CGImage implementation in the pinned Onyx2D
	 * source. Ask CoreFoundation for its registered object type instead of
	 * hard-coding a runtime type number.
	 */
	CGImageRef image = CGImageCreate(1, 1, 8, 32, 4, color_space,
	    kCGImageAlphaPremultipliedLast, NULL, NULL, false,
	    kCGRenderingIntentDefault);
	if (image) {
		image_type_id = CFGetTypeID((CFTypeRef)image);
		CGImageRelease(image);
	}
	CGColorSpaceRelease(color_space);
}

CFTypeID
CGImageGetTypeID(void)
{
	(void)pthread_once(&image_type_id_once, initialize_image_type_id);
	return image_type_id;
}
