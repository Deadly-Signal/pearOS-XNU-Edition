#pragma once

/*
 * AVKit ships a minimal AVPlayerView in PureDarwin; these declarations expose
 * the additional selectors used by the upstream QuickTime Player source.
 */
#include_next <AVKit/AVKit.h>

typedef NS_ENUM(NSInteger, AVPlayerViewControlsStyle) {
    AVPlayerViewControlsStyleNone = 0,
    AVPlayerViewControlsStyleInline = 1,
    AVPlayerViewControlsStyleFloating = 2,
    AVPlayerViewControlsStyleMinimal = 3
};

@interface AVPlayerView (PearOSAVKitCompatibility)
@property NSInteger controlsStyle;
@property BOOL allowsPictureInPicturePlayback;
@property (readonly) BOOL canBeginTrimming;
- (void)beginTrimmingWithCompletionHandler:(void (^)(BOOL finished))handler;
@end
