/*
 * PureDarwin's open SDK does not provide a CoreServices umbrella. Keep the
 * public Foundation and Core Graphics declarations available to clients that
 * import the umbrella, with pearOS-specific client ABI declarations kept in
 * their dedicated compatibility headers.
 */
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>
