/* SDK declarations needed when building the upstream pearOS apps against the
 * PureDarwin headers instead of the FreeBSD/Apple open-header set. */
#ifndef PEAROS_DESKTOP_APPS_COMPAT_H
#define PEAROS_DESKTOP_APPS_COMPAT_H

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <string.h>

/* The pinned PureDarwin SDK's public string.h omits these XSI declarations,
 * although libSystem exports both functions used by the upstream Dock. */
size_t strcspn(const char *string, const char *charset);
char *strdup(const char *string);

#ifndef NSRegularExpressionSearch
#define NSRegularExpressionSearch ((NSStringCompareOptions)1024)
#endif

@interface NSData (PearOSRangeOfData)
- (NSRange)rangeOfData:(NSData *)dataToFind
               options:(NSUInteger)mask
                 range:(NSRange)searchRange;
@end

/* Open Foundation exposes the types but does not include NSData's 10.6 search
 * method in its current public header set. */
typedef uint32_t DescType;
typedef uint32_t AEEventClass;
typedef uint32_t AEEventID;
typedef int16_t AEReturnID;
typedef int32_t AETransactionID;
typedef int32_t AESendMode;

typedef struct AEDesc AEDesc;
struct AEDesc {
	DescType descriptorType;
	void *dataHandle;
};
typedef AEDesc AEAddressDesc;
typedef AEDesc AppleEvent;

enum {
	typeApplicationBundleID = 'bund',
	kAutoGenerateReturnID = -1,
	kAnyTransactionID = 0,
	kAENoReply = 1,
	kAEDefaultTimeout = -1
};

int AECreateDesc(DescType typeCode, const void *dataPtr, long dataSize,
                 AEDesc *result);
int AECreateAppleEvent(AEEventClass eventClass, AEEventID eventID,
                       const AEAddressDesc *target, AEReturnID returnID,
                       AETransactionID transactionID, AppleEvent *result);
OSStatus AESendMessage(const AppleEvent *event, AppleEvent *reply,
                       AESendMode sendMode, long timeout);
int AEDisposeDesc(AEDesc *descriptor);

void CGPathAddRoundedRect(CGMutablePathRef path,
                          const CGAffineTransform *transform, CGRect rect,
                          CGFloat cornerWidth, CGFloat cornerHeight);

#endif
