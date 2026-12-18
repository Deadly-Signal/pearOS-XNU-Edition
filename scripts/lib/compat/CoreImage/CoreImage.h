#pragma once

/*
 * PureDarwin exposes its Core Image API through QuartzCore's public header
 * directory; this umbrella preserves the framework import used by apps.
 */
#import <QuartzCore/CoreImage.h>
#include <CoreVideo/CVPixelBuffer.h>

/* The pinned filters use the standard input keys by their NSString values. */
#define kCIInputImageKey @"inputImage"
#define kCIInputColorKey @"inputColor"

@interface CIImage (PearOSCoreImageCompatibility)
+ (instancetype)imageWithCGImage:(CGImageRef)image;
+ (instancetype)imageWithCVImageBuffer:(CVImageBufferRef)imageBuffer;
- (CIImage *)imageByApplyingTransform:(CGAffineTransform)transform;
- (CIImage *)imageByApplyingFilter:(NSString *)filterName;
- (CIImage *)imageByCroppingToRect:(CGRect)rect;
@end

@interface CIFilter (PearOSCoreImageCompatibility)
@property (readonly) CIImage *outputImage;
@end

@interface CIContext (PearOSCoreImageCompatibility)
+ (instancetype)context;
- (CGImageRef)createCGImage:(CIImage *)image fromRect:(CGRect)rect;
@end

@interface CIColor (PearOSCoreImageCompatibility)
+ (instancetype)colorWithHue:(CGFloat)hue
                  saturation:(CGFloat)saturation
                  brightness:(CGFloat)brightness
                       alpha:(CGFloat)alpha;
@end
