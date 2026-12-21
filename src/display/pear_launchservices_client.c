/* SPDX-License-Identifier: MIT
 * LaunchServices session client for pearOS launchservicesd.
 *
 * The open PureDarwin CoreServices.framework implements directory-scan launch
 * lookup, but not the session client that Dock's DockRunning.m resolves through
 * dlsym (_LSCopyRunningApplicationArray / _LSCopyApplicationInformation) and
 * that AppKit uses to check in. This file implements that small client over
 * the plain XPC dictionary protocol of pearos-launchservices/launchservicesd
 * (research/docs/LAUNCHSERVICES-WIRE.md section 6).
 */
#include "pear_launchservices_client.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFRuntime.h>
#include <xpc/xpc.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* CoreFoundation's XPC bridge is exported by libCoreFoundation but is not in
 * the public SDK umbrella on every toolchain snapshot. */
extern CFTypeRef _CFXPCCreateCFObjectFromXPCObject(xpc_object_t object);
extern xpc_object_t _CFXPCCreateXPCObjectFromCFObject(CFTypeRef object);

#define LS_SERVICE "com.apple.coreservices.launchservicesd"
#define LS_CLIENT_VERSION 0x10900000ULL

/* ASN object: high 1 is a pid ASN (low = pid), high 0 is an application ASN. */
struct __LSASN {
    CFRuntimeBase base;
    uint32_t high;
    uint32_t low;
};

static CFTypeID sASNTypeID = _kCFRuntimeNotATypeID;
static CFRuntimeClass sASNClass = {
    0, "__LSASN", NULL, NULL, NULL, NULL, NULL, NULL, NULL
};

CFTypeID _LSASNGetTypeID(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sASNTypeID = _CFRuntimeRegisterClass(&sASNClass);
    });
    return sASNTypeID;
}

LSASNRef PearLSASNCreate(uint32_t high, uint32_t low)
{
    struct __LSASN *asn = (struct __LSASN *)_CFRuntimeCreateInstance(
        kCFAllocatorDefault, _LSASNGetTypeID(),
        sizeof(struct __LSASN) - sizeof(CFRuntimeBase), NULL);
    if (!asn) return NULL;
    asn->high = high;
    asn->low = low;
    return asn;
}

LSASNRef _LSASNCreateWithPid(CFAllocatorRef allocator, pid_t pid)
{
    (void)allocator;
    return PearLSASNCreate(1, (uint32_t)pid);
}

LSASNRef _LSGetCurrentApplicationASN(void)
{
    return PearLSASNCreate(0, 2);	/* the caller's own application ASN */
}

static bool asnParts(LSASNRef asn, uint32_t *high, uint32_t *low)
{
    if (!asn || CFGetTypeID((CFTypeRef)asn) != _LSASNGetTypeID()) return false;
    if (high) *high = asn->high;
    if (low) *low = asn->low;
    return true;
}

Boolean _LSASNExtractHighAndLowParts(LSASNRef asn, uint32_t *high, uint32_t *low)
{
    return asnParts(asn, high, low);
}

static uint64_t asnValue(LSASNRef asn)
{
    uint32_t high = 0, low = 0;
    if (!asnParts(asn, &high, &low)) return 0;
    return ((uint64_t)high << 32) | (uint64_t)low;
}

/* ---------------------------------------------------------------- XPC transport */

static xpc_connection_t sConnection;
static pthread_mutex_t sConnectionLock = PTHREAD_MUTEX_INITIALIZER;

static void pearLSConnectionHandler(xpc_object_t event)
{
    /* The daemon only sends replies to requests; ignore asynchronous errors
     * so a restart of launchservicesd does not abort the application. */
    (void)event;
}

static xpc_connection_t lsConnection(void)
{
    pthread_mutex_lock(&sConnectionLock);
    if (!sConnection) {
        xpc_connection_t c = xpc_connection_create_mach_service(
            LS_SERVICE, NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
        if (c) {
            xpc_connection_set_event_handler(c, ^(xpc_object_t event) {
                pearLSConnectionHandler(event);
            });
            xpc_connection_resume(c);
            sConnection = c;
        }
    }
    xpc_connection_t result = sConnection;
    pthread_mutex_unlock(&sConnectionLock);
    return result;
}

static xpc_object_t lsRequest(int64_t command, void (^configure)(xpc_object_t message))
{
    xpc_connection_t c = lsConnection();
    if (!c) return NULL;
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    if (!message) return NULL;
    xpc_dictionary_set_int64(message, "command", command);
    xpc_dictionary_set_int64(message, "session", kPearLSDefaultSessionID);
    if (configure) configure(message);
    xpc_object_t reply = xpc_connection_send_message_with_reply_sync(c, message);
    xpc_release(message);
    if (!reply) return NULL;
    if (xpc_get_type(reply) == XPC_TYPE_ERROR) {
        xpc_release(reply);
        return NULL;
    }
    return reply;
}

static bool replySuccess(xpc_object_t reply)
{
    return reply && xpc_get_type(reply) == XPC_TYPE_DICTIONARY &&
        xpc_dictionary_get_bool(reply, "success");
}

static xpc_object_t lsRequestReply(int64_t command, void (^configure)(xpc_object_t message))
{
    xpc_object_t reply = lsRequest(command, configure);
    if (!reply) return NULL;
    if (!replySuccess(reply)) {
        xpc_release(reply);
        return NULL;
    }
    return reply;
}

static CFTypeRef copyReplyValue(xpc_object_t reply, const char *key)
{
    xpc_object_t value = xpc_dictionary_get_value(reply, key);
    if (!value) return NULL;
    return _CFXPCCreateCFObjectFromXPCObject(value);
}

/* uint32 ASN low halves from 310/320/330 replies become CFArray of LSASN. */
static CFArrayRef copyASNArray(xpc_object_t reply, const char *key)
{
    xpc_object_t values = xpc_dictionary_get_value(reply, key);
    if (!values || xpc_get_type(values) != XPC_TYPE_ARRAY) return NULL;
    size_t count = xpc_array_get_count(values);
    CFMutableArrayRef result = CFArrayCreateMutable(kCFAllocatorDefault, (CFIndex)count,
        &kCFTypeArrayCallBacks);
    if (!result) return NULL;
    for (size_t i = 0; i < count; i++) {
        uint64_t asn = xpc_array_get_uint64(values, i);
        LSASNRef object = PearLSASNCreate((uint32_t)(asn >> 32), (uint32_t)asn);
        if (!object) continue;
        CFArrayAppendValue(result, object);
        CFRelease(object);
    }
    return result;
}

static xpc_object_t copyCFAsXPC(CFTypeRef object)
{
    if (!object) return NULL;
    return _CFXPCCreateXPCObjectFromCFObject(object);
}

/* ---------------------------------------------------------------- LaunchServices SPI */

CFArrayRef _LSCopyRunningApplicationArray(int session)
{
    (void)session;	/* -2 and the caller's audit session are normalized by the daemon */
    xpc_object_t reply = lsRequestReply(310, NULL);
    if (!reply) return NULL;
    CFArrayRef result = copyASNArray(reply, "result");
    xpc_release(reply);
    return result;
}

CFArrayRef _LSCopyApplicationArrayInFrontToBackOrder(int session, uint32_t includeHidden)
{
    (void)session;
    xpc_object_t reply = lsRequestReply(320, ^(xpc_object_t m) {
        xpc_dictionary_set_bool(m, "includehidden", includeHidden != 0);
    });
    if (!reply) return NULL;
    CFArrayRef result = copyASNArray(reply, "result");
    xpc_release(reply);
    return result;
}

LSASNRef _LSCopyFrontApplication(int session)
{
    (void)session;
    xpc_object_t reply = lsRequestReply(300, NULL);
    if (!reply) return NULL;
    LSASNRef result = NULL;
    if (xpc_dictionary_get_value(reply, "asn")) {
        uint64_t asn = xpc_dictionary_get_uint64(reply, "asn");
        result = PearLSASNCreate((uint32_t)(asn >> 32), (uint32_t)asn);
    }
    xpc_release(reply);
    return result;
}

CFDictionaryRef _LSCopyApplicationInformation(int session, LSASNRef asn, CFArrayRef keys)
{
    (void)session;
    uint64_t value = asnValue(asn);
    if (!value) return NULL;
    xpc_object_t reply = lsRequestReply(360, ^(xpc_object_t m) {
        xpc_dictionary_set_uint64(m, "asn", value);
        if (keys) {
            xpc_object_t xkeys = copyCFAsXPC((CFTypeRef)keys);
            if (xkeys) {
                xpc_dictionary_set_value(m, "restrictto", xkeys);
                xpc_release(xkeys);
            }
        }
    });
    if (!reply) return NULL;
    CFTypeRef result = copyReplyValue(reply, "result");
    xpc_release(reply);
    if (!result || CFGetTypeID(result) != CFDictionaryGetTypeID()) {
        if (result) CFRelease(result);
        return NULL;
    }
    return (CFDictionaryRef)result;
}

CFTypeRef _LSCopyApplicationInformationItem(int session, LSASNRef asn, CFStringRef key)
{
    if (!key) return NULL;
    const void *values[1] = { key };
    CFArrayRef restrictKeys = CFArrayCreate(kCFAllocatorDefault, values, 1, &kCFTypeArrayCallBacks);
    if (!restrictKeys) return NULL;
    CFDictionaryRef info = _LSCopyApplicationInformation(session, asn, restrictKeys);
    CFRelease(restrictKeys);
    if (!info) return NULL;
    CFTypeRef result = CFDictionaryGetValue(info, key);
    if (result) CFRetain(result);
    CFRelease(info);
    return result;
}

CFArrayRef _LSCopyMatchingApplications(int session, CFDictionaryRef criteria)
{
    (void)session;
    xpc_object_t xcrit = copyCFAsXPC((CFTypeRef)criteria);
    if (!xcrit) return NULL;
    xpc_object_t reply = lsRequestReply(330, ^(xpc_object_t m) {
        xpc_dictionary_set_value(m, "criteria", xcrit);
    });
    xpc_release(xcrit);
    if (!reply) return NULL;
    CFArrayRef result = copyASNArray(reply, "result");
    xpc_release(reply);
    return result;
}

Boolean _LSIsApplicationRunning(int session, LSASNRef asn)
{
    CFDictionaryRef info = _LSCopyApplicationInformation(session, asn, NULL);
    if (!info) return false;
    CFRelease(info);
    return true;
}

CFDictionaryRef _LSApplicationCheckIn(int session, CFDictionaryRef info)
{
    (void)session;
    xpc_object_t xinfo = copyCFAsXPC((CFTypeRef)info);
    if (!xinfo) return NULL;
    xpc_object_t reply = lsRequestReply(500, ^(xpc_object_t m) {
        xpc_dictionary_set_value(m, "info", xinfo);
    });
    xpc_release(xinfo);
    if (!reply) return NULL;
    CFTypeRef result = copyReplyValue(reply, "result");
    xpc_release(reply);
    if (!result || CFGetTypeID(result) != CFDictionaryGetTypeID()) {
        if (result) CFRelease(result);
        return NULL;
    }
    return (CFDictionaryRef)result;
}

Boolean _LSSetApplicationInformation(int session, LSASNRef asn, CFDictionaryRef info,
    CFDictionaryRef *outInfo)
{
    (void)session;
    uint64_t value = asnValue(asn);
    if (!value || !info) return false;
    xpc_object_t xinfo = copyCFAsXPC((CFTypeRef)info);
    if (!xinfo) return false;
    xpc_object_t reply = lsRequestReply(510, ^(xpc_object_t m) {
        xpc_dictionary_set_uint64(m, "asn", value);
        xpc_dictionary_set_value(m, "info", xinfo);
    });
    xpc_release(xinfo);
    if (!reply) return false;
    if (outInfo) {
        CFTypeRef result = copyReplyValue(reply, "info");
        if (result && CFGetTypeID(result) == CFDictionaryGetTypeID())
            *outInfo = (CFDictionaryRef)result;
        else if (result)
            CFRelease(result);
    }
    xpc_release(reply);
    return true;
}

Boolean _LSSignalApplicationReady(int session, LSASNRef asn)
{
    (void)session;
    uint64_t value = asnValue(asn);
    if (!value) return false;
    xpc_object_t reply = lsRequestReply(520, ^(xpc_object_t m) {
        xpc_dictionary_set_uint64(m, "asn", value);
    });
    if (!reply) return false;
    xpc_release(reply);
    return true;
}

int _LSApplicationQuitting(int session, LSASNRef asn, int flags)
{
    (void)session;
    (void)flags;
    uint64_t value = asnValue(asn);
    if (!value) return -1;
    xpc_object_t reply = lsRequestReply(590, ^(xpc_object_t m) {
        xpc_dictionary_set_uint64(m, "asn", value);
        xpc_dictionary_set_int64(m, "exitstatus", 0);
    });
    if (!reply) return -1;
    xpc_release(reply);
    return 0;
}
