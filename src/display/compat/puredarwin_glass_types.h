/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PUREDARWIN_GLASS_TYPES_H
#define PEAROS_PUREDARWIN_GLASS_TYPES_H

/*
 * The pinned pearOS NSView header predates AppKit's autoresizing-mask
 * declarations. PureDarwin's NSGlassEffectView uses these public AppKit bits
 * when it installs its content view; keep their standard ABI values here
 * until the upstream header exports them.
 */
#ifndef NSViewWidthSizable
#define NSViewWidthSizable (1UL << 1)
#endif
#ifndef NSViewHeightSizable
#define NSViewHeightSizable (1UL << 4)
#endif

#endif /* PEAROS_PUREDARWIN_GLASS_TYPES_H */
