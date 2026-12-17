/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_APPKIT_NSGEOMETRY_H
#define PEAROS_APPKIT_NSGEOMETRY_H

#import <CoreGraphics/CGGeometry.h>

/*
 * AppKit geometry values are based on CoreGraphics scalar types. This is the
 * public four-edge inset value used by layouts and screen safe-area queries.
 */
typedef struct {
	CGFloat top;
	CGFloat left;
	CGFloat bottom;
	CGFloat right;
} NSEdgeInsets;

static const NSEdgeInsets NSEdgeInsetsZero = { 0, 0, 0, 0 };

static inline NSEdgeInsets
NSEdgeInsetsMake(CGFloat top, CGFloat left, CGFloat bottom, CGFloat right)
{
	return (NSEdgeInsets){ top, left, bottom, right };
}

#endif /* PEAROS_APPKIT_NSGEOMETRY_H */
