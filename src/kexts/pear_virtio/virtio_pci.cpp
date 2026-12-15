/* SPDX-License-Identifier: MIT
 * Modern VirtIO Ethernet adapter. The stack owns addressing and protocols;
 * DMA buffers never leave the device and mbufs never alias a recycled slot.
 */
#include <mach/kmod.h>
#include <IOKit/IOLocks.h>
#include "virtio_common.h"
extern "C" {
#include <sys/errno.h>
#include <sys/socket.h>
#include <sys/kpi_mbuf.h>
#include <sys/sockio.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <net/kpi_interface.h>
#include <net/if_ether.h>
#include <net/init.h>
// The private header redirects this name to an in-kernel allocator. A
// loadable driver uses the public BSD KPI and its legacy output contract.
#undef ifnet_allocate
errno_t ifnet_allocate(const struct ifnet_init_params *, ifnet_t *);
boolean_t PE_parse_boot_argn(const char *, void *, int);
}

using namespace pearvirtio;
#define super IOService

namespace {
// PCI can match before dlil_init. Never stall an IOKit matching thread
// waiting for BSD: the independent packet worker waits at this gate.
IOLock *networkGate;
bool networkReady;
void networkInitialized()
{
	IOLockLock(networkGate);
	networkReady = true;
	IOLockWakeup(networkGate, &networkReady, false);
	IOLockUnlock(networkGate);
}

constexpr uint16_t slots = 8;
constexpr uint32_t stride = 2048; // two standard-MTU frames per DMA page
constexpr uint32_t prefix = 12;   // VERSION_1 virtio_net_hdr
constexpr uint32_t ethernet = 14;
constexpr uint32_t mtu = 1500;
constexpr unsigned kMaxQueuePairs = 2;
constexpr uint64_t version1 = 1ULL << 32, macFeature = 1ULL << 5;
constexpr uint64_t statusFeature = 1ULL << 16, mqFeature = 1ULL << 22;
constexpr uint8_t kNetConfigStatus = 6; // after the 6-byte MAC address
constexpr uint8_t kNetConfigMaxPairs = 8;

struct PacketQueue {
	SplitQueue queue;
	DmaPage pages[slots / 2];
	uint16_t posted, consumed;
	uint16_t owned;

	uint8_t *buffer(unsigned id) { return pages[id / 2].bytes + (id % 2) * stride; }
	void post(unsigned id, uint32_t length, bool receive)
	{
		auto *desc = (VirtQueueDescriptor *)queue.ring.bytes;
		desc[id] = {pages[id / 2].iova + (id % 2) * stride, length,
		    (uint16_t)(receive ? kDescriptorWrite : 0), 0};
		auto *avail = (volatile uint16_t *)(queue.ring.bytes + queue.availableOffset);
		avail[2 + posted % slots] = id;
		owned |= 1U << id;
		// x86 coherent DMA: publish the descriptors before the producer index.
		__atomic_store_n(&avail[1], ++posted, __ATOMIC_RELEASE);
	}

	bool pop(VirtQueueUsedElement &entry)
	{
		auto *used = queue.ring.bytes + queue.usedOffset;
		uint16_t end = __atomic_load_n((uint16_t *)(used + 2), __ATOMIC_ACQUIRE);
		if (end == consumed || (uint16_t)(end - consumed) > slots) {
			return false;
		}
		entry = ((VirtQueueUsedElement *)(used + 4))[consumed % slots];
		if (entry.id >= slots || !(owned & (1U << entry.id))) {
			return false;
		}
		owned &= ~(1U << entry.id);
		++consumed;
		return true;
	}
};
}

class PearVirtIONet : public IOService {
	OSDeclareDefaultStructors(PearVirtIONet);
	Transport transport;
	PacketQueue rx[kMaxQueuePairs]{}, tx[kMaxQueuePairs]{};
	ifnet_t interface = NULL;
	IOLock *lock = NULL;
	bool stopping = false, running = false, pinned = false;
	bool linkUp = true;
	bool recovering = false;
	bool testRecovery = false;
	unsigned queuePairs = 1;
	uint32_t nextTxPair = 0;
	uint64_t features = 0;
	uint8_t mac[6]{};
	static errno_t output(ifnet_t, mbuf_t);
	static errno_t control(ifnet_t, unsigned long, void *);
	static void detached(ifnet_t);
	static void worker(void *, wait_result_t);
	void receive(unsigned pair, const VirtQueueUsedElement &);
	bool attachInterface();
	bool configure(IOService *);
	bool recover(IOService *);
	bool updateLink(bool force);
	void shutdown(IOService *);
public:
	bool start(IOService *) override;
	void stop(IOService *) override;
	void free() override;
};
OSDefineMetaClassAndStructors(PearVirtIONet, IOService);

errno_t
PearVirtIONet::output(ifnet_t interface, mbuf_t packet)
{
	auto *self = (PearVirtIONet *)ifnet_softc(interface);
	size_t length = mbuf_pkthdr_len(packet);
	errno_t error = 0;
	IOLockLock(self->lock);
	unsigned pair = 0;
	unsigned id = slots;
	for (unsigned attempt = 0; attempt < self->queuePairs; ++attempt) {
		pair = (self->nextTxPair + attempt) % self->queuePairs;
		id = 0;
		while (id < slots && (self->tx[pair].owned & (1U << id))) {
			++id;
		}
		if (id != slots) break;
	}
	if (__atomic_load_n(&self->stopping, __ATOMIC_ACQUIRE)) {
		error = ENETDOWN;
	} else if (self->recovering || !self->linkUp) {
		error = ENETDOWN;
	} else if (id == slots) {
		error = ENOBUFS;
	} else if (length < ethernet || length > ethernet + mtu) {
		error = EMSGSIZE;
	} else {
		auto &q = self->tx[pair];
		memset(q.buffer(id), 0, prefix);
		error = mbuf_copydata(packet, 0, length, q.buffer(id) + prefix);
		if (!error) {
			q.post(id, prefix + length, false);
			self->nextTxPair = (pair + 1) % self->queuePairs;
			self->transport.notifyQueue(pair * 2 + 1, &q.queue);
		}
	}
	IOLockUnlock(self->lock);
	mbuf_freem(packet);
	ifnet_stat_increment_out(interface, !error, error ? 0 : length, !!error);
	return error;
}

void
PearVirtIONet::receive(unsigned pair, const VirtQueueUsedElement &entry)
{
	if (pair >= queuePairs || entry.length < prefix + ethernet ||
	    entry.length > prefix + ethernet + mtu) {
		return;
	}
	mbuf_t packet = NULL;
	if (mbuf_getpacket(MBUF_DONTWAIT, &packet)) {
		return;
	}
	// Leave two bytes of headroom to align the IP header after Ethernet.
	auto *header = (uint8_t *)mbuf_datastart(packet) + 2;
	unsigned length = entry.length - prefix;
	if (mbuf_maxlen(packet) < length + 2 ||
	    mbuf_setdata(packet, header + ethernet, length - ethernet) ||
	    mbuf_pkthdr_setrcvif(packet, interface)) {
		mbuf_freem(packet);
		return;
	}
	memcpy(header, rx[pair].buffer(entry.id) + prefix, length);
	mbuf_pkthdr_setheader(packet, header);
	mbuf_pkthdr_setlen(packet, length - ethernet);
	ifnet_stat_increment_param stats{};
	stats.packets_in = 1;
	stats.bytes_in = length;
	ifnet_input(interface, packet, &stats);
}

bool
PearVirtIONet::updateLink(bool force)
{
	if (!(features & statusFeature)) {
		return true;
	}
	uint8_t status[2] = {};
	if (!transport.readDeviceConfig(kNetConfigStatus, status, sizeof(status))) {
		return false;
	}
	const bool up = (status[0] & 1) != 0;
	IOLockLock(lock);
	const bool changed = force || up != linkUp;
	linkUp = up;
	if (changed && interface) {
		(void)ifnet_set_flags(interface, up ? IFF_RUNNING : 0, IFF_RUNNING);
	}
	IOLockUnlock(lock);
	if (changed) {
		IOLog("PearVirtIO: link %s\n", up ? "up" : "down");
	}
	return true;
}

bool
PearVirtIONet::recover(IOService *provider)
{
	if (!provider) {
		return false;
	}
	IOLockLock(lock);
	recovering = true;
	IOLockUnlock(lock);
	if (!transport.reset()) {
		IOLockLock(lock);
		recovering = false;
		IOLockUnlock(lock);
		return false;
	}
	/*
	 * reset() releases the interrupt route but the queue rings and packet
	 * pages stay owned by this driver. Release the whole transport, then let
	 * configure() re-probe the same PCI function and repost every RX slot.
	 */
	transport.release();
	for (unsigned pair = 0; pair < kMaxQueuePairs; ++pair) {
		rx[pair] = PacketQueue{};
		tx[pair] = PacketQueue{};
	}
	queuePairs = 1;
	nextTxPair = 0;
	const bool ok = configure(provider);
	IOLockLock(lock);
	recovering = false;
	IOLockUnlock(lock);
	return ok;
}

void
PearVirtIONet::worker(void *argument, wait_result_t)
{
	auto *self = (PearVirtIONet *)argument;
	IOLockLock(networkGate);
	while (!networkReady && !__atomic_load_n(&self->stopping, __ATOMIC_ACQUIRE)) {
		IOLockSleep(networkGate, &networkReady, THREAD_UNINT);
	}
	IOLockUnlock(networkGate);
	if (!__atomic_load_n(&self->stopping, __ATOMIC_ACQUIRE) && !self->attachInterface()) {
		__atomic_store_n(&self->stopping, true, __ATOMIC_RELEASE);
	}
	if (!__atomic_load_n(&self->stopping, __ATOMIC_ACQUIRE)) {
		self->updateLink(true);
		if (self->testRecovery) {
			IOLog("PearVirtIO: injected reset recovery\n");
			if (self->recover(self->getProvider())) {
				IOLog("PearVirtIO: reset recovery complete, %u queue pairs\n",
				    self->queuePairs);
				self->updateLink(true);
			} else {
				IOLog("PearVirtIO: reset recovery failed\n");
				__atomic_store_n(&self->stopping, true, __ATOMIC_RELEASE);
			}
		}
	}
	bool reported = false;
	for (;;) {
		IOLockLock(self->lock);
		if (__atomic_load_n(&self->stopping, __ATOMIC_ACQUIRE)) {
			self->running = false;
			IOLockWakeup(self->lock, &self->running, false);
			IOLockUnlock(self->lock);
			break;
		}
		IOLockUnlock(self->lock);
		if (!self->updateLink(false)) {
			IOLog("PearVirtIO: link status read failed\n");
		}
		if (self->transport.common()[kCommonDeviceStatus] &
		    kStatusDeviceNeedsReset) {
			IOLog("PearVirtIO: device requested reset\n");
			if (!self->recover(self->getProvider())) {
				IOLog("PearVirtIO: device reset recovery failed\n");
				__atomic_store_n(&self->stopping, true, __ATOMIC_RELEASE);
				continue;
			}
			IOLog("PearVirtIO: device reset recovery complete\n");
			reported = false;
		}
		// One consumer drains all queue pairs on a shared MSI-X vector. An
		// idle wait may expire; this is not a failed packet transaction.
		bool irq = self->transport.hasInterrupt();
		if (irq && !self->transport.waitForInterrupt()) {
			continue;
		}
		if (!irq) {
			IOSleep(1);
		}
		VirtQueueUsedElement entry{};
		IOLockLock(self->lock);
		for (unsigned pair = 0; pair < self->queuePairs; ++pair) {
			while (self->tx[pair].pop(entry)) {
				if (irq && !reported) {
					IOLog("PearVirtIO: %s network completion\n",
					    self->transport.interruptMode());
					reported = true;
				}
			}
		}
		IOLockUnlock(self->lock);
		// ifnet_input can cause an immediate reply. Do not hold the TX lock.
		for (unsigned pair = 0; pair < self->queuePairs; ++pair) {
			bool refill = false;
			while (self->rx[pair].pop(entry)) {
				self->receive(pair, entry);
				self->rx[pair].post(entry.id, stride, true);
				refill = true;
			}
			if (refill) {
				self->transport.notifyQueue(pair * 2, &self->rx[pair].queue);
			}
		}
	}
	thread_terminate(current_thread());
}

errno_t
PearVirtIONet::control(ifnet_t interface, unsigned long cmd, void *data)
{
	switch (cmd) {
	case SIOCSIFADDR:
		return ifnet_set_flags(interface, IFF_UP | IFF_RUNNING, IFF_UP | IFF_RUNNING);
	case SIOCSIFFLAGS:
	case SIOCADDMULTI:
	case SIOCDELMULTI:
		return 0;
	default:
		return ether_ioctl(interface, cmd, data);
	}
}

void
PearVirtIONet::detached(ifnet_t interface)
{
	auto *self = (PearVirtIONet *)ifnet_softc(interface);
	ifnet_release(interface);
	self->release();
}

bool
PearVirtIONet::attachInterface()
{
	static const uint8_t broadcast[] = {255,255,255,255,255,255};
	static unsigned nextUnit;
	ifnet_init_params params{};
	params.name = "en";
	params.unit = __atomic_fetch_add(&nextUnit, 1U, __ATOMIC_RELAXED);
	params.family = IFNET_FAMILY_ETHERNET;
	params.type = IFT_ETHER;
	params.softc = this;
	params.output = output;
	params.ioctl = control;
	params.detach = detached;
	params.demux = ether_demux;
	params.framer = ether_frameout;
	params.add_proto = ether_add_proto;
	params.del_proto = ether_del_proto;
	params.check_multi = ether_check_multi;
	params.broadcast_addr = broadcast;
	params.broadcast_len = sizeof(broadcast);
	errno_t err = ifnet_allocate(&params, &interface);
	if (err) {
		IOLog("PearVirtIO: ifnet_allocate failed %d\n", err);
		return false;
	}
	sockaddr_dl addr{};
	addr.sdl_len = sizeof(addr);
	addr.sdl_family = AF_LINK;
	addr.sdl_type = IFT_ETHER;
	addr.sdl_alen = sizeof(mac);
	memcpy(addr.sdl_data, mac, sizeof(mac));
	uint16_t flags = IFF_RUNNING | IFF_BROADCAST | IFF_SIMPLEX | IFF_MULTICAST;
	retain(); // BSD's final detach callback can outlive IOService::stop.
	if ((err = ifnet_set_mtu(interface, mtu)) ||
	    (err = ifnet_set_addrlen(interface, sizeof(mac))) ||
	    (err = ifnet_set_hdrlen(interface, ethernet)) ||
	    (err = ifnet_set_flags(interface, flags, flags)) ||
	    (err = ifnet_attach(interface, &addr))) {
		IOLog("PearVirtIO: ifnet setup failed %d\n", err);
		ifnet_release(interface);
		interface = NULL;
		release();
		return false;
	}
	IOLog("PearVirtIO: attached BSD ifnet en%u\n", params.unit);
	return true;
}

bool
PearVirtIONet::configure(IOService *provider)
{
	if (!transport.probe(provider) || !transport.reset()) {
		return false;
	}
	auto *common = transport.common();
	common[kCommonDeviceStatus] = kStatusAcknowledge;
	common[kCommonDeviceStatus] = kStatusAcknowledge | kStatusDriver;
	uint64_t negotiated = 0;
	if (!transport.negotiate(version1 | macFeature | statusFeature | mqFeature,
	    version1 | macFeature, &negotiated) || !transport.featuresOk() ||
	    !transport.readDeviceConfig(0, mac, sizeof(mac))) {
		return false;
	}
	features = negotiated;
	unsigned pairs = 1;
	unsigned offeredPairs = 1;
	if ((features & mqFeature) && transport.deviceConfigLength() >= 10) {
		uint8_t maxPairs[2] = {};
		if (!transport.readDeviceConfig(kNetConfigMaxPairs, maxPairs,
		    sizeof(maxPairs))) {
			return false;
		}
		offeredPairs = maxPairs[0] | ((unsigned)maxPairs[1] << 8);
		if (offeredPairs < pairs) {
			return false;
		}
		pairs = offeredPairs < kMaxQueuePairs ? offeredPairs : kMaxQueuePairs;
	}
	IOLog("PearVirtIO: features 0x%llx, device queue pairs=%u\n",
	    (unsigned long long)features, offeredPairs);
	const unsigned queueCount = read16(common, kCommonNumQueues);
	if (pairs * 2 > queueCount) {
		pairs = queueCount / 2;
	}
	if (pairs == 0) {
		return false;
	}
	queuePairs = pairs;
	IOLog("PearVirtIO: MAC %02x:%02x:%02x:%02x:%02x:%02x\n",
	    mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
	for (unsigned pair = 0; pair < queuePairs; ++pair) {
		for (unsigned direction = 0; direction < 2; ++direction) {
			auto &q = direction ? tx[pair] : rx[pair];
			const unsigned index = pair * 2 + direction;
			if (!transport.allocateQueue(index, &q.queue, slots)) {
				return false;
			}
			for (auto &page : q.pages) {
				if (!transport.allocatePage(&page)) {
					return false;
				}
			}
			if (!direction) {
				for (unsigned id = 0; id < slots; ++id) {
					q.post(id, stride, true);
				}
			}
			if (!transport.configureQueue(index, &q.queue, provider)) {
				return false;
			}
		}
	}
	/* Configuration changes (link status) share the queue-zero MSI-X entry. */
	write16(common, kCommonMsixConfig, 0);
	transport.synchronize(true);
	uint32_t command;
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)4, NULL, NULL, NULL) != kIOReturnSuccess ||
	    !readConfigDword(provider, 4, &command) || !(command & 4)) {
		return false;
	}
	IOLog("PearVirtIO: PCI bus mastering enabled after queue setup\n");
	if (!transport.driverOk()) {
		return false;
	}
	IOLog("PearVirtIO: DRIVER_OK with %u DMA-backed queue pair(s), %s\n",
	    queuePairs, (features & statusFeature) ? "link status active" : "no link status");
	for (unsigned pair = 0; pair < queuePairs; ++pair) {
		transport.notifyQueue(pair * 2, &rx[pair].queue);
	}
	return true;
}

bool
PearVirtIONet::start(IOService *provider)
{
	if (!super::start(provider) || !(lock = IOLockAlloc())) {
		return false;
	}
	if (!configure(provider)) {
		shutdown(provider);
		return false;
	}
	unsigned recovery = 0;
	(void)PE_parse_boot_argn("pear_virtio_test_recovery", &recovery,
	    sizeof(recovery));
	testRecovery = recovery != 0;
	thread_t thread;
	running = true;
	if (kernel_thread_start(worker, this, &thread) != KERN_SUCCESS) {
		running = false;
		shutdown(provider);
		return false;
	}
	thread_deallocate(thread);
	registerService();
	return true;
}

void
PearVirtIONet::shutdown(IOService *provider)
{
	IOLockLock(networkGate);
	__atomic_store_n(&stopping, true, __ATOMIC_RELEASE);
	IOLockWakeup(networkGate, &networkReady, false);
	IOLockUnlock(networkGate);
	IOLockLock(lock);
	while (running) {
		IOLockSleep(lock, &running, THREAD_UNINT);
	}
	IOLockUnlock(lock);
	if (interface) {
		ifnet_detach(interface);
		interface = NULL;
	}
	pinned = !transport.reset();
	provider->callPlatformFunction("PearPCIUpdateCommand", false, NULL, (void *)4, NULL, NULL);
}

void PearVirtIONet::stop(IOService *provider)
{
	shutdown(provider);
	super::stop(provider);
}

void PearVirtIONet::free()
{
	if (!pinned) {
		transport.release();
	}
	if (lock) {
		IOLockFree(lock);
	}
	super::free();
}

static kern_return_t pear_virtio_start(kmod_info_t *info, void *)
{
	networkGate = IOLockAlloc();
	if (!networkGate) {
		return KERN_FAILURE;
	}
	errno_t err = net_init_add(networkInitialized);
	if (err == EALREADY) {
		networkInitialized();
	} else if (err) {
		IOLockFree(networkGate);
		return KERN_FAILURE;
	}
	printf("PearVirtIO: transport kext loaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}
static kern_return_t pear_virtio_stop(kmod_info_t *, void *)
{
	IOLockLock(networkGate);
	bool ready = networkReady;
	IOLockUnlock(networkGate);
	if (!ready) {
		return KERN_FAILURE;
	}
	IOLockFree(networkGate);
	return KERN_SUCCESS;
}
KMOD_EXPLICIT_DECL(pear_virtio, "0.1.0", pear_virtio_start, pear_virtio_stop);
