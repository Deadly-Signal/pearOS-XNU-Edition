#pragma once

/*
 * The pinned PureDarwin SDK publishes the Apple-event IDs and CoreServices
 * implementation but omits the Carbon callback declarations. Keep this
 * narrow ABI declaration available to pearOS clients that register handlers;
 * AEInstallEventHandler is implemented by the built CoreServices framework.
 */

#include <CoreServices/AppleEvents.h>
#include <MacTypes.h>

#ifdef __OBJC__
#import <Foundation/NSAppleEventDescriptor.h>
#else
typedef FourCharCode DescType;
typedef FourCharCode AEKeyword;
typedef FourCharCode AEEventClass;
typedef FourCharCode AEEventID;
typedef SInt16 AEReturnID;
typedef SInt32 AETransactionID;
typedef struct AEDesc {
    DescType descriptorType;
    Handle dataHandle;
} AEDesc;
#endif

typedef AEDesc AppleEvent;
typedef AEDesc AEAddressDesc;

enum {
    kAutoGenerateReturnID = -1,
    kAnyTransactionID = 0,
    kAENoReply = 1,
    kAEDefaultTimeout = -1,
    typeProcessSerialNumber = 'psn ',
};

typedef OSErr (*AEEventHandlerProcPtr)(const AppleEvent *event,
                                       AppleEvent *reply,
                                       SRefCon refcon);

OSErr AECreateDesc(DescType type, const void *data, long size, AEDesc *result);
OSErr AEDisposeDesc(AEDesc *desc);
OSErr AECreateAppleEvent(AEEventClass eventClass, AEEventID eventID,
                         const AEAddressDesc *target, AEReturnID returnID,
                         AETransactionID transactionID, AppleEvent *result);
OSErr AESendMessage(const AppleEvent *event, AppleEvent *reply,
                    int32_t sendMode, long timeOutInTicks);
OSErr AEInstallEventHandler(AEEventClass eventClass,
                            AEEventID eventID,
                            AEEventHandlerProcPtr handler,
                            SRefCon refcon,
                            Boolean isSystemHandler);
