/* MIT-licensed pearOS Automator subset.  This does not load action code. */
#import <Automator/Automator.h>

static NSString *const AMPearErrorDomain = @"org.pearos.Automator";

static NSError *AMError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:AMPearErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static void AMSetError(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = AMError(code, message);
}

@interface AMAction ()
@property (copy) NSString *pearName;
@property (copy) NSDictionary *pearRecord;
@end

@implementation AMAction
- (NSString *)name { return self.pearName ?: @""; }
@end

@interface AMBundleAction ()
@property (copy) NSString *pearPath;
@end

@implementation AMBundleAction
- (instancetype)initWithContentsOfURL:(NSURL *)url error:(NSError **)error {
    if (!(self = [super init])) return nil;
    if (!url.isFileURL) {
        AMSetError(error, 1, @"An action must be a local bundle.");
        return nil;
    }
    NSString *path = url.path;
    NSString *infoPath = [path stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:[NSDictionary class]]) {
        AMSetError(error, 2, @"The action bundle has no readable Info.plist.");
        return nil;
    }
    id name = info[@"AMName"];
    self.pearName = [name isKindOfClass:[NSString class]] && [name length]
        ? name : [[path lastPathComponent] stringByDeletingPathExtension];
    self.pearPath = path;
    /* Preserve the bundle's property-list metadata rather than inventing it. */
    NSMutableDictionary *definition = [info mutableCopy];
    definition[@"ActionName"] = self.pearName;
    definition[@"ActionBundlePath"] = path;
    id identifier = info[@"AMBundleIdentifier"] ?: info[@"CFBundleIdentifier"];
    if ([identifier isKindOfClass:[NSString class]])
        definition[@"BundleIdentifier"] = identifier;
    definition[@"ActionParameters"] = @{};
    self.pearRecord = @{@"action": definition};
    return self;
}
/* Loading executable bundles or untrusted nibs is not implemented. */
- (NSView *)view { return nil; }
@end

@interface AMWorkflow ()
@property (strong) NSMutableArray *pearActions;
@property (copy) NSArray *pearOriginalActions;
@property (copy) NSDictionary *pearDocument;
@property (copy) NSString *pearSourcePath;
@property (copy) NSData *pearSourceData;
@end

/* Validate only the structure we interpret; retain every other plist value. */
static NSDictionary *AMReadDocument(NSData *data, NSError **error) {
    if (!data) {
        AMSetError(error, 3, @"Cannot read workflow document.");
        return nil;
    }
    NSError *parseError = nil;
    id document = [NSPropertyListSerialization propertyListWithData:data
        options:NSPropertyListImmutable format:NULL error:&parseError];
    if (![document isKindOfClass:[NSDictionary class]] ||
        ![document[@"actions"] isKindOfClass:[NSArray class]] ||
        [document[@"format"] isEqual:@"org.pearos.Automator.workflow"]) {
        AMSetError(error, 3, @"Unsupported or invalid workflow document.");
        return nil;
    }
    for (id record in document[@"actions"]) {
        if (![record isKindOfClass:[NSDictionary class]] ||
            ![record[@"action"] isKindOfClass:[NSDictionary class]]) {
            AMSetError(error, 3, @"Invalid workflow action record.");
            return nil;
        }
    }
    return document;
}

@implementation AMWorkflow
- (instancetype)init {
    if ((self = [super init])) {
        _pearActions = [NSMutableArray array];
        _pearOriginalActions = @[];
        _pearDocument = @{@"AMDocumentVersion": @"2", @"actions": @[],
                          @"connectors": @{}, @"workflowMetaData": @{}};
    }
    return self;
}
- (instancetype)initWithContentsOfURL:(NSURL *)url error:(NSError **)error {
    if (!(self = [self init])) return nil;
    if (!url.isFileURL) {
        AMSetError(error, 1, @"A workflow must be a local bundle.");
        return nil;
    }
    NSString *path = [url.path stringByAppendingPathComponent:@"Contents/document.wflow"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSDictionary *document = AMReadDocument(data, error);
    if (!document) return nil;
    for (id item in document[@"actions"]) {
        NSDictionary *definition = item[@"action"];
        /* Never load code while opening a document, even if the bundle exists. */
        AMBundleAction *action = [[AMBundleAction alloc] init];
        id pathValue = definition[@"ActionBundlePath"];
        id name = definition[@"ActionName"];
        if ([pathValue isKindOfClass:[NSString class]]) action.pearPath = pathValue;
        if ([name isKindOfClass:[NSString class]]) action.pearName = name;
        action.pearRecord = item;
        [_pearActions addObject:action];
    }
    self.pearDocument = document;
    self.pearOriginalActions = [_pearActions copy];
    self.pearSourcePath = [url.path stringByStandardizingPath];
    self.pearSourceData = data;
    return self;
}
- (BOOL)writeToURL:(NSURL *)url error:(NSError **)error {
    if (!url.isFileURL) {
        AMSetError(error, 1, @"A workflow must be a local bundle.");
        return NO;
    }
    id connectors = self.pearDocument[@"connectors"];
    BOOL hasConnectors = connectors &&
        !(([connectors isKindOfClass:[NSArray class]] ||
           [connectors isKindOfClass:[NSDictionary class]]) && [connectors count] == 0);
    if (hasConnectors && ![_pearActions isEqualToArray:self.pearOriginalActions]) {
        AMSetError(error, 4, @"Editing workflows with connections is not supported.");
        return NO;
    }
    NSMutableArray *records = [NSMutableArray array];
    for (AMAction *action in _pearActions) {
        if (!action.pearRecord) {
            AMSetError(error, 4, @"This action cannot be saved.");
            return NO;
        }
        [records addObject:action.pearRecord];
    }
    NSString *contents = [url.path stringByAppendingPathComponent:@"Contents"];
    NSString *documentPath = [contents stringByAppendingPathComponent:@"document.wflow"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:url.path]) {
        NSData *existing = [NSData dataWithContentsOfFile:documentPath];
        if (![self.pearSourcePath isEqual:[url.path stringByStandardizingPath]] ||
            !existing || ![existing isEqualToData:self.pearSourceData]) {
            AMSetError(error, 3, @"Refusing to overwrite an existing or changed workflow.");
            return NO;
        }
    }
    NSMutableDictionary *document = [self.pearDocument mutableCopy];
    document[@"actions"] = records;
    NSError *serializationError = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:document
        format:NSPropertyListXMLFormat_v1_0 options:0 error:&serializationError];
    if (!data) {
        if (error) *error = serializationError;
        return NO;
    }
    if (![fm createDirectoryAtPath:contents withIntermediateDirectories:YES
                       attributes:nil error:error]) return NO;
    if (![data writeToFile:documentPath options:NSDataWritingAtomic error:error]) return NO;
    self.pearDocument = document;
    self.pearOriginalActions = [_pearActions copy];
    self.pearSourcePath = [url.path stringByStandardizingPath];
    self.pearSourceData = data;
    return YES;
}
- (NSArray *)actions { return [_pearActions copy]; }
- (void)addAction:(AMAction *)action { [_pearActions addObject:action]; }
- (void)insertAction:(AMAction *)action atIndex:(NSUInteger)index {
    [_pearActions insertObject:action atIndex:index];
}
- (void)removeAction:(AMAction *)action { [_pearActions removeObject:action]; }
+ (id)runWorkflowAtURL:(NSURL *)url withInput:(id)input error:(NSError **)error {
    AMWorkflow *workflow = [[self alloc] initWithContentsOfURL:url error:error];
    if (!workflow) return nil;
    AMSetError(error, 5, @"Workflow execution is not supported.");
    return nil;
}
@end

@implementation AMWorkflowController
- (BOOL)isRunning { return NO; }
- (void)run:(id)sender {
    NSError *error = AMError(5, @"Workflow execution is not supported.");
    if ([self.delegate respondsToSelector:@selector(workflowController:didError:)])
        [self.delegate workflowController:self didError:error];
}
- (void)step:(id)sender { [self run:sender]; }
- (void)stop:(id)sender { /* No execution can be active. */ }
@end

@implementation AMWorkflowView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) self.editable = YES;
    return self;
}
@end
