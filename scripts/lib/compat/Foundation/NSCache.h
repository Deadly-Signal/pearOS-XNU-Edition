#pragma once

/*
 * PureDarwin implements NSCache in Foundation, but its public header package
 * does not install this declaration yet. Keep the app-facing API in the local
 * SDK overlay rather than changing the upstream framework checkout.
 */
#import <Foundation/Foundation.h>

@interface NSCache<KeyType, ObjectType> : NSObject
@property (copy) NSString *name;
@property (assign) id delegate;
@property NSUInteger countLimit;
@property NSUInteger totalCostLimit;
@property BOOL evictsObjectsWithDiscardedContent;
- (ObjectType)objectForKey:(KeyType)key;
- (void)setObject:(ObjectType)object forKey:(KeyType)key;
- (void)setObject:(ObjectType)object forKey:(KeyType)key cost:(NSUInteger)cost;
- (void)removeObjectForKey:(KeyType)key;
- (void)removeAllObjects;
@end
