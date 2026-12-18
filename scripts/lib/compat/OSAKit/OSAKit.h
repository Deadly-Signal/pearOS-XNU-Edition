#pragma once

/*
 * PureDarwin provides a deliberately minimal OSAKit runtime but does not
 * install its public declarations. Keep this overlay aligned with that runtime
 * so clients can build without implying an AppleScript engine is present.
 */
#import <Foundation/Foundation.h>

extern NSString *const OSAScriptErrorMessageKey;
extern NSString *const OSAScriptErrorNumberKey;
extern NSString *const OSAScriptErrorBriefMessageKey;

@interface OSALanguage : NSObject
+ (NSArray<OSALanguage *> *)availableLanguages;
+ (OSALanguage *)languageForName:(NSString *)name;
+ (OSALanguage *)languageForScriptDataDescriptor:(id)descriptor;
+ (OSALanguage *)defaultLanguage;
@property (readonly) NSString *name;
@end

@interface OSAScript : NSObject <NSCopying>
- (instancetype)initWithSource:(NSString *)source;
- (instancetype)initWithSource:(NSString *)source language:(OSALanguage *)language;
- (instancetype)initWithContentsOfURL:(NSURL *)url error:(NSDictionary **)errorInfo;
@property (readonly) NSString *source;
@property (readonly) OSALanguage *language;
@property (readonly, getter=isCompiled) BOOL compiled;
- (BOOL)compileAndReturnError:(NSDictionary **)errorInfo;
- (id)executeAndReturnError:(NSDictionary **)errorInfo;
@end
