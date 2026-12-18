#pragma once

/*
 * Use PureDarwin's ImageIO umbrella, then expose declarations for implemented
 * source APIs whose declarations have not yet landed in its public headers.
 */
#include_next <ImageIO/ImageIO.h>

CF_IMPLICIT_BRIDGING_ENABLED

CF_EXPORT CGImageRef CGImageSourceCreateThumbnailAtIndex(
    CGImageSourceRef source, size_t index, CFDictionaryRef options);

CF_EXPORT const CFStringRef kCGImageSourceThumbnailMaxPixelSize;
CF_EXPORT const CFStringRef kCGImageSourceCreateThumbnailFromImageAlways;
CF_EXPORT const CFStringRef kCGImageSourceCreateThumbnailWithTransform;

/* ImageIO's metadata dictionary uses the standard Exif tag spelling. */
#ifndef kCGImagePropertyExifDateTimeOriginal
#define kCGImagePropertyExifDateTimeOriginal CFSTR("DateTimeOriginal")
#endif

CF_IMPLICIT_BRIDGING_DISABLED
