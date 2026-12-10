#ifndef _CODESIGNATURE_ENTITLEMENTS_H
#define _CODESIGNATURE_ENTITLEMENTS_H

/*
 * Compatibility shim for xnu-12377.
 *
 * <CodeSignature/Entitlements.h> lives in Apple's closed CodeSignature
 * framework.  XNU only needs these four entitlement name strings to gate the
 * hardened web-browser-engine features.  The values are the public entitlement
 * identifiers; nothing here acts on them unless a process actually carries the
 * entitlement.
 *
 * SPDX-License-Identifier: MIT
 */

#define kCSWebBrowserHostEntitlement       "com.apple.developer.web-browser-engine.host"
#define kCSWebBrowserGPUEntitlement        "com.apple.developer.web-browser-engine.rendering"
#define kCSWebBrowserNetworkEntitlement    "com.apple.developer.web-browser-engine.networking"
#define kCSWebBrowserWebContentEntitlement "com.apple.developer.web-browser-engine.webcontent"

#endif /* _CODESIGNATURE_ENTITLEMENTS_H */
