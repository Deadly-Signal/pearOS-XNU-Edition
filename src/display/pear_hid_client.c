/* SPDX-License-Identifier: MIT */
#include "pear_hid_client.h"

#include "pear_framebuffer_iokit.h"

#include <stdbool.h>

enum {
	kPearHIDClientSuccess = 0,
};

static bool
valid_batch(const PearHIDEventBatch *batch, uint64_t previous_sequence)
{
	if (!batch || batch->count > kPearHIDBatchCapacity ||
	    (batch->flags & ~kPearHIDBatchOverflow) != 0 ||
	    batch->nextSequence < previous_sequence) {
		return false;
	}

	uint64_t sequence = previous_sequence;
	for (uint32_t index = 0; index < batch->count; ++index) {
		const PearHIDEvent *event = &batch->events[index];
		if (event->sequence <= sequence ||
		    event->sequence > batch->nextSequence) {
			return false;
		}
		sequence = event->sequence;
	}
	return batch->count == 0 || sequence == batch->nextSequence;
}

int32_t
pear_hid_client_open(PearHIDClient *client)
{
	if (!client) {
		return -1;
	}
	*client = (PearHIDClient){0};
	PearIOService service = IOServiceGetMatchingService(0,
	    IOServiceMatching("PearHIDService"));
	if (!service) {
		return kPearHIDClientNoMatchingService;
	}

	PearIOConnect connection = 0;
	const int32_t result = IOServiceOpen(service, mach_task_self_, kPearHIDDesktopConnection,
	    &connection);
	(void)IOObjectRelease(service);
	if (result != kPearHIDClientSuccess) {
		return result;
	}
	client->connection = connection;
	return kPearHIDClientSuccess;
}

int32_t
pear_hid_client_read(PearHIDClient *client, PearHIDEventBatch *batch)
{
	if (!client || !client->connection || !batch) {
		return -1;
	}

	PearHIDEventBatch received = {0};
	const uint64_t after_sequence = client->lastSequence;
	size_t output_size = sizeof(received);
	const int32_t result = IOConnectCallMethod(client->connection,
	    kPearHIDReadEventsSelector, &after_sequence, 1, NULL, 0, NULL, NULL,
	    &received, &output_size);
	if (result != kPearHIDClientSuccess) {
		return result;
	}
	if (output_size != sizeof(received) ||
	    !valid_batch(&received, client->lastSequence)) {
		return -1;
	}

	client->lastSequence = received.nextSequence;
	*batch = received;
	return kPearHIDClientSuccess;
}

void
pear_hid_client_close(PearHIDClient *client)
{
	if (!client) {
		return;
	}
	if (client->connection) {
		(void)IOServiceClose(client->connection);
	}
	*client = (PearHIDClient){0};
}
