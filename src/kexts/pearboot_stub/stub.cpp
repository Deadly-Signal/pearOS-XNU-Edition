/* pearOS boot kext: the first executable kext linked by KXLD.
 *
 * The kext is deliberately small. The load is the milestone: OSKext::load()
 * must resolve its com.apple.kpi.* library dependencies (a bare mach_kernel has
 * to synthesise them, since only a prelinked kernel would describe them),
 * KXLD must link this Mach-O against the running kernel's exported symbols,
 * and the kernel must then run both the kmod start routine and this driver's
 * IOService::start() on the IOResources provider. Drivers, a root device and a
 * desktop all need that much working first.
 *
 * Keep the binary an MH_KEXT_BUNDLE (ld64 -kext) with its symbol table: KXLD
 * resolves _kmod_info through it. The undefined kernel symbols (OSMetaClass,
 * IOService, ...) are deliberately left for KXLD to resolve from the kernel's
 * exports.
 *
 * No static C++ objects are used, so the kext has no __mod_init_func to run;
 * everything initialises in start().
 */

#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IOService.h>

/* XNU's convention: an I/O Kit driver names its superclass explicitly. */
#define super IOService

class PearBootStub : public IOService {
	OSDeclareDefaultStructors(PearBootStub);

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
};

OSDefineMetaClassAndStructors(PearBootStub, IOService);

bool
PearBootStub::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	return true;
}

bool
PearBootStub::start(IOService *provider)
{
	if (!super::start(provider)) {
		return false;
	}
	IOLog("pearos: PearBootStub IOService::start on %s\n",
	    provider ? provider->getName() : NULL);
	registerService();
	return true;
}

void
PearBootStub::stop(IOService *provider)
{
	IOLog("pearos: PearBootStub IOService::stop\n");
	super::stop(provider);
}

static kern_return_t
pearboot_stub_start(kmod_info_t *ki, void *data);
static kern_return_t
pearboot_stub_stop(kmod_info_t *ki, void *data);

static kern_return_t
pearboot_stub_start(kmod_info_t *ki, void *data)
{
	printf("pearos: PearBootStub kext start (id %u, addr %p)\n",
	    ki->id, (void *)ki);
	return KERN_SUCCESS;
}

static kern_return_t
pearboot_stub_stop(kmod_info_t *ki, void *data)
{
	printf("pearos: PearBootStub kext stop (id %u)\n", ki->id);
	return KERN_SUCCESS;
}

/* Defines the `kmod_info` symbol KXLD looks for after linking. */
KMOD_EXPLICIT_DECL(pearboot_stub, "0.1.0", pearboot_stub_start, pearboot_stub_stop);