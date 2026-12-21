#pragma once

/* Keep PureDarwin's open WebKit declarations as the implementation contract,
 * then supplement the browser navigation/data-store API omitted by its compact
 * umbrella headers. */
#include_next <WebKit/WebKit.h>

@class WKWebsiteDataStore;

@interface WKWebViewConfiguration (PearOSPublicAPI)
@property (nonatomic, strong) WKWebsiteDataStore *websiteDataStore;
@end

@interface WKWebView (PearOSPublicAPI)
@property (nonatomic, readonly) BOOL canGoBack;
@property (nonatomic, readonly) BOOL canGoForward;
@property (nonatomic, readonly, copy) NSURL *URL;
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly) double estimatedProgress;
@property CGFloat pageZoom;
@property BOOL allowsBackForwardNavigationGestures;
@property BOOL allowsMagnification;
- (nullable WKNavigation *)goBack;
- (nullable WKNavigation *)goForward;
- (nullable WKNavigation *)reload;
- (nullable WKNavigation *)reloadFromOrigin;
- (void)takeSnapshotWithConfiguration:(nullable id)configuration
                    completionHandler:(void (^)(NSImage * _Nullable, NSError * _Nullable))completionHandler;
@end

typedef NS_ENUM(NSInteger, WKNavigationActionPolicy) {
    WKNavigationActionPolicyCancel = 0,
    WKNavigationActionPolicyAllow = 1,
    WKNavigationActionPolicyDownload = 2
};
typedef NS_ENUM(NSInteger, WKNavigationResponsePolicy) {
    WKNavigationResponsePolicyCancel = 0,
    WKNavigationResponsePolicyAllow = 1,
    WKNavigationResponsePolicyDownload = 2
};
typedef NS_ENUM(NSInteger, WKNavigationType) {
    WKNavigationTypeLinkActivated = 0
};

@class WKDownload, WKNavigationAction, WKNavigationResponse, WKFrameInfo,
    WKOpenPanelParameters, WKWindowFeatures;
@protocol WKDownloadDelegate <NSObject>
- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                 suggestedFilename:(NSString *)filename
                 completionHandler:(void (^)(NSURL *destinationURL))completionHandler;
- (void)downloadDidFinish:(WKDownload *)download;
- (void)download:(WKDownload *)download didFailWithError:(NSError *)error
      resumeData:(nullable NSData *)resumeData;
@end
@interface WKDownload : NSObject
@property (nonatomic, weak, nullable) id<WKDownloadDelegate> delegate;
@end
@interface WKNavigationAction : NSObject
@property (nonatomic, readonly) BOOL shouldPerformDownload;
@property (nonatomic, readonly) WKNavigationType navigationType;
@property (nonatomic, readonly) NSEventModifierFlags modifierFlags;
@property (nonatomic, readonly) NSURLRequest *request;
@end
@interface WKNavigationResponse : NSObject
@property (nonatomic, readonly) BOOL canShowMIMEType;
@end
@interface WKFrameInfo : NSObject
@property (nonatomic, readonly) NSURLRequest *request;
@end
@interface WKOpenPanelParameters : NSObject
@property (nonatomic, readonly) BOOL allowsMultipleSelection;
@property (nonatomic, readonly) BOOL allowsDirectories;
@end
@interface WKWindowFeatures : NSObject
@end
