/*
 * Public API declarations missing from the PureDarwin SDK but used by the
 * upstream Cocoa Dock. Implementations remain in their owning system
 * frameworks; this header only makes the compile-time ABI explicit.
 */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
/* Require the socket extension's pointer-returning prototype at compile time. */
_Static_assert(sizeof(CGEventTapCreateRunLoopSource(NULL, NULL, 0)) ==
    sizeof(CFRunLoopSourceRef), "CoreGraphics event tap header mismatch");
#import <CoreServices/CoreServices.h>
/* PureDarwin keeps window-list declarations in a private component header. */
#import <CoreGraphics/CGWindowList.h>
/* PureDarwin's ImageIO implements thumbnails, but the CoreGraphics header it
 * ships predates the declarations; the Dock decodes icons at the tile size. */
extern const CFStringRef kCGImageSourceCreateThumbnailFromImageAlways,
    kCGImageSourceCreateThumbnailWithTransform,
    kCGImageSourceThumbnailMaxPixelSize;
CGImageRef CGImageSourceCreateThumbnailAtIndex(CGImageSourceRef isrc,
    size_t index, CFDictionaryRef options);

@interface NSNumber (PearOSDockUnsignedIntValue)
@property(nonatomic, readonly) unsigned int unsignedIntValue;
@property(nonatomic, readonly) unsigned long long unsignedLongLongValue;
@end

@interface NSCharacterSet (PearOSDockCompat)
+ (NSCharacterSet *)URLPathAllowedCharacterSet;
@end

@interface NSString (PearOSDockCompat)
- (NSString *)stringByAddingPercentEncodingWithAllowedCharacters:(NSCharacterSet *)allowedCharacters;
@end

#ifndef NSRegularExpressionSearch
#define NSRegularExpressionSearch ((NSStringCompareOptions)1024)
#endif

void CGPathAddRoundedRect(CGMutablePathRef path,
    const CGAffineTransform *transform, CGRect rect, CGFloat cornerWidth,
    CGFloat cornerHeight);
OSStatus LSOpenCFURLRef(CFURLRef inURL, CFURLRef *outLaunchedURL);

typedef uint32_t DescType;
typedef uint32_t AEEventClass;
typedef uint32_t AEEventID;
typedef int16_t AEReturnID;
typedef int32_t AETransactionID;
typedef int32_t AESendMode;
typedef struct AEDesc {
	DescType descriptorType;
	void *dataHandle;
} AEDesc;
typedef AEDesc AEAddressDesc;
typedef AEDesc AppleEvent;

enum {
	typeApplicationBundleID = 'bund',
	kCoreEventClass = 'aevt',
	kAEQuitApplication = 'quit',
	kAutoGenerateReturnID = -1,
	kAnyTransactionID = 0,
	kAENoReply = 1,
	kAEDefaultTimeout = -1,
};

OSErr AECreateDesc(DescType typeCode, const void *dataPtr, long dataSize,
    AEDesc *result);
OSErr AECreateAppleEvent(AEEventClass eventClass, AEEventID eventID,
    const AEAddressDesc *target, AEReturnID returnID,
    AETransactionID transactionID, AppleEvent *result);
OSStatus AESendMessage(const AppleEvent *event, AppleEvent *reply,
    AESendMode sendMode, long timeOutInTicks);
OSErr AEDisposeDesc(AEDesc *descriptor);

@interface NSData (PearOSDockCompat)
- (NSRange)rangeOfData:(NSData *)dataToFind options:(NSUInteger)mask
    range:(NSRange)searchRange;
@end
