/* SPDX-License-Identifier: MIT
 * CoreDock client for AppKit: register a client port with the Dock and send
 * CoreDockMinimizeItemsWithTitle. See pear_dock_client.h and
 * pearOS-apps/dock-cocoa/DockServer.m for the request layouts.
 */
#import "pear_dock_client.h"

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <mach/mach.h>
#import <servers/bootstrap.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

extern mach_port_t bootstrap_port;

/* CoreDock's MIG message ids (DockServer.m). */
enum {
    kDockMsgRegisterClient = 96519,
    kDockMsgMinimizeItemsWithTitle = 96508,
    kDockMsgSelectWindow = 97000,
    kDockMsgTransactionComplete = 97003,
};

/* MIG NDR record type comes from mach/ndr.h via the Mach headers. */

/* ARC must keep the receive source alive after registration returns. */
static dispatch_source_t sDockSource;
static mach_port_t sServerPort = MACH_PORT_NULL;
static mach_port_t sReceivePort = MACH_PORT_NULL;
static atomic_bool sRegistered;
static atomic_uint_fast32_t sNextTransaction = 1;
static PearDockRestoreCallback sRestoreCallback;
static void *sRestoreContext;

bool PearDockRegisterClient(void)
{
    bool expected = false;
    if (!atomic_compare_exchange_strong(&sRegistered, &expected, true)) {
        return sReceivePort != MACH_PORT_NULL;
    }

    mach_port_t server = MACH_PORT_NULL;
    if (bootstrap_look_up(bootstrap_port, "com.apple.dock.server", &server) != KERN_SUCCESS ||
        server == MACH_PORT_NULL) {
        fprintf(stderr, "dock-client: com.apple.dock.server unavailable\n");
        return false;
    }

    mach_port_t receive = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &receive) != KERN_SUCCESS) {
        return false;
    }
    if (mach_port_insert_right(mach_task_self(), receive, receive,
            MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), receive);
        return false;
    }

    /* 96519: complex message with one send-right port descriptor at offset 28,
     * then the NDR record at 44 and the process serial number at 48. The Dock
     * stores the port under the PSN so 96508/96509 requests can find it. */
    struct {
        mach_msg_header_t header;
        mach_msg_body_t body;
        mach_msg_port_descriptor_t port;
        char ndr[8];
        uint32_t psn_high;
        uint32_t psn_low;
        uint32_t trailer;
    } request;
    memset(&request, 0, sizeof request);
    request.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) |
        MACH_MSGH_BITS_COMPLEX;
    request.header.msgh_size = (mach_msg_size_t)sizeof request;
    request.header.msgh_remote_port = server;
    request.header.msgh_local_port = MACH_PORT_NULL;
    request.header.msgh_id = kDockMsgRegisterClient;
    request.body.msgh_descriptor_count = 1;
    request.port.name = receive;
    request.port.disposition = MACH_MSG_TYPE_COPY_SEND;
    request.port.type = MACH_MSG_PORT_DESCRIPTOR;
    memcpy(request.ndr, &NDR_record, sizeof request.ndr < sizeof NDR_record ? sizeof request.ndr : sizeof NDR_record);
    /* The current-process pseudo PSN is identical in every client. Use a
     * tagged PID for the Darwin port so each app has its own reply port. */
    request.psn_high = 'pear';
    request.psn_low = getpid();

    kern_return_t kr = mach_msg(&request.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        request.header.msgh_size, 0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "dock-client: register message failed: %s\n", mach_error_string(kr));
        mach_port_deallocate(mach_task_self(), receive);
        return false;
    }

    sServerPort = server;
    sReceivePort = receive;
    fprintf(stderr, "dock-client: registered client port %u\n", (unsigned)receive);

    sDockSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV,
        receive, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sDockSource, ^{
        union {
            mach_msg_header_t header;
            unsigned char bytes[512];
        } message;
        memset(&message, 0, sizeof message);
        kern_return_t r = mach_msg(&message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
            0, sizeof message, receive, 100, MACH_PORT_NULL);
        if (r != KERN_SUCCESS) {
            fprintf(stderr, "dock-client: receive failed: %s\n", mach_error_string(r));
            return;
        }
        if (message.header.msgh_id == kDockMsgSelectWindow && message.header.msgh_size >= 36) {
            uint32_t windowID = 0;
            memcpy(&windowID, message.bytes + 32, sizeof windowID);
            PearDockRestoreCallback callback = sRestoreCallback;
            void *context = sRestoreContext;
            fprintf(stderr, "dock-client: SelectWindow %u\n", windowID);
            if (callback) callback(windowID, context);
        } else if (message.header.msgh_id == kDockMsgTransactionComplete) {
            /* Transaction result: nothing to do; the Dock completes the
             * minimize/restore handshake on its own. */
        }
    });
    dispatch_resume(sDockSource);
    return true;
}

void PearDockSetRestoreCallback(PearDockRestoreCallback callback, void *context)
{
    sRestoreCallback = callback;
    sRestoreContext = context;
}

/* Build the DockAlea ("alea" version 3) payload DockParseMinimizeAll expects:
 * an "item" key with the window id, a "title" key with UTF-16LE text, and an
 * "animate" boolean. */
static void appendU32(NSMutableData *data, uint32_t value)
{
    [data appendBytes:&value length:sizeof value];
}

static void appendKey(NSMutableData *data, NSString *key)
{
    appendU32(data, (uint32_t)key.length);
    appendU32(data, 0);
    [data appendData:[key dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
}

static NSData *pearDockMinimizePayload(uint32_t windowID, NSString *title, BOOL animate)
{
    NSMutableData *data = [NSMutableData data];
    [data appendBytes:"alea" length:4];
    appendU32(data, 3);
    appendU32(data, 1);
    appendU32(data, 0);

    /* dictionary header: 4 entries, type markers as in DockAlea test. */
    appendU32(data, 4);
    appendU32(data, 2);
    appendU32(data, 0);
    appendU32(data, 0);
    appendKey(data, @"title");
    appendU32(data, 1);
    appendU32(data, (uint32_t)title.length);
    appendU32(data, 0);
    [data appendData:[title dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
    appendKey(data, @"item");
    appendU32(data, 1);
    appendU32(data, 3);
    appendU32(data, 4);
    appendU32(data, 0);
    appendU32(data, windowID);
    appendKey(data, @"animate");
    appendU32(data, 2);
    appendU32(data, animate ? 1 : 0);
    return data;
}

bool PearDockMinimizeWindow(uint32_t windowID, const char *title, bool animate)
{
    if (windowID == 0) return false;
    if (!PearDockRegisterClient()) return false;

    NSString *label = title ? [NSString stringWithUTF8String:title] : @"Window";
    if (!label.length) label = @"Window";
    NSData *payload = pearDockMinimizePayload(windowID, label, animate ? YES : NO);
    uint32_t payloadSize = (uint32_t)payload.length;
    uint32_t transaction = atomic_fetch_add(&sNextTransaction, 1) + 1;

    /* 96508 layout, matching DockServer.m: header (24), OOL descriptor (16,
     * at 24), NDR at 44, PSN at 52, data size at 60, transaction at 64. The
     * payload follows after the fixed 68-byte body in the same send. */
    struct {
        mach_msg_header_t header;
        mach_msg_body_t body;
        mach_msg_ool_descriptor_t data;
        char ndr[8];
        uint32_t psn_high;
        uint32_t psn_low;
        uint32_t dataSize;
        uint32_t transaction;
    } request;
    memset(&request, 0, sizeof request);
    request.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) |
        MACH_MSGH_BITS_COMPLEX;
    request.header.msgh_size = (mach_msg_size_t)sizeof request;
    request.header.msgh_remote_port = sServerPort;
    request.header.msgh_local_port = MACH_PORT_NULL;
    request.header.msgh_id = kDockMsgMinimizeItemsWithTitle;
    request.body.msgh_descriptor_count = 1;
    request.data.address = (void *)payload.bytes;
    request.data.size = payloadSize;
    request.data.deallocate = 0;
    request.data.copy = MACH_MSG_VIRTUAL_COPY;
    request.data.type = MACH_MSG_OOL_DESCRIPTOR;
    memcpy(request.ndr, &NDR_record, sizeof request.ndr < sizeof NDR_record ? sizeof request.ndr : sizeof NDR_record);
    request.psn_high = 'pear';
    request.psn_low = getpid();
    request.dataSize = payloadSize;
    request.transaction = transaction;

    kern_return_t kr = mach_msg(&request.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        request.header.msgh_size, 0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "dock-client: minimize window %u failed: %s\n",
            windowID, mach_error_string(kr));
        return false;
    }
    fprintf(stderr, "dock-client: minimize window %u title=%s size=%u\n",
        windowID, label.UTF8String, payloadSize);
    return true;
}

void PearDockNoteWindowRestored(uint32_t windowID)
{
    (void)windowID;
    /* The Dock drops its tile when it sends SelectWindow (97000) and sees the
     * application restore the window; there is no separate client request. */
}
