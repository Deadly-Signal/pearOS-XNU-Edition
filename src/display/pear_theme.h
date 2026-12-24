/* SPDX-License-Identifier: MIT
 * Shared appearance contract for the pearOS AppKit implementation.
 *
 * Every shared drawing provider (OpenColors, OpenTheme, OpenBackend, table
 * and control drawing, window chrome, toolbar) asks these helpers instead of
 * assuming the dark palette.  The system appearance comes from the same
 * place the real desktop keeps it (NSGlobalDomain AppleInterfaceStyle and
 * the SkyLight theme), while a window or view may override it with
 * -setAppearance:/NSAppearance.  The current drawing appearance
 * (NSAppearance.currentDrawingAppearance) wins so drawing code stays correct
 * during a per-window redraw.
 */
#ifndef PEAR_THEME_H
#define PEAR_THEME_H

#import <AppKit/NSAppearance.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSView.h>

#ifdef __cplusplus
extern "C" {
#endif

/* YES when the appearance that should be used for drawing right now is dark.
 * Order: currentDrawingAppearance, explicit object overrides, system theme.
 * The system theme defaults to light when no preference is present, matching
 * the pearOS desktop reference images. */
BOOL PearThemeIsDark(void);
BOOL PearThemeObjectIsDark(id object);
BOOL PearThemeWindowIsDark(NSWindow *window);

/* Push/pop the appearance used while drawing one window.  Save the previous
 * currentDrawingAppearance and restore it afterwards. */
NSAppearance *PearThemePushWindowAppearance(NSWindow *window);
void PearThemePopAppearance(NSAppearance *previous);

/* Convenience colors that follow PearThemeIsDark(). */
NSColor *PearThemeColor(CGFloat lightWhite, CGFloat darkWhite, CGFloat alpha);
NSColor *PearThemeLabelColor(void);
NSColor *PearThemeSecondaryLabelColor(void);
NSColor *PearThemeWindowBackgroundColor(void);
NSColor *PearThemeTextBackgroundColor(void);
NSColor *PearThemeSeparatorColor(void);
void PearThemeRedrawAllWindows(void);

#ifdef __cplusplus
}
#endif

#endif
