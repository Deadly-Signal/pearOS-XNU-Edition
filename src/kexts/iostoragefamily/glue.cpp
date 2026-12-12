/* pearOS glue for the vendored IOStorageFamily kext bundle.
 *
 * Two things here are pearOS's, not Apple's:
 *
 * 1. `_kmod_info`. Apple builds IOStorageFamily into a prelinked kernel
 *    collection, so the Mach-O never carries a kmod_info of its own: the
 *    collection's __PRELINK_INFO describes it instead. pearBoot hands the
 *    kernel a raw MH_KEXT_BUNDLE and KXLD looks for a locally defined
 *    `_kmod_info` symbol to learn the linked image's address and size
 *    (kxld_object.c: populate_kmod_info()). The start routine is the
 *    module-level one, not driver code: KXLD registers this kmod_info and
 *    OSKext::start() runs it, and the C++ constructors that
 *    OSRuntimeInitializeCPP() invokes are what register IOStorage, IOMedia,
 *    IOBlockStorageDriver and the partition schemes with OSMetaClass.
 *
 * 2. The load anchor below. A prelinked collection is loaded as a whole, so
 *    Apple's storage family needs no personality that asks for its own load:
 *    every other family is already there. With booter-provided kexts, a kext
 *    is only loaded when a personality in the IOCatalogue names it, and
 *    every personality upstream IOStorageFamily ships matches `IOMedia` --
 *    a provider class this kext itself has to define. Nothing would ever
 *    request it, so `IOService::setRootMedia()` would look up
 *    `IOBlockStorageDriver`, find nothing and assert.
 *
 *    PearIOStorageBootstrap is a concrete IOService that matches the
 *    IOResources/IOBSD resource, exactly like the hfs and ext4 filesystem
 *    entry points do, so the catalogue requests the kext and its classes
 *    exist before root selection runs. Its start() deliberately does nothing
 *    beyond logging: the bundle has no driver of its own to attach.
 *
 * Nothing here touches the vendored sources.
 */

#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IOService.h>

#define super IOService

class PearIOStorageBootstrap : public IOService {
	OSDeclareDefaultStructors(PearIOStorageBootstrap);

public:
	virtual bool start(IOService *provider) override;
};

OSDefineMetaClassAndStructors(PearIOStorageBootstrap, IOService);

bool
PearIOStorageBootstrap::start(IOService *provider)
{
	if (!super::start(provider)) {
		return false;
	}
	/* The point of the anchor: this runs after the kext's C++ constructors,
	 * so the storage classes are registered by the time it logs. */
	IOLog("pearos: IOStorageFamily loaded (IOMedia, IOBlockStorageDriver, "
	    "partition schemes registered)\n");
	return true;
}

static kern_return_t
iostoragefamily_start(kmod_info_t *ki, void *data)
{
	printf("pearos: IOStorageFamily kext start (id %u, addr %p)\n",
	    ki->id, (void *)ki);
	return KERN_SUCCESS;
}

static kern_return_t
iostoragefamily_stop(kmod_info_t *ki, void *data)
{
	printf("pearos: IOStorageFamily kext stop (id %u)\n", ki->id);
	return KERN_SUCCESS;
}

/* Declares the `kmod_info` symbol KXLD resolves after linking. The version
 * string must match CFBundleVersion in Info.plist (2.1). */
KMOD_EXPLICIT_DECL(com.apple.iokit.IOStorageFamily, "2.1",
    iostoragefamily_start, iostoragefamily_stop);
