/* SPDX-License-Identifier: MIT
 * CoreDock client for the pearOS Dock (com.apple.dock.server).
 *
 * AppKit calls this when a window is minimized so the Dock creates a
 * minimized tile (message 96508); the Dock sends SelectWindow (97000) back on
 * the registered client port so the application can deminiaturize its window.
 * The wire layout is the one pearOS-apps/dock-cocoa/DockServer.m reads.
 */
#ifndef PEAROS_DOCK_CLIENT_H
#define PEAROS_DOCK_CLIENT_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*PearDockRestoreCallback)(uint32_t windowID, void *context);

/* Register a client port once (message 96519) and start the receive thread. */
bool PearDockRegisterClient(void);

/* Install the callback invoked on the main queue when SelectWindow (97000)
 * asks this application to bring a window back. */
void PearDockSetRestoreCallback(PearDockRestoreCallback callback, void *context);

/* Ask the Dock to minimize a window (message 96508). title may be NULL. */
bool PearDockMinimizeWindow(uint32_t windowID, const char *title, bool animate);

/* Tell the Dock to drop the minimized tile (restore path, best effort). */
void PearDockNoteWindowRestored(uint32_t windowID);

#ifdef __cplusplus
}
#endif

#endif /* PEAROS_DOCK_CLIENT_H */
