/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO PCI network transport with split-ring packet I/O.
 *
 * PCI bus mastering is enabled only after both DMA-backed queues are configured.
 * The DHCP smoke test proves both ring directions at boot; it is deliberately
 * minimal and is not yet a full BSD `ifnet` stack driver.
 */
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <stdint.h>
#include <string.h>
#include "virtio_common.h"

#define super IOService

using namespace pearvirtio;

/* VirtIO network feature bits (word 0). */
static constexpr uint64_t kNetFeatureMac = 1ULL << 5;
/* VirtIO 1.0 requires the version-1 feature in word 1, bit 0. */
static constexpr uint64_t kFeatureVersion1 = 1ULL << 32;

/*
 * Every buffer that goes through a virtqueue starts with a virtio_net_hdr.
 * With VIRTIO_F_VERSION_1 (and no MRG_RXBUF/legacy layout) the header is
 * 12 bytes, not the 10-byte legacy size; using 10 shifted the Ethernet frame
 * and made QEMU parse a bogus destination MAC.
 */
static constexpr uint32_t kVirtioNetHeaderSize = 12;
static constexpr uint16_t kQueueSize = 8;
static constexpr uint32_t kRxBufferSize = 4096;

class PearVirtIONet : public IOService {
	OSDeclareDefaultStructors(PearVirtIONet);

	Transport fTransport;
	SplitQueue fRxQueue;
	SplitQueue fTxQueue;
	DmaPage fRxBuffers[kQueueSize];
	DmaPage fTxBuffer;
	uint8_t fMac[6];

	volatile uint16_t *availIndex(volatile uint8_t *ring, uint32_t offset)
	{
		return (volatile uint16_t *)(ring + offset + 2);
	}

	volatile uint16_t *usedIndex(volatile uint8_t *ring, uint32_t offset)
	{
		return (volatile uint16_t *)(ring + offset + 2);
	}

	bool publishReceiveBuffers();
	bool sendDhcpDiscover();
	bool receiveDhcpOffer();

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;
};

OSDefineMetaClassAndStructors(PearVirtIONet, IOService);

bool
PearVirtIONet::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	fRxQueue = {};
	fTxQueue = {};
	for (unsigned int index = 0; index < kQueueSize; ++index) {
		fRxBuffers[index] = {};
	}
	fTxBuffer = {};
	memset(fMac, 0, sizeof(fMac));
	return true;
}

bool
PearVirtIONet::publishReceiveBuffers()
{
	volatile uint8_t *ring = fRxQueue.ring.bytes;
	VirtQueueDescriptor *descriptors = (VirtQueueDescriptor *)ring;
	volatile uint16_t *available =
	    (volatile uint16_t *)(ring + fRxQueue.availableOffset);
	uint16_t *availableRing =
	    (uint16_t *)(ring + fRxQueue.availableOffset + 4);
	for (uint16_t descriptor = 0; descriptor < fRxQueue.size; ++descriptor) {
		descriptors[descriptor].address = fRxBuffers[descriptor].iova;
		descriptors[descriptor].length = kRxBufferSize;
		descriptors[descriptor].flags = kDescriptorWrite;
		descriptors[descriptor].next = 0;
		availableRing[descriptor] = descriptor;
	}
	/*
	 * available ring layout: u16 flags, u16 idx, then one u16 entry per
	 * descriptor. Only idx is advanced here; writing `size` into the flags
	 * field would leave the device seeing zero available buffers.
	 */
	available[1] = fRxQueue.size;
	/* Publish descriptor contents before the device can observe them. */
	fTransport.synchronize(true);
	return true;
}

bool
PearVirtIONet::sendDhcpDiscover()
{
	/*
	 * A single-buffer DHCPDISCOVER with the modern 12-byte net header. The
	 * payload uses the QEMU user-network defaults (10.0.2.15/24, gateway
	 * 10.0.2.2) only as addresses inside the frames; nothing here configures
	 * the host or the BSD stack.
	 */
	VirtQueueDescriptor *descriptors = (VirtQueueDescriptor *)fTxQueue.ring.bytes;
	uint8_t *packet = fTxBuffer.bytes;
	const uint32_t frameLength = 14 + 20 + 8 + 300;
	memset(packet, 0, kVirtioNetHeaderSize + frameLength);
	uint8_t *frame = packet + kVirtioNetHeaderSize;
	memset(frame, 0xFF, 6);
	memcpy(frame + 6, fMac, 6);
	frame[12] = 0x08; frame[13] = 0x00;

	uint8_t *ip = frame + 14;
	ip[0] = 0x45;
	ip[2] = 0x01; ip[3] = 0x48; /* 20-byte IP + UDP + 300-byte BOOTP */
	ip[4] = 0x50; ip[5] = 0x52; /* fixed transaction id */
	ip[6] = 0x40; ip[8] = 64; ip[9] = 17;
	memset(ip + 16, 0xFF, 4); /* broadcast destination */
	uint32_t checksum = 0;
	for (unsigned int word = 0; word < 10; ++word) {
		checksum += ((uint16_t)ip[word * 2] << 8) | ip[word * 2 + 1];
	}
	while (checksum >> 16) {
		checksum = (checksum & 0xFFFF) + (checksum >> 16);
	}
	checksum = (~checksum) & 0xFFFF;
	ip[10] = (uint8_t)(checksum >> 8);
	ip[11] = (uint8_t)checksum;

	uint8_t *udp = ip + 20;
	udp[0] = 0; udp[1] = 68;
	udp[2] = 0; udp[3] = 67;
	udp[4] = 0x01; udp[5] = 0x34; /* 308-byte UDP payload */
	uint8_t *bootp = udp + 8;
	bootp[0] = 1; /* BOOTREQUEST */
	bootp[1] = 1; /* Ethernet */
	bootp[2] = 6; /* hardware address length */
	bootp[4] = 0x50; bootp[5] = 0x45; bootp[6] = 0x41; bootp[7] = 0x52;
	bootp[10] = 0x80; /* broadcast reply requested */
	memcpy(bootp + 28, fMac, 6);
	bootp[236] = 0x63; bootp[237] = 0x82;
	bootp[238] = 0x53; bootp[239] = 0x63;
	bootp[240] = 53; bootp[241] = 1; bootp[242] = 1; /* DHCPDISCOVER */
	bootp[243] = 55; bootp[244] = 4;
	bootp[245] = 1; bootp[246] = 3; bootp[247] = 6; bootp[248] = 15;
	bootp[249] = 61; bootp[250] = 7; bootp[251] = 1;
	memcpy(bootp + 252, fMac, 6);
	bootp[258] = 255;

	descriptors[0].address = fTxBuffer.iova;
	descriptors[0].length = kVirtioNetHeaderSize + frameLength;
	descriptors[0].flags = 0;
	descriptors[0].next = 0;
	uint16_t *availableRing =
	    (uint16_t *)(fTxQueue.ring.bytes + fTxQueue.availableOffset + 4);
	availableRing[0] = 0;
	__asm__ volatile("" ::: "memory");
	*availIndex(fTxQueue.ring.bytes, fTxQueue.availableOffset) = 1;
	fTransport.synchronize(true);
	fTransport.notifyQueue(1, &fTxQueue);

	volatile uint16_t *used =
	    usedIndex(fTxQueue.ring.bytes, fTxQueue.usedOffset);
	for (unsigned int attempt = 0; attempt < 2000; ++attempt) {
		if (fTransport.hasInterrupt() && !fTransport.waitForInterrupt()) {
			break;
		}
		fTransport.synchronize(false);
		if (*used != 0) {
			if (fTransport.hasInterrupt()) {
				IOLog("PearVirtIO: MSI-X network completion\n");
			}
			IOLog("PearVirtIO: transmitted DHCPDISCOVER (%u bytes)\n",
			    kVirtioNetHeaderSize + frameLength);
			return true;
		}
		if (!fTransport.hasInterrupt()) {
			IOSleep(1);
		}
	}
	IOLog("PearVirtIO: transmit queue did not complete DHCPDISCOVER\n");
	return false;
}

bool
PearVirtIONet::receiveDhcpOffer()
{
	volatile uint8_t *ring = fRxQueue.ring.bytes;
	volatile uint16_t *used =
	    usedIndex(ring, fRxQueue.usedOffset);
	uint16_t consumed = 0;
	for (unsigned int attempt = 0; attempt < 2000; ++attempt) {
		fTransport.synchronize(false);
		const uint16_t available = *used;
		while (consumed != available) {
			VirtQueueUsedElement *elements =
			    (VirtQueueUsedElement *)(ring + fRxQueue.usedOffset + 4);
			VirtQueueUsedElement element = elements[consumed % fRxQueue.size];
			++consumed;
			if (element.id >= fRxQueue.size ||
			    element.length < kVirtioNetHeaderSize + 14 + 20 + 8 + 240) {
				continue;
			}
			const uint8_t *frame =
			    fRxBuffers[element.id].bytes + kVirtioNetHeaderSize;
			if (frame[12] != 0x08 || frame[13] != 0x00 ||
			    (frame[14] >> 4) != 4 || frame[23] != 17 ||
			    frame[34] != 0 || frame[35] != 67 ||
			    frame[36] != 0 || frame[37] != 68) {
				continue;
			}
			const uint8_t *bootp = frame + 42;
			if (bootp[236] != 0x63 || bootp[237] != 0x82 ||
			    bootp[238] != 0x53 || bootp[239] != 0x63) {
				continue;
			}
			for (uint32_t option = 240; option < 300;) {
				const uint8_t type = bootp[option++];
				if (type == 0) {
					continue;
				}
				if (type == 255 || option >= 300) {
					break;
				}
				const uint8_t length = bootp[option++];
				if (option + length > 300) {
					break;
				}
				if (type == 53 && length == 1 && bootp[option] == 2) {
					IOLog("PearVirtIO: received DHCPOFFER for %u.%u.%u.%u\n",
					    bootp[16], bootp[17], bootp[18], bootp[19]);
					return true;
				}
				option += length;
			}
		}
		// A shared TX/RX interrupt may already have covered this offer.
		// Drain the RX ring above before sleeping for another generation.
		if (fTransport.hasInterrupt()) {
			if (!fTransport.waitForInterrupt()) {
				break;
			}
		} else {
			IOSleep(1);
		}
	}
	IOLog("PearVirtIO: receive queue timed out waiting for DHCPOFFER\n");
	return false;
}

bool
PearVirtIONet::start(IOService *provider)
{
	if (!super::start(provider) || !provider) {
		return false;
	}
	if (!fTransport.probe(provider)) {
		return false;
	}
	volatile uint8_t *common = fTransport.common();
	/*
	 * Reset, then acknowledge the device and declare the driver. Feature
	 * selection happens while the device is still in the DRIVER state.
	 */
	fTransport.reset();
	common[kCommonDeviceStatus] = kStatusAcknowledge;
	__asm__ volatile("" ::: "memory");
	common[kCommonDeviceStatus] = kStatusAcknowledge | kStatusDriver;
	__asm__ volatile("" ::: "memory");

	uint64_t features = 0;
	if (!fTransport.negotiate(kNetFeatureMac | kFeatureVersion1,
	    kFeatureVersion1, &features)) {
		return fTransport.fail("network feature negotiation failed");
	}
	if (!fTransport.featuresOk()) {
		return false;
	}
	if (read16(common, kCommonNumQueues) < 2 ||
	    !fTransport.readDeviceConfig(0, fMac, sizeof(fMac))) {
		return fTransport.fail("network config or queues are unavailable");
	}
	IOLog("PearVirtIO: MAC %02x:%02x:%02x:%02x:%02x:%02x\n",
	    fMac[0], fMac[1], fMac[2], fMac[3], fMac[4], fMac[5]);

	if (!fTransport.allocateQueue(0, &fRxQueue, kQueueSize)) {
		return fTransport.fail("receive queue allocation failed");
	}
	for (uint16_t index = 0; index < kQueueSize; ++index) {
		if (!fTransport.allocatePage(&fRxBuffers[index])) {
			return fTransport.fail("receive buffer allocation failed");
		}
	}
	if (!publishReceiveBuffers()) {
		return fTransport.fail("receive buffers could not be published");
	}
	if (!fTransport.configureQueue(0, &fRxQueue, provider)) {
		return fTransport.fail("receive queue configuration failed");
	}
	if (!fTransport.allocateQueue(1, &fTxQueue, kQueueSize) ||
	    !fTransport.allocatePage(&fTxBuffer) ||
	    !fTransport.configureQueue(1, &fTxQueue, provider)) {
		return fTransport.fail("transmit queue configuration failed");
	}

	/* Bus mastering is only safe once both rings are published. */
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)4, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		return fTransport.fail("PCI owner could not enable bus mastering");
	}
	uint32_t commandAndStatus = 0;
	if (!readConfigDword(provider, 0x04, &commandAndStatus) ||
	    (commandAndStatus & 4U) == 0) {
		return fTransport.fail("bus mastering did not stick");
	}
	IOLog("PearVirtIO: PCI bus mastering enabled after queue setup\n");

	if (!fTransport.driverOk()) {
		return false;
	}
	IOLog("PearVirtIO: DRIVER_OK with both DMA-backed split queues active\n");
	fTransport.notifyQueue(0, &fRxQueue);
	if (!sendDhcpDiscover() || !receiveDhcpOffer()) {
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    (void *)(uintptr_t)0, (void *)(uintptr_t)4, NULL, NULL);
		return fTransport.fail("network packet smoke test failed");
	}
	registerService();
	return true;
}

void
PearVirtIONet::stop(IOService *provider)
{
	if (provider) {
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    (void *)(uintptr_t)0, (void *)(uintptr_t)4, NULL, NULL);
	}
	fTransport.reset();
	super::stop(provider);
}

void
PearVirtIONet::free(void)
{
	fTransport.release();
	super::free();
}

static kern_return_t
pear_virtio_start(kmod_info_t *info, void *data)
{
	printf("PearVirtIO: transport kext loaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

static kern_return_t
pear_virtio_stop(kmod_info_t *info, void *data)
{
	printf("PearVirtIO: transport kext unloaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(pear_virtio, "0.1.0", pear_virtio_start, pear_virtio_stop);
