# Kext support: what is enabled, what is missing

This document is the status of kernel-extension support in pearOS, and the
reasoning behind each step. Keep it current as pieces land.

## Layers of kext support

| Layer | Meaning | Status |
| --- | --- | --- |
| 1. Runtime linker (`KXLD`) | The kernel can relocate and link a kext Mach-O against its own symbols at load time. | **Enabled** (config), see below. |
| 2. Collection parsing | The kernel can consume a prelinked kernel collection (`__PRELINK_TEXT` / `__PRELINK_INFO`) handed over by the boot loader. | Not implemented in `pearBoot`. |
| 3. Booter kexts | The kernel can consume raw kext blobs from `/chosen/memory-map` `Driver-*` entries (legacy `mkext`/booter path). | **Proven** end-to-end, including KXLD linking and starting an executable kext; see below. |
| 4. Trust | Signatures, entitlements and trust caches for kexts. | **Not available** by design, see `docs/CODE-SIGNING-NO-KEXT.md`. |

## 1. KXLD (runtime linking) is enabled

`libkern/kxld/` is Apple's kernel relocation/link editor. It is compiled only
when the `config_kxld` configuration attribute is set, which `doconf` turns
into `options CONFIG_KXLD` (and `NCONFIG_KXLD 1`). XNU's x86_64 `DEVELOPMENT`
configuration did not include it, so pearOS adds `config_kxld` to `LIBKERN_BASE`
in `config/MASTER.x86_64`.

With KXLD on, the load path in `OSKext::load()` changes materially:

- Without KXLD, a kext that is not already in a kernel collection is rejected
  with `Can't load kext … - not in a kext collection`
  (`kOSKextReturnDisabled`).
- With KXLD, the kernel creates a link context (`kxld_create_context()`),
  resolves dependencies, allocates kernel memory for the linked image
  (`kern_allocate()`), relocates it (`kxld_link_file()`) and registers the
  resulting `kmod_info`.

That means an un-prelinked kext can be handed to the kernel and linked at
boot, which removes the need for the loader to build a full kernel collection
just to get the first drivers running.

### Consequences to be aware of

- KXLD needs the kernel's exported symbol set to resolve against. Those lists
  live in `config/*.exports` and are enforced at kernel link time; a kext that
  references a symbol the kernel does not export still fails to link, with
  `Can't load kext … - link failed`.
- KXLD is a link editor: it does not provide trust. See layer 4.
- KXLD increases the kernel's attack surface and size; it is a debugging and
  bring-up convenience, not something a hardened final system needs.

## 2. Kernel collections (not implemented)

macOS boots an `MH_FILESET` kernel collection: kernel and kexts in one Mach-O
with `__PRELINK_TEXT` holding the (already relocated) kext mach headers and
`__PRELINK_INFO` holding an XML dictionary describing them. `OSKext` finds it
through `PE_get_kc_header()`/`getsegbynamefromheader()` and
`KLDBootstrap::readPrelinkedExtensions()` parses it.

To support this, `pearBoot` would have to:

1. Build a fileset Mach-O (or accept one built offline) whose `__PRELINK_TEXT`
   contains each kext's linked segments and whose `__PRELINK_INFO` contains the
   `OSKextLoadedKextSummary` XML.
2. Publish it through the plumbing the kernel reads `PE_get_kc_header()` from,
   including the `__KCHDR` header and slide handling
   (`kernel_collection_slide()`), which is layout-sensitive.
3. Provide the KC UUID and receipt information the kernel cross-checks
   (`validateKCFileSetUUID`, `__RECEIPT_INFO`).

This is a large piece of work and it is what PureDarwin's `kc-tools`/
`prelink-builder` exist for. It should not be attempted before layers 1 and 3
are proven.

## 3. Booter kexts (proven end-to-end, executable included)

`KLDBootstrap::readBooterExtensions()` walks `/chosen/memory-map` and picks up
every property whose name starts with `Driver-`. The property value is a
`_DeviceTreeBuffer { paddr, length }` (8 bytes, two 32-bit fields); the memory
it points at is a `_BooterKextFileInfo`:

| Field | Meaning |
| --- | --- |
| `infoDictPhysAddr` / `infoDictLength` | The kext's `Info.plist` XML (required) |
| `executablePhysAddr` / `executableLength` | The kext's Mach-O executable (optional) |
| `bundlePathPhysAddr` / `bundlePathLength` | Path of the bundle on disk (optional) |

Watch the two different layouts: the booter path casts the property to
`_DeviceTreeBuffer` with **32-bit** fields, while the RAM-disk path in
`IOKitBSDInit.cpp` indexes it as `uintptr_t[2]` (64-bit). pearBoot encodes each
explicitly.

### What pearBoot does

`collect_memory_map()` in `src/pearboot/src/main.rs` places a codeless stub
kext in the reserved structures tail (written after boot services are exited,
so the firmware cannot overwrite it) and publishes one
`Driver-com.pearos.pearboot.stub` entry. The stub carries an Info.plist and a
`IOKitPersonalities` entry for `PearBootStub`/`IOResources`.

### KPI components without a kernel collection

`OSKext::resolveDependencies()` requires every kext to list at least one
`com.apple.kpi.*` library, and `loadExecutable()` links it against that
component's *interface* target. On macOS the components come from the boot
kernel collection's `__PRELINK_INFO`; a bare `mach_kernel` has neither.

The kernel build already embeds the authoritative description in
`__LINKINFO,__symbolsets` (`LDFLAGS_KERNEL_ONLY` in `makedefs/MakeInc.def`,
generated by `config/generate_combined_symbolsets_plist.sh`). When there is no
fileset KC, `OSKext::createKernelComponentKexts()` parses that plist and builds
one pseudo-kext per `SymbolsSets` entry:

- `CFBundleVersion` / `OSBundleCompatibleVersion` set the component versions.
  `OSKextParseVersionString()` only accepts four digits per field, so the
  five-digit kernel version is folded (`12377` → `12.377`) for compatibility
  ordering; the kernel's real identity stays in `osrelease`.
- The component's `linkedExecutable` is a synthesized `MH_KEXT_BUNDLE`
  interface: one empty `__LINKEDIT` segment, `LC_SYMTAB` and `LC_UUID`, with
  `N_UNDF|N_EXT` entries and `N_INDR|N_EXT` for aliases, exactly as
  `SETUP/kextsymboltool` would emit. `SymbolPrefix` entries are expanded
  against the running kernel's own symbol table.
- Each component also gets the minimal `kmod_info` that `loadExecutable()`
  normally allocates for interface kexts. Without it the first real kext
  panics while building its `kmod_reference` list.

Interfaces are created only when `PE_get_primary_kc_format()` is not
`KCFormatFileset`, so a real kernel collection is never shadowed.

### What KXLD required of the kext

- **Same ABI defines as the kernel.** `-DXNU_TARGET_OS_OSX=1` selects
  `APPLE_KEXT_VTABLE_PADDING=1` in `OSMetaClass.h`. Without it an `IOService`
  subclass has 168 vtable slots instead of the kernel's 266 and KXLD rejects
  the class as binary-incompatible. `scripts/build-kexts.sh` now matches the
  kernel's `DEPLOYMENT_TARGET_FLAGS`.
- **External relocations.** `-keep_relocs` keeps the external relocation
  table KXLD needs to patch vtable slots and data references.
- **No debug symbols.** `-g0` keeps DWARF `N_STAB` entries out of the symbol
  table, which KXLD rejects.
- **A reachable SHA-256.** `OSKext::validateKextMapping()` calls
  `mach_vm_region_recurse()`, which hashes pointers with
  `VM_KERNEL_ADDRHASH()`. That needs `g_crypto_funcs`, normally registered by
  the corecrypto kext. `libkern/crypto/corecrypto_sha2.c` now falls back to
  the built-in `osfmk/corecrypto` digest when no provider has registered,
  following the same rule as the existing RNG fallbacks.

### Evidence

First, a codeless bundle proved the booter plumbing:

```
Reading startup extensions.
"name" not a kext
1 kext personalities sent to the IOCatalogue; matching started.
Couldn't alloc class "PearBootStub"
```

Then the executable `PearBootStub.kext` was built against the staged kernel
headers, embedded in pearBoot and loaded through the same `Driver-` entry:

```
pearos: PearBootStub kext start (id 10, addr 0xffffff7f80e01978)
...
pearos: PearBootStub IOService::start on IOResources
```

The first line is the kext's `kmod_info` start routine, run by
`OSKext::start()` after KXLD linked and relocated the image. The second is
`IOService::start()` dispatched by the IOCatalogue on the `IOResources`
provider, which requires the kext's `OSMetaClass` vtable to have been patched
correctly. Boot then continues to the (still unsatisfied) root-device match.

### Next step for layer 3

Load and mount a root filesystem through the same mechanism. That landed as
layer 3b below: the real IOStorageFamily and PureDarwin's ext4 kext ride along
with the stub, and the kernel mounts the RAM disk. What is still missing is a
userland on that filesystem.

## 3b. Root disk: RAM disk, IOStorageFamily and ext4

XNU needs two things to mount a root filesystem: a block device with a vnode
behind it, and a registered filesystem driver willing to be the root. Both now
arrive as booter kexts.

### RAM disk property and `md0`

pearBoot publishes `/chosen/memory-map` entries. A property named `RAMDisk`
holds two 64-bit fields (`uintptr_t[2]`): the physical base and the size of the
image. `IOKitBSDInit.cpp`'s `IOFindBSDRoot()` passes both to `mdevadd()`,
which shifts each right by 12 and creates `/dev/md0` and `/dev/rmd0`. With
`rd=md0` on the command line it then selects that device instead of waiting for
an `IOMedia`:

```
pearboot: RAM disk at 0x196d000
pearboot: RAM disk size 0x4000000
Added memory device md0/rmd0 (01000000/13000000) at FFFFFF800196E000 for 0000000004000000
BSD root: md0, major 1, minor 0
```

`scripts/build-rootfs.sh` builds the image with `mkfs.ext2` (ext2 on-disk
format, 1 KiB blocks, no journal/extents/64bit) and fills in the directories a
Darwin userland expects. `scripts/build-kexts.sh` embeds it through
`build.rs`, and `pearboot_core::payload` keeps it page-aligned because
`mdevadd()` shifts both fields by 12.

### IOStorageFamily

`third_party/IOStorageFamily` vendors Apple's storage family
(`IOStorageFamily-337.100.1`). It defines `IOStorage`, `IOMedia`,
`IOBlockStorageDriver` and the partition schemes, so the two name lookups that
previously asserted now resolve:

- `IOService::setRootMedia()` does
  `OSMetaClass::getMetaClassWithName("IOBlockStorageDriver")`.
- `IOService::publishHiddenMedia()` does the same for `"IOMedia"`.

Both asserted at `IOService.cpp:5399`/`5451` before the family was loaded. See
`third_party/IOStorageFamily/README.md` for the (minimal) local differences.

### ext4

`third_party/puredarwin-ext4` vendors PureDarwin's ext4 read-write driver. Its
`Info.plist` (bundle id `com.apple.filesystems.ext4`, KPI dependency `12.0`)
matches `IOResources`/`IOBSD`; `org_puredarwin_filesystems_ext4::start()` calls
`vfs_fsadd()`, which registers the `ext4` vfs with `VFS_TBLCANMOUNTROOT`, so
`vfs_mountroot()` tries it.

### What is proven

- Both kexts load through `/chosen/memory-map` and are linked by KXLD; each has
  a `_kmod_info` and every undefined symbol resolves against the KPI components
  its `OSBundleLibraries` declares (checked statically and at runtime).
- `IOService::setRootMedia()` and `publishHiddenMedia()` no longer assert: the
  `IOMedia`/`IOBlockStorageDriver` classes exist by the time root selection
  runs.
- `md0` exists, and the kernel mounts the ext2 image as root: `BSD root: md0`
  is followed by a working `/dev` mount (`devfs_kernel_mount`), which requires
  a mounted root. The mount itself prints nothing: the kernel config sets
  `CONFIG_NO_KPRINTF_STRINGS`, so `kprintf()` is a no-op for `KERNEL_PRIVATE`
  code and ext4's `E4LOG` ("registered ext4 filesystem", "mount ok") is
  compiled out. That is why the negative control below matters.
- **Negative control:** booting the same kexts with a zeroed image gives
  `cannot mount root, errno = 19` (`ENODEV`), so the successful mount above is
  ext4 reading the image, not an empty fallback.

### What is not proven

- **No userland.** `/sbin/launchd` is absent from the image, so boot panics in
  `load_init_program` with `errno 2` (`ENOENT`) right after a successful root
  mount. That is the next milestone, not a root-mount problem.
- `IOMediaBSDClient`'s `IOMedia`-based `/dev/disk*` publishing is not exercised:
  `md0` is a memory device with its own devfs node, so the boot path into the
  ext4 driver does not go through an `IOMedia` object.
- No real block driver (virtio-blk, NVMe, AHCI) exists yet, so no
  partition-scheme probing happens.

### Local changes

None in `xnu/`: the failure was a missing kext, not a missing kernel KPI. The
only pearOS files involved are `src/kexts/iostoragefamily/glue.cpp` (the
`_kmod_info` plus the `IOResources` load anchor the prelinked build gets for
free) and `src/kexts/ext4/glue.cpp` (the `_kmod_info`). The anchor personality
is added to the *generated* plist by
`src/kexts/iostoragefamily/add-load-anchor.py`; the upstream plist is untouched.
Two build flags mattered and are documented in `scripts/build-kexts.sh`: leave
`XNU_KERNEL_PRIVATE` undefined so the exported `MALLOC`/`FREE` and `IOMalloc`
remain visible, and do not put the toolchain's iOS `TargetConditionals.h` on the
include path or `APPLE_KEXT_VTABLE_PADDING` becomes 0 and every vtable is
rejected.

### Debug logging is compiled out

`config/MASTER` sets `CONFIG_NO_KPRINTF_STRINGS`, which maps `kprintf()` to a
no-op for `KERNEL_PRIVATE` code, so ext4's `E4LOG` lines never appear. Redefining
that macro for the kext build brings them back but changes the surrounding
header tier enough to crash the kext later in boot, so it is not done. The mount
is proved by the zeroed-image control above.


## 3c. OpenCore-style kext loading from the ESP

pearBoot embeds its core kexts from `build/kexts`, but additional drivers can
be loaded from the EFI System Partition at boot:

- `/EFI/pearboot/config.plist` or `/EFI/OC/config.plist` supplies OpenCore
  `Kernel/Add` entries (`BundlePath`, `PlistPath`, `ExecutablePath`, `Arch`,
  `Enabled`). When no `Kernel/Add` array exists, `/EFI/OC/Kexts` and
  `/EFI/pearboot/Kexts` are scanned for `*.kext` bundles.
- Each `Info.plist` is parsed and validated (`CFBundleIdentifier`,
  `CFBundleVersion`, `OSBundleCompatibleVersion`, `CFBundlePackageType`,
  `CFBundleExecutable`, `OSBundleLibraries`), and universal executables are
  narrowed to their x86_64 slice. Bad bundles are logged and skipped rather
  than aborting the boot.
- Embedded and ESP kexts are merged, deduplicated by bundle identifier and
  dependency-ordered using `OSBundleLibraries`; missing or incompatible
  dependencies are logged as warnings. The build script and runtime share the
  same `plist`/`kext` core modules.
- Kext files are read into UEFI pool buffers while boot services are active,
  copied into the reserved structures tail with the rest of the payload, and
  their pool buffers are freed before `ExitBootServices`.
- Long bundle identifiers get deterministic hashed `Driver-*` memory-map names
  so every entry stays within the 31-byte device-tree property-name limit.

The same `config.plist` can set `NVRAM/Add/<Apple GUID>/boot-args` or delete
it through `NVRAM/Delete`; see `docs/PEARBOOT.md` for the boot-argument
composition rules.

## Order of work

1. ~~Finish the in-kernel pthread provider~~ (`docs/PTHREAD-PROVIDER.md`);
   BSD boot is self-contained.
2. ~~Prove the booter kext path with a codeless kext~~: done, see layer 3.
3. ~~Prove KXLD end-to-end with an executable kext~~: done, see layer 3.
4. ~~Mount a root filesystem from the RAM disk~~: done, see layer 3b. The real
   IOStorageFamily and ext4 kexts load as booter kexts and the kernel mounts
   `md0`; a zeroed image fails with `cannot mount root, errno = 19`, which
   proves ext4 is doing the mount.
5. Boot an `init` from that filesystem: put a userland (or a minimal pearOS
   `init`) in the root image, then grow the driver set. Most drivers can start
   as in-kernel code (`PearPlatformExpert`, `PearCPU`) and move to kexts once
   the booter path is reliable.
6. Only then consider kernel collections, and only if boot-time kext loading
   becomes the bottleneck.
