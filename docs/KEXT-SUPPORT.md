# Kext support: what is enabled, what is missing

This document is the status of kernel-extension support in pearOS, and the
reasoning behind each step. Keep it current as pieces land.

## Layers of kext support

| Layer | Meaning | Status |
| --- | --- | --- |
| 1. Runtime linker (`KXLD`) | The kernel can relocate and link a kext Mach-O against its own symbols at load time. | **Enabled** (config), see below. |
| 2. Collection parsing | The kernel can consume a prelinked kernel collection (`__PRELINK_TEXT` / `__PRELINK_INFO`) handed over by the boot loader. | Not implemented in `pearBoot`. |
| 3. Booter kexts | The kernel can consume raw kext blobs from `/chosen/memory-map` `Driver-*` entries (legacy `mkext`/booter path). | **Proven** end-to-end with a codeless kext; see below. |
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

## 3. Booter kexts (proven end-to-end)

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

### Evidence

```
Reading startup extensions.
"name" not a kext
...
1 kext personalities sent to the IOCatalogue; matching started.
...
Couldn't alloc class "PearBootStub"
```

The `"name" not a kext` line is the synthetic device-tree `name` property of the
memory-map node. The personality count going from 0 to 1 proves the kernel read
the entry, unserialized the plist and registered the personality, and
`Couldn't alloc class` proves the catalogue then dispatched it to a driver class
(which the stub deliberately does not implement, since it has no executable).

### Why codeless first

`sLoadEnabled` starts true, `VM_MAPPED_KEXTS` is 1 on x86_64 so the
"not in a kext collection" gate is compiled out, and `keepsyms=1` (already on
the boot command line) keeps the kernel's `__LINKEDIT` symbol table — 68k symbols
for KXLD to link against. A codeless bundle proves the whole booter plumbing
before an executable has to link.

### Next step for layer 3

Build a real kext with `xnu/libkern/kxld` support: a Mach-O with `__kmod_info`
and a start/stop entry point, signed off against the kernel's exported symbols,
published as the executable of the same `Driver-` entry.


## Order of work

1. ~~Finish the in-kernel pthread provider~~ (`docs/PTHREAD-PROVIDER.md`);
   BSD boot is self-contained.
2. ~~Prove the booter kext path with a codeless kext~~: done, see layer 3.
3. Prove KXLD end-to-end with an executable kext: build one against the
   kernel's exported symbols, hand it over as the executable of a `Driver-`
   entry, and check that `OSKext::load()` links and starts it.
4. Grow the driver set. Most drivers can start as in-kernel code
   (`PearPlatformExpert`, `PearCPU`), and move to kexts once the booter path is
   reliable.
5. Only then consider kernel collections, and only if boot-time kext loading
   becomes the bottleneck.
