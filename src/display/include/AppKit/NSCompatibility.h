/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_APPKIT_NSCOMPATIBILITY_H
#define PEAROS_APPKIT_NSCOMPATIBILITY_H

#import <Foundation/Foundation.h>
#import <AppKit/NSGeometry.h>

/*
 * Newer BSD AppKit declarations use these Foundation spellings. The pinned
 * PureDarwin public headers omit them, although Clang supports the attributes.
 */
#ifndef NS_NOESCAPE
#define NS_NOESCAPE __attribute__((noescape))
#endif

#ifndef NS_UNAVAILABLE
#define NS_UNAVAILABLE __attribute__((unavailable))
#endif

#ifndef NS_DESIGNATED_INITIALIZER
#define NS_DESIGNATED_INITIALIZER __attribute__((objc_designated_initializer))
#endif

/*
 * NSStringCompareOptions includes this public Foundation flag, but the pinned
 * PureDarwin headers omit it. Keep AppKit's NSString search compatibility
 * methods source-compatible with the documented option.
 */
#ifndef NSDiacriticInsensitiveSearch
#define NSDiacriticInsensitiveSearch ((NSStringCompareOptions)(1UL << 7))
#endif

/*
 * These operations are implemented by PureDarwin's NSSet, but absent from its
 * header declaration. AppKit's compression options need the public prototypes.
 */
@interface NSSet<ObjectType> (PearOSAppKitSetOperations)
- (BOOL)isSubsetOfSet:(NSSet<ObjectType> *)otherSet;
- (BOOL)intersectsSet:(NSSet<ObjectType> *)otherSet;
@end

#endif /* PEAROS_APPKIT_NSCOMPATIBILITY_H */
