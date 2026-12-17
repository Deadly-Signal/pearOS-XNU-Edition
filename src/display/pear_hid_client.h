/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PEAR_HID_CLIENT_H
#define PEAROS_PEAR_HID_CLIENT_H

#include <stdint.h>

#include <pearos/pear_hid.h>

typedef struct PearHIDClient {
	uint32_t connection;
	uint64_t lastSequence;
} PearHIDClient;

enum {
	/* Distinguish a missing registry service from an IOServiceOpen failure. */
	kPearHIDClientNoMatchingService = -10001,
};

/* Open the platform expert's sequence-numbered HID event stream. */
int32_t pear_hid_client_open(PearHIDClient *client);

/*
 * Read the next bounded batch. The client advances only after validating the
 * complete returned batch, so a malformed reply cannot silently skip input.
 */
int32_t pear_hid_client_read(PearHIDClient *client,
    PearHIDEventBatch *batch);

/* Close the IOUserClient connection and reset the sequence cursor. */
void pear_hid_client_close(PearHIDClient *client);

#endif /* PEAROS_PEAR_HID_CLIENT_H */
