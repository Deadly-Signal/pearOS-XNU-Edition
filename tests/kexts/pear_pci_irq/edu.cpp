/* SPDX-License-Identifier: MIT
 * QEMU EDU interrupt regression, deliberately absent from normal images.
 * Register an arbitrary device-specific INTx filter, raise and acknowledge
 * two hardware events, then verify that unregister masks the device.
 */
#include <mach/kmod.h>
#include <IOKit/IOService.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSNumber.h>

class PearPCIIRQTest : public IOService {
    OSDeclareDefaultStructors(PearPCIIRQTest);
    IOMemoryMap *fMap;
    volatile uint32_t *fRegisters;
    uint32_t fSeen;
    static bool filter(void *context)
    {
        auto *self = static_cast<PearPCIIRQTest *>(context);
        uint32_t pending = self->fRegisters[0x24 / 4];
        if (!pending) return false;
        self->fRegisters[0x64 / 4] = pending;
        (void)self->fRegisters[0x24 / 4]; // drain posted acknowledgement
        __atomic_fetch_or(&self->fSeen, pending, __ATOMIC_RELEASE);
        return true;
    }

public:
    bool start(IOService *provider) override;
};

OSDefineMetaClassAndStructors(PearPCIIRQTest, IOService);

bool
PearPCIIRQTest::start(IOService *provider)
{
    if (!IOService::start(provider)) return false;
    fMap = NULL;
    fRegisters = NULL;
    fSeen = 0;
    auto *index = OSDynamicCast(OSNumber, provider->getProperty("bar0-memory-index"));
    if (!index) {
        IOLog("PearPCIIRQTest: EDU BAR0 mapping metadata is missing\n");
        return false;
    }
    fMap = provider->mapDeviceMemoryWithIndex(index->unsigned32BitValue(), kIOMapInhibitCache);
    if (!fMap || !fMap->getVirtualAddress() || fMap->getLength() < 0x80) {
        IOLog("PearPCIIRQTest: EDU BAR0 mapping failed\n");
        if (fMap) fMap->release();
        return false;
    }
    fRegisters = reinterpret_cast<volatile uint32_t *>(fMap->getVirtualAddress());
    bool ok = (fRegisters[0] & 0xffff) == 0x00ed;
    const char *failure = ok ? NULL : "EDU device ID mismatch";
    // No bus mastering or DMA is needed. The test owns the memory decoder.
    if (ok && provider->callPlatformFunction("PearPCIUpdateCommand", false,
        reinterpret_cast<void *>(2), NULL, NULL, NULL) != kIOReturnSuccess) {
        ok = false;
        failure = "enabling memory decoding failed";
    }
    struct {
        bool (*filter)(void *);
        void *context;
    } request = {filter, this};
    // More lifetimes than the platform's LAPIC vector pool. Repeated
    // unregister/register must reclaim vectors after interrupt drain.
    for (unsigned cycle = 0; ok && cycle < 96; ++cycle) {
        __atomic_store_n(&fSeen, 0, __ATOMIC_RELAXED);
        fRegisters[0x64 / 4] = fRegisters[0x24 / 4];
        IOReturn result = provider->callPlatformFunction("PearPCIRegisterINTxFilter", false,
            this, &request, NULL, NULL);
        if (result != kIOReturnSuccess) {
            ok = false;
            failure = "registering the generic INTx filter failed";
            IOLog("PearPCIIRQTest: registration status 0x%x on cycle %u\n",
                (unsigned)result, cycle);
        } else {
            for (uint32_t bit = 1; bit <= 2; bit <<= 1) {
                fRegisters[0x60 / 4] = bit;
                result = provider->callPlatformFunction("PearPCIWaitINTxFilter", false,
                    this, NULL, NULL, NULL);
                if (result != kIOReturnSuccess) {
                    ok = false;
                    failure = "waiting for an EDU interrupt failed";
                    IOLog("PearPCIIRQTest: wait status 0x%x for bit 0x%x on cycle %u\n",
                        (unsigned)result, bit, cycle);
                    break;
                }
                if (!(__atomic_load_n(&fSeen, __ATOMIC_ACQUIRE) & bit)) {
                    ok = false;
                    failure = "the INTx filter did not claim the interrupt";
                    IOLog("PearPCIIRQTest: interrupt bit 0x%x was not claimed on cycle %u\n",
                        bit, cycle);
                    break;
                }
                if (fRegisters[0x24 / 4]) {
                    ok = false;
                    failure = "the EDU interrupt status remained pending";
                    IOLog("PearPCIIRQTest: interrupt bit 0x%x remained pending on cycle %u\n",
                        bit, cycle);
                    break;
                }
            }
            result = provider->callPlatformFunction("PearPCIUnregisterINTxFilter", false,
                this, NULL, NULL, NULL);
            if (result != kIOReturnSuccess) {
                // The provider may still invoke filter; retain the mapping.
                IOLog("PearPCIIRQTest: unregister status 0x%x on cycle %u\n",
                    (unsigned)result, cycle);
                return false;
            }
            uint32_t command = 0;
            result = provider->callPlatformFunction("PearPCIReadConfigDword", false,
                reinterpret_cast<void *>(4), &command, NULL, NULL);
            if (result != kIOReturnSuccess || !(command & (1U << 10))) {
                ok = false;
                failure = "INTx was not masked after filter unregister";
                IOLog("PearPCIIRQTest: post-unregister command read status 0x%x value 0x%x on cycle %u\n",
                    (unsigned)result, command, cycle);
            }
        }
    }
    fMap->release();
    fMap = NULL;
    fRegisters = NULL;
    if (!ok) {
        IOLog("PearPCIIRQTest: EDU INTx regression failed: %s\n",
            failure ? failure : "unknown failure");
        return false;
    }
    IOLog("PearPCIIRQTest: EDU generic INTx filter claimed two interrupts and unregistered\n");
    IOLog("PearPCIIRQTest: 96 interrupt registration lifetimes completed\n");
    return true;
}

static kern_return_t start_test(kmod_info_t *, void *) { return KERN_SUCCESS; }
static kern_return_t stop_test(kmod_info_t *, void *) { return KERN_SUCCESS; }
KMOD_EXPLICIT_DECL(pear_pci_irq_test, "0.1.0", start_test, stop_test);
