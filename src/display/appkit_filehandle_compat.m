/*
 * Foundation on the current image provides the notification-based file-handle
 * reader but not NSFileHandle's readabilityHandler convenience API. Bridge the
 * latter to the implemented readInBackgroundAndNotify contract for AppKit
 * clients, and provide Apple's null-device convenience constructor.
 */
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface NSFileHandle (PearReadabilityCompatibility)
+ (instancetype)fileHandleForNullDevice;
@property (nonatomic, copy, nullable) void (^readabilityHandler)(NSFileHandle *handle);
- (void)_pearHandleReadCompletion:(NSNotification *)notification;
@end

static char kPearReadabilityHandler;
static char kPearAvailableData;

@implementation NSFileHandle (PearReadabilityCompatibility)

+ (instancetype)fileHandleForNullDevice
{
    return [self fileHandleForWritingAtPath:@"/dev/null"];
}

- (void (^)(NSFileHandle *))readabilityHandler
{
    return objc_getAssociatedObject(self, &kPearReadabilityHandler);
}

- (void)setReadabilityHandler:(void (^)(NSFileHandle *))handler
{
    BOOL wasReading = self.readabilityHandler != nil;
    objc_setAssociatedObject(self, &kPearReadabilityHandler, [handler copy],
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (!handler) {
        if (wasReading) {
            [[NSNotificationCenter defaultCenter]
                removeObserver:self
                          name:NSFileHandleReadCompletionNotification
                        object:self];
        }
        objc_setAssociatedObject(self, &kPearAvailableData, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    if (!wasReading) {
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(_pearHandleReadCompletion:)
                   name:NSFileHandleReadCompletionNotification
                 object:self];
        [self readInBackgroundAndNotify];
    }
}

- (void)_pearHandleReadCompletion:(NSNotification *)notification
{
    NSData *data = notification.userInfo[NSFileHandleNotificationDataItem];
    objc_setAssociatedObject(self, &kPearAvailableData, data,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void (^handler)(NSFileHandle *) = self.readabilityHandler;
    if (handler)
        handler(self);

    /* A handler can clear itself on EOF; otherwise continue watching the pipe. */
    if (self.readabilityHandler) {
        if (data.length)
            [self readInBackgroundAndNotify];
        else
            self.readabilityHandler = nil;
    }
}

- (NSData *)availableData
{
    NSData *data = objc_getAssociatedObject(self, &kPearAvailableData);
    if (data) {
        objc_setAssociatedObject(self, &kPearAvailableData, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return data;
    }
    return [self readDataToEndOfFile];
}

@end
