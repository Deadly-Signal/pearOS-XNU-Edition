/* The Foundation, libxpc and libSystem declarations pbs needs on top of ../common/objc-more.h (no SDK: prototypes are Apple's, the symbols bind at
 * run time to what dyld finds).  Our own file (BSD-2-Clause). */
#ifndef PBS_DECL_H
#define PBS_DECL_H
#import "../common/objc-more.h"

typedef unsigned long long uint64;
typedef NSInteger NSComparisonResult_;
typedef unsigned short unichar_;
typedef struct _NSRange { NSUInteger location, length; } NSRange;

@interface NSObject (PBS)
- (BOOL)isKindOfClass:(Class)c;
@end
@interface NSString (PBS)
- (BOOL)hasSuffix:(NSString *)s;
- (BOOL)containsString:(NSString *)s;
- (NSString *)stringByAppendingPathComponent:(NSString *)s;
- (NSString *)stringByAppendingString:(NSString *)s;
- (NSString *)stringByExpandingTildeInPath;
- (NSString *)stringByResolvingSymlinksInPath;
- (NSString *)stringByDeletingLastPathComponent;
- (NSString *)lastPathComponent;
- (NSComparisonResult_)compare:(NSString *)s;
- (NSString *)lowercaseString;
- (NSString *)uppercaseString;
- (unichar_)characterAtIndex:(NSUInteger)i;
@end
@interface NSMutableString : NSString
+ (instancetype)string;
- (void)appendString:(NSString *)s;
@end
@interface NSData (PBS)
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)flag;
+ (instancetype)dataWithContentsOfFile:(NSString *)path;
@end
@interface NSDate (PBS)
@property (readonly) double timeIntervalSinceReferenceDate;
@end
@interface NSArray (PBS)
+ (instancetype)arrayWithObjects:(const id *)objects count:(NSUInteger)cnt;
+ (instancetype)arrayWithArray:(NSArray *)a;
- (NSString *)componentsJoinedByString:(NSString *)s;
- (id)firstObject;
- (NSArray *)allObjects;
@end
@interface NSMutableArray (PBS)
+ (instancetype)arrayWithCapacity:(NSUInteger)n;
- (void)addObjectsFromArray:(NSArray *)a;
- (void)insertObject:(id)o atIndex:(NSUInteger)i;
- (void)removeAllObjects;
- (void)replaceObjectAtIndex:(NSUInteger)i withObject:(id)o;
- (void)sortWithOptions:(NSUInteger)opts usingComparator:(NSComparisonResult_ (^)(id, id))cmp;
@end
@interface NSDictionary (PBS)
+ (instancetype)dictionaryWithContentsOfFile:(NSString *)path;
+ (instancetype)dictionaryWithObjectsAndKeys:(id)first, ...;
@end
@interface NSMutableDictionary (PBS)
+ (instancetype)dictionaryWithCapacity:(NSUInteger)n;
- (void)removeAllObjects;
- (void)addEntriesFromDictionary:(NSDictionary *)d;
@end
@interface NSSet (PBS)
- (NSArray *)allObjects;
@end
@interface NSMutableSet (PBS)
+ (instancetype)set;
- (void)removeObject:(id)o;
- (void)unionSet:(NSSet *)s;
- (void)addObjectsFromArray:(NSArray *)a;
- (void)removeAllObjects;
@end
@interface NSNumber (PBS)
+ (NSNumber *)numberWithDouble:(double)v;
@property (readonly) double doubleValue;
@end
@interface NSBundle : NSObject
+ (NSBundle *)bundleWithPath:(NSString *)path;
+ (NSArray *)preferredLocalizationsFromArray:(NSArray *)available forPreferences:(NSArray *)prefs;
@property (readonly, copy) NSString *bundleIdentifier;
@property (readonly, copy) NSDictionary *infoDictionary;
@property (readonly, copy) NSArray *localizations;
@property (readonly, copy) NSArray *executableArchitectures;
- (NSString *)pathForResource:(NSString *)name ofType:(NSString *)ext inDirectory:(NSString *)sub forLocalization:(NSString *)loc;
@end
@interface NSLocale : NSObject
+ (NSArray *)preferredLanguages;
@end
@interface NSFileManager : NSObject
+ (NSFileManager *)defaultManager;
- (NSArray *)contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)err;
- (NSDictionary *)attributesOfItemAtPath:(NSString *)path error:(NSError **)err;
- (BOOL)fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDir;
- (BOOL)fileExistsAtPath:(NSString *)path;
- (BOOL)removeItemAtPath:(NSString *)path error:(NSError **)err;
- (BOOL)createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)c attributes:(NSDictionary *)a error:(NSError **)err;
@end
@interface NSPropertyListSerialization : NSObject
+ (NSData *)dataWithPropertyList:(id)plist format:(NSUInteger)format options:(NSUInteger)opt error:(NSError **)err;
+ (id)propertyListWithData:(NSData *)data options:(NSUInteger)opt format:(NSUInteger *)format error:(NSError **)err;
@end
@interface NSAutoreleasePool_ : NSObject
@end
extern NSString *const NSFileModificationDate;
extern NSString *NSHomeDirectory(void);
extern NSString *NSStringFromClass(Class c);
extern NSArray *NSSearchPathForDirectoriesInDomains(NSUInteger directory, NSUInteger domainMask, BOOL expandTilde);
extern void NSLog(NSString *fmt, ...);
#define NSPropertyListBinaryFormat_v1_0 200
#define NSLibraryDirectory 5
#define NSCoreServiceDirectory 10
#define NSAllDomainsMask 0xffff
#define NSSystemDomainMask 8

/* libSystem */
extern int usleep(unsigned int);
extern void exit(int);
extern void _exit(int);
extern int puts(const char *);
extern int printf(const char *, ...);
extern int snprintf(char *, size_t, const char *, ...);
extern unsigned int getuid(void);
extern int sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen);
extern void (*signal(int sig, void (*func)(int)))(int);
extern double CFAbsoluteTimeGetCurrent(void);
struct option { const char *name; int has_arg; int *flag; int val; };
extern int getopt_long_only(int argc, char *const *argv, const char *shortopts, const struct option *longopts, int *longindex);
extern int optind;
extern char *optarg;
extern int notify_register_check(const char *name, int *token);
extern int notify_get_state(int token, uint64 *state);
extern int notify_set_state(int token, uint64 state);
extern int notify_post(const char *name);
extern int notify_register_dispatch(const char *name, int *token, dispatch_queue_t q, void (^handler)(int token));
typedef unsigned long long dispatch_time_t;
extern dispatch_time_t dispatch_time(dispatch_time_t when, long long delta);
extern void dispatch_after(dispatch_time_t when, dispatch_queue_t q, void (^block)(void));
extern void dispatch_async(dispatch_queue_t q, void (^block)(void));
extern void dispatch_sync(dispatch_queue_t q, void (^block)(void));
extern dispatch_queue_t dispatch_queue_create(const char *label, void *attr);
extern void dispatch_main(void);
#define NSEC_PER_SEC 1000000000LL

/* libxpc (raw) */
typedef void *xpc_object_t;
extern void xpc_connection_set_event_handler(xpc_object_t c, void (^h)(xpc_object_t));
extern xpc_object_t xpc_connection_create_mach_service(const char *name, dispatch_queue_t q, unsigned long flags);
extern void xpc_connection_set_target_queue(xpc_object_t c, dispatch_queue_t q);
extern void xpc_connection_resume(xpc_object_t c);
extern void xpc_connection_cancel(xpc_object_t c);
extern void xpc_connection_send_message(xpc_object_t c, xpc_object_t m);
extern xpc_object_t xpc_connection_send_message_with_reply_sync(xpc_object_t c, xpc_object_t m);
extern int xpc_connection_get_pid(xpc_object_t c);
extern xpc_object_t xpc_dictionary_create(const char *const *keys, const xpc_object_t *values, size_t count);
extern xpc_object_t xpc_dictionary_create_reply(xpc_object_t m);
extern xpc_object_t xpc_dictionary_get_value(xpc_object_t d, const char *k);
extern const char *xpc_dictionary_get_string(xpc_object_t d, const char *k);
extern const void *xpc_dictionary_get_data(xpc_object_t d, const char *k, size_t *len);
extern _Bool xpc_dictionary_get_bool(xpc_object_t d, const char *k);
extern void xpc_dictionary_set_bool(xpc_object_t d, const char *k, _Bool v);
extern void xpc_dictionary_set_string(xpc_object_t d, const char *k, const char *v);
extern void xpc_dictionary_set_data(xpc_object_t d, const char *k, const void *bytes, size_t len);
extern void xpc_dictionary_set_value(xpc_object_t d, const char *k, xpc_object_t v);
extern xpc_object_t xpc_array_create(const xpc_object_t *objects, size_t count);
extern size_t xpc_array_get_count(xpc_object_t a);
extern const char *xpc_array_get_string(xpc_object_t a, size_t i);
extern void xpc_array_set_string(xpc_object_t a, size_t i, const char *s);
extern void xpc_release(xpc_object_t o);
extern xpc_object_t xpc_retain(xpc_object_t o);
extern void *xpc_get_type(xpc_object_t o);
extern char *xpc_copy_description(xpc_object_t o);
extern char _xpc_type_dictionary;
extern char _xpc_type_connection;
extern char _xpc_type_error;
extern char _xpc_type_array;
extern char _xpc_error_connection_invalid;
extern unsigned int arc4random(void);
extern int strcmp(const char *, const char *);
extern void *dlsym(void *, const char *);
extern const char *const _xpc_error_key_description;
#define XPC_CONNECTION_MACH_SERVICE_LISTENER 1
#define XPC_ARRAY_APPEND ((size_t)-1)
extern void free(void *);
#endif
