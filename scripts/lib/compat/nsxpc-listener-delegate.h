/*
 * PureDarwin's open NSXPC headers currently omit this public Foundation
 * delegate protocol. Supply its SDK declaration only for targets that lack it.
 */
#import <Foundation/Foundation.h>

@protocol NSXPCListenerDelegate <NSObject>
@optional
- (BOOL)listener:(NSXPCListener *)listener
    shouldAcceptNewConnection:(NSXPCConnection *)newConnection;
@end
