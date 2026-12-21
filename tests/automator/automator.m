/* Run against the open Automator, Foundation and AppKit frameworks. */
#import <Automator/Automator.h>
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

/* Compare plist structure directly; don't rely on NSDictionary's bridged
 * -isEqual: implementation for nested values in this compatibility runtime. */
static BOOL AMPropertyListEqual(id left, id right) {
    if (left == right) return YES;
    if (!left || !right) return NO;

    if ([left isKindOfClass:[NSString class]] &&
        [right isKindOfClass:[NSString class]])
        return [(NSString *)left compare:(NSString *)right] == NSOrderedSame;

    if ([left isKindOfClass:[NSData class]] &&
        [right isKindOfClass:[NSData class]]) {
        NSData *leftData = left;
        NSData *rightData = right;
        return leftData.length == rightData.length &&
            (leftData.length == 0 ||
             memcmp(leftData.bytes, rightData.bytes, leftData.length) == 0);
    }

    if ([left isKindOfClass:[NSNumber class]] &&
        [right isKindOfClass:[NSNumber class]]) {
        BOOL leftBoolean = CFGetTypeID((__bridge CFTypeRef)left) == CFBooleanGetTypeID();
        BOOL rightBoolean = CFGetTypeID((__bridge CFTypeRef)right) == CFBooleanGetTypeID();
        return leftBoolean == rightBoolean &&
            [(NSNumber *)left compare:(NSNumber *)right] == NSOrderedSame;
    }

    if ([left isKindOfClass:[NSArray class]] &&
        [right isKindOfClass:[NSArray class]]) {
        NSArray *leftArray = left;
        NSArray *rightArray = right;
        if (leftArray.count != rightArray.count) return NO;
        for (NSUInteger i = 0; i < leftArray.count; i++)
            if (!AMPropertyListEqual(leftArray[i], rightArray[i])) return NO;
        return YES;
    }

    if ([left isKindOfClass:[NSDictionary class]] &&
        [right isKindOfClass:[NSDictionary class]]) {
        NSDictionary *leftDictionary = left;
        NSDictionary *rightDictionary = right;
        if (leftDictionary.count != rightDictionary.count) return NO;
        for (id key in leftDictionary) {
            id rightValue = rightDictionary[key];
            if (!rightValue || !AMPropertyListEqual(leftDictionary[key], rightValue))
                return NO;
        }
        return YES;
    }

    return NO;
}

@interface ErrorObserver : NSObject <AMWorkflowControllerDelegate>
@property (strong) NSError *error;
@property BOOL completed;
@end
@implementation ErrorObserver
- (void)workflowController:(AMWorkflowController *)controller didError:(NSError *)error {
    self.error = error;
}
- (void)workflowControllerDidRun:(AMWorkflowController *)controller {
    self.completed = YES;
}
@end

int main(void) {
    @autoreleasepool {
        assert([@"Åinu" localizedCaseInsensitiveContainsString:@"AINU"]);
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [[NSProcessInfo processInfo] globallyUniqueString]];
        NSString *actionContents = [root stringByAppendingPathComponent:@"Example.action/Contents"];
        NSError *error = nil;
        assert([fm createDirectoryAtPath:actionContents withIntermediateDirectories:YES
                             attributes:nil error:&error]);
        assert([@{@"AMName": @"Example"} writeToFile:
            [actionContents stringByAppendingPathComponent:@"Info.plist"] atomically:YES]);
        NSURL *actionURL = [NSURL fileURLWithPath:[actionContents stringByDeletingLastPathComponent]];
        AMBundleAction *action = [[AMBundleAction alloc] initWithContentsOfURL:actionURL error:&error];
        assert(action && [action.name isEqual:@"Example"]);
        AMWorkflow *workflow = [AMWorkflow new];
        [workflow addAction:action];
        [workflow insertAction:action atIndex:0];
        assert(workflow.actions.count == 2);
        [workflow removeAction:action];
        assert(workflow.actions.count == 0);
        [workflow addAction:action];
        NSURL *url = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"Test.workflow"]];
        assert([workflow writeToURL:url error:&error]);
        AMWorkflow *loaded = [[AMWorkflow alloc] initWithContentsOfURL:url error:&error];
        assert(loaded.actions.count == 1 && [loaded.actions[0].name isEqual:@"Example"]);
        NSString *document = [url.path stringByAppendingPathComponent:@"Contents/document.wflow"];
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:document];
        assert([saved[@"actions"][0][@"action"][@"ActionName"] isEqual:@"Example"]);
        error = nil;
        assert(![AMWorkflow runWorkflowAtURL:url withInput:nil error:&error] && error);
        ErrorObserver *observer = [ErrorObserver new];
        AMWorkflowController *controller = [AMWorkflowController new];
        controller.delegate = observer;
        controller.workflow = loaded;
        [controller run:nil];
        assert(observer.error && !observer.completed && !controller.running);
        /* Observed Apple-style records are preserved even when bundles are missing. */
        NSURL *fixtureURL = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"Fixture.workflow"]];
        NSString *fixtureContents = [fixtureURL.path stringByAppendingPathComponent:@"Contents"];
        assert([fm createDirectoryAtPath:fixtureContents withIntermediateDirectories:YES
                             attributes:nil error:&error]);
        NSString *fixturePath = [fixtureContents stringByAppendingPathComponent:@"document.wflow"];
        NSDictionary *fixture = @{
            @"AMDocumentVersion": @"2",
            @"unknown": @{@"bytes": [@"value" dataUsingEncoding:NSUTF8StringEncoding]},
            @"workflowMetaData": @{@"workflowTypeIdentifier": @"example", @"extra": @42},
            @"connectors": @{@"source": @{@"destination": @"unknown"}},
            @"actions": @[@{@"isViewVisible": @YES, @"wrapperExtra": @"keep",
                @"action": @{@"ActionName": @"Missing", @"BundleIdentifier": @"example.missing",
                             @"ActionParameters": @{@"custom": @[@"one", @2]},
                             @"unknownActionField": @"keep"}}]
        };
        assert([fixture writeToFile:fixturePath atomically:YES]);
        AMWorkflow *preserved = [[AMWorkflow alloc] initWithContentsOfURL:fixtureURL error:&error];
        assert(preserved && preserved.actions.count == 1);
        assert([preserved.actions[0].name isEqual:@"Missing"]);
        NSURL *copyURL = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"Copy.workflow"]];
        assert([preserved writeToURL:copyURL error:&error]);
        NSDictionary *copy = [NSDictionary dictionaryWithContentsOfFile:
            [copyURL.path stringByAppendingPathComponent:@"Contents/document.wflow"]];
        if (!AMPropertyListEqual(copy, fixture)) {
            /* Show which observed field failed its loss-preserving round trip. */
            for (id key in fixture) {
                id expected = fixture[key];
                id actual = copy[key];
                if (!AMPropertyListEqual(expected, actual)) {
                    NSString *expectedText = [expected description];
                    NSString *actualText = [actual description];
                    fprintf(stderr,
                        "AutomatorWorkflowRoundTripMismatch key=%s expected=%s actual=%s\n",
                        [[key description] UTF8String] ?: "(null)",
                        [expectedText UTF8String] ?: "(null)",
                        [actualText UTF8String] ?: "(missing)");
                }
            }
        }
        assert(AMPropertyListEqual(copy, fixture));
        [preserved addAction:action];
        error = nil;
        assert(![preserved writeToURL:copyURL error:&error] && error);
        NSDictionary *unchangedCopy = [NSDictionary dictionaryWithContentsOfFile:
            [copyURL.path stringByAppendingPathComponent:@"Contents/document.wflow"]];
        assert(AMPropertyListEqual(unchangedCopy, fixture));
        /* Save As never replaces an unrelated existing bundle. */
        error = nil;
        assert(![workflow writeToURL:fixtureURL error:&error] && error);
        assert(AMPropertyListEqual(
            [NSDictionary dictionaryWithContentsOfFile:fixturePath], fixture));
        /* An external edit to the opened file must not be overwritten. */
        assert(([@{@"actions": @[], @"external": @YES}
            writeToFile:document atomically:YES]));
        error = nil;
        assert(![workflow writeToURL:url error:&error] && error);
        assert([[NSDictionary dictionaryWithContentsOfFile:document][@"external"] boolValue]);
        assert([@{@"actions": @[]} writeToFile:document atomically:YES]);
        error = nil;
        assert(![workflow writeToURL:url error:&error] && error);
        assert([@"not a plist" writeToFile:document atomically:YES
                                 encoding:NSUTF8StringEncoding error:&error]);
        error = nil;
        assert(![[AMWorkflow alloc] initWithContentsOfURL:url error:&error] && error);
        assert([@{@"actions": @[@{@"action": @"invalid"}]} writeToFile:document atomically:YES]);
        error = nil;
        assert(![[AMWorkflow alloc] initWithContentsOfURL:url error:&error] && error);
        assert([fm removeItemAtPath:root error:&error]);
        puts("AutomatorFrameworkTest: PASS workflow preservation and fail-closed behavior");
    }
    return 0;
}
