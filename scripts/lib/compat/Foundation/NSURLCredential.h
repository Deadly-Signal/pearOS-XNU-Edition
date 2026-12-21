#pragma once

/*
 * FoundationAdds imports this public class header by its Apple SDK name.
 * PureDarwin publishes the same declarations in
 * NSURLAuthenticationChallenge.h, so forward to that header instead of
 * copying its contents and defining NSURLCredential twice.
 */
#import <Foundation/NSURLAuthenticationChallenge.h>
