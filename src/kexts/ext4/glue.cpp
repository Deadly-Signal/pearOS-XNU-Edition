/* pearOS glue for the vendored PureDarwin ext4 kext bundle.
 *
 * PureDarwin builds ext4 into a kernel collection, so its Mach-O carries no
 * kmod_info. pearBoot hands KXLD a raw MH_KEXT_BUNDLE and KXLD looks for a
 * locally defined `_kmod_info` symbol to learn the linked image's address and
 * size (kxld_object.c: populate_kmod_info()).
 *
 * The filesystem is registered by org_puredarwin_filesystems_ext4::start()
 * (ext4_iokit.cpp), triggered by matching the IOResources/IOBSD personality,
 * exactly as hfs does. The module start below therefore only has to succeed;
 * it exists so KXLD has a kmod_info and OSKext can run the C++ constructors.
 *
 * Nothing here touches the vendored sources.
 */

#include <mach/kmod.h>
#include <libkern/libkern.h>

static kern_return_t
ext4_start(kmod_info_t *ki, void *data)
{
	printf("pearos: ext4 kext start (id %u, addr %p)\n", ki->id, (void *)ki);
	return KERN_SUCCESS;
}

static kern_return_t
ext4_stop(kmod_info_t *ki, void *data)
{
	printf("pearos: ext4 kext stop (id %u)\n", ki->id);
	return KERN_SUCCESS;
}

/* Declares the `kmod_info` symbol KXLD resolves after linking. The version
 * string must match CFBundleVersion in the vendored Info.plist (1). */
KMOD_EXPLICIT_DECL(com.apple.filesystems.ext4, "1",
    ext4_start, ext4_stop);
