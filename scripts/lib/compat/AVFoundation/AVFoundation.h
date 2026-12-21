#pragma once

/*
 * Public capture declarations used by pearOS apps. PureDarwin builds the
 * AVFoundation implementation, but its current source package does not install
 * the framework's public umbrella headers.
 */

#import <Foundation/Foundation.h>
#include <CoreMedia/CMTime.h>
#include <CoreMedia/CMSampleBuffer.h>
#include <CoreAudio/CoreAudioTypes.h>
#include <dispatch/dispatch.h>

static inline CMTimeRange CMTimeRangeFromTimeToTime(CMTime start, CMTime end)
{
    return CMTimeRangeMake(start, CMTimeSubtract(end, start));
}

typedef NSString *AVMediaType;
typedef NSString *AVFileType;
typedef NSString *AVLayerVideoGravity;
typedef NSString *AVCaptureDeviceType;
extern NSString *const AVMediaTypeVideo, *const AVMediaTypeAudio;
extern AVFileType const AVFileTypeQuickTimeMovie, AVFileTypeAppleM4A, AVFileTypeMPEG4;
extern AVLayerVideoGravity const AVLayerVideoGravityResizeAspect,
    AVLayerVideoGravityResizeAspectFill, AVLayerVideoGravityResize;
extern NSString *const AVAssetExportPresetAppleM4A, *const AVAssetExportPreset640x480,
    *const AVAssetExportPreset1280x720, *const AVAssetExportPreset1920x1080,
    *const AVAssetExportPreset3840x2160;
extern NSString *const AVAssetExportPresetPassthrough;
extern NSString *const AVFileTypeQuickTimeMovie;

typedef NS_ENUM(NSInteger, AVAssetExportSessionStatus) {
    AVAssetExportSessionStatusUnknown,
    AVAssetExportSessionStatusWaiting,
    AVAssetExportSessionStatusExporting,
    AVAssetExportSessionStatusCompleted,
    AVAssetExportSessionStatusFailed,
    AVAssetExportSessionStatusCancelled
};

@class AVAsset, AVAssetExportSession, AVAssetTrack, AVPlayer, AVPlayerItem, AVURLAsset;

@interface AVAsset : NSObject
@property (readonly) CMTime duration;
- (NSArray<AVAssetTrack *> *)tracksWithMediaType:(AVMediaType)mediaType;
- (void)loadValuesAsynchronouslyForKeys:(NSArray<NSString *> *)keys
                      completionHandler:(void (^)(void))handler;
@end

@interface AVAssetTrack : NSObject
@property (readonly) CGSize naturalSize;
@property (readonly) CGAffineTransform preferredTransform;
@end

@interface AVURLAsset : AVAsset
+ (instancetype)URLAssetWithURL:(NSURL *)url options:(NSDictionary *)options;
@end

/*
 * Public AVFAudio declarations used by the Voice Memos source. The pinned
 * PureDarwin runtime currently implements recorder denial and audio settings,
 * while playback/file decoding remain runtime capabilities to be completed.
 */
typedef uint32_t AVAudioFrameCount;
typedef int64_t AVAudioFramePosition;

extern NSString *const AVFormatIDKey;
extern NSString *const AVSampleRateKey;
extern NSString *const AVNumberOfChannelsKey;

@class AVAudioFormat, AVAudioPCMBuffer, AVAudioPlayer;

@protocol AVAudioPlayerDelegate <NSObject>
@optional
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player
                         successfully:(BOOL)flag;
@end

@protocol AVAudioRecorderDelegate <NSObject>
@end

@interface AVAudioPlayer : NSObject
@property (assign) id<AVAudioPlayerDelegate> delegate;
@property (readonly, getter=isPlaying) BOOL playing;
@property NSTimeInterval currentTime;
@property (readonly) NSTimeInterval duration;
- (instancetype)initWithContentsOfURL:(NSURL *)url error:(NSError **)error;
- (BOOL)play;
- (void)pause;
- (void)stop;
@end

@interface AVAudioRecorder : NSObject
@property (assign) id<AVAudioRecorderDelegate> delegate;
@property (readonly, getter=isRecording) BOOL recording;
- (instancetype)initWithURL:(NSURL *)url
                    settings:(NSDictionary *)settings
                       error:(NSError **)error;
- (BOOL)record;
- (void)stop;
@end

@interface AVAudioFile : NSObject
@property (readonly) AVAudioFramePosition length;
@property (readonly) AVAudioFormat *processingFormat;
- (instancetype)initForReading:(NSURL *)url error:(NSError **)error;
- (BOOL)readIntoBuffer:(AVAudioPCMBuffer *)buffer error:(NSError **)error;
@end

@interface AVAudioPCMBuffer : NSObject
@property AVAudioFrameCount frameLength;
@property (readonly) float * _Nullable * _Nullable floatChannelData;
- (instancetype)initWithPCMFormat:(AVAudioFormat *)format
                     frameCapacity:(AVAudioFrameCount)frameCapacity;
@end

@interface AVPlayerItem : NSObject
+ (instancetype)playerItemWithAsset:(AVAsset *)asset;
@property (readonly) AVAsset *asset;
@property (readonly) CMTime reversePlaybackEndTime;
@property (readonly) CMTime forwardPlaybackEndTime;
@end

@interface AVPlayer : NSObject
+ (instancetype)playerWithPlayerItem:(AVPlayerItem *)item;
@property (readonly) AVPlayerItem *currentItem;
- (void)play;
- (void)pause;
@end

@interface AVAssetExportSession : NSObject
+ (instancetype)exportSessionWithAsset:(AVAsset *)asset presetName:(NSString *)preset;
@property (copy) NSURL *outputURL;
@property (copy) NSString *outputFileType;
@property CMTimeRange timeRange;
@property (readonly) AVAssetExportSessionStatus status;
@property (readonly) NSError *error;
- (void)exportAsynchronouslyWithCompletionHandler:(void (^)(void))handler;
@end

@class AVCaptureConnection;
@class AVCaptureDevice;
@class AVCaptureDeviceInput;
@class AVCaptureInput;
@class AVCaptureOutput;
@class AVCaptureSession;
@class AVCaptureVideoDataOutput;
@class AVCaptureDeviceDiscoverySession, AVCaptureVideoPreviewLayer;

typedef NS_ENUM(NSInteger, AVCaptureDevicePosition) {
    AVCaptureDevicePositionUnspecified = 0,
    AVCaptureDevicePositionBack = 1,
    AVCaptureDevicePositionFront = 2
};
extern AVCaptureDeviceType const AVCaptureDeviceTypeBuiltInWideAngleCamera,
    AVCaptureDeviceTypeExternal, AVCaptureDeviceTypeContinuityCamera;

@protocol AVCaptureVideoDataOutputSampleBufferDelegate <NSObject>
- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection;
@end

@interface AVCaptureDevice : NSObject
+ (instancetype)defaultDeviceWithMediaType:(NSString *)mediaType;
+ (void)requestAccessForMediaType:(AVMediaType)mediaType
                completionHandler:(void (^)(BOOL granted))handler;
@property (readonly, copy) NSString *localizedName;
@end

@interface AVCaptureDeviceDiscoverySession : NSObject
+ (instancetype)discoverySessionWithDeviceTypes:(NSArray<AVCaptureDeviceType> *)deviceTypes
                                       mediaType:(AVMediaType)mediaType
                                        position:(AVCaptureDevicePosition)position;
@property (readonly, copy) NSArray<AVCaptureDevice *> *devices;
@end

@interface AVCaptureInput : NSObject
@end

@interface AVCaptureOutput : NSObject
@end

@interface AVCaptureDeviceInput : AVCaptureInput
+ (instancetype)deviceInputWithDevice:(AVCaptureDevice *)device
                                error:(NSError **)error;
@end

@interface AVCaptureSession : NSObject
- (BOOL)canAddInput:(AVCaptureInput *)input;
- (void)addInput:(AVCaptureDeviceInput *)input;
- (void)addOutput:(AVCaptureOutput *)output;
- (void)startRunning;
@end

@interface AVCaptureVideoPreviewLayer : CALayer
+ (instancetype)layerWithSession:(AVCaptureSession *)session;
@property (copy) AVLayerVideoGravity videoGravity;
@property (strong) AVCaptureSession *session;
@end

@interface AVCaptureVideoDataOutput : AVCaptureOutput
- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue;
@end
