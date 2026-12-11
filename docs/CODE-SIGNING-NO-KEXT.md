# Code signing on a kernel without AMFI/Image4

## What XNU expects

Code signing state in XNU is split across three pieces:

| Piece | Owner | Supplies |
| --- | --- | --- |
| `img4if` | AppleImage4 kext | The `img4_runtime_t` image4 runtimes, payload/manifest extraction, chip specs. |
| `amfi` | AppleMobileFileIntegrity kext | `amfi_t`: entitlement queries, and the `TrustCacheInterface_t` that actually implements libTrustCache (`load`, `loadModule`, `query`, `getCapabilities`, `checkRuntimeForUUID`, ...). |
| Trust cache runtime | XNU (`bsd/kern/kern_trustcache.c`) | Thin wrappers that take the runtime lock and call through the AMFI interface. |

`trust_cache_runtime_init()` used to `panic("image4 interface not available")`
when the kexts had not registered their interfaces. On macOS that can never
happen: both kexts are part of every kernel collection.

## pearOS: the provider-absent configuration

pearOS boots a bare `mach_kernel` with no kexts, so there is no `img4if` and no
`amfi`. That is not a corrupted kernel, it is a kernel with **no trust cache
provider**. The honest behaviour is to say so once and then treat every trust
cache operation as "nothing is loaded / not supported", instead of
dereferencing a NULL interface table:

| Location | Behaviour without a provider |
| --- | --- |
| `trust_cache_runtime_init()` | Zeroes the immutable/mutable runtimes, initialises the lock and logs `trust cache: no AMFI/Image4 provider in this kernel; trust cache loading disabled`. |
| `load_static_trust_cache()` | Reports `no external trust caches loaded (no AMFI/Image4 provider)` and returns; the boot-loader segment (if any) is ignored. |
| `load_trust_cache[_with_type]()` | Returns `KERN_NOT_SUPPORTED`. |
| `unload_trust_cache()` | Returns `KERN_NOT_SUPPORTED` without an entitlement check (there is no entitlement database). |
| `xnu_query_trust_cache()` / `check_trust_cache_runtime_for_uuid()` | Return `KERN_NOT_FOUND`: an empty cache contains nothing. |
| `IOTaskHasEntitlement()`, `IOTaskHasStringEntitlement()`, `IOTaskHasEntitlementAsBooleanOrObject()`, `IOTaskGetEntitlement()` | Return false/NULL. |
| `csblob_entitlements_dictionary_copy()` | Returns NULL with a log line instead of panicking. |
| `cs_blob_cleanup()` / `csblob_invalidate_flags()` | Skip the AMFI invalidate hook, still release the object. |
| `accelerate_entitlement_queries()` | Skips AMFI acceleration; the plain CE context stays valid. |

### Consequences

- Static, engineering and loadable trust caches never exist, so platform
  binaries are not trusted. pearOS binaries must carry their own signatures
  and be handled by whatever code-signing policy the platform provides later.
- No task holds entitlements: IOKit and OSKext entitlement checks deny.
- Nothing in this path can panic the kernel at boot any more; the checks are
  explicit "no provider" branches rather than assumptions.

### Future work

An in-kernel replacement for the AMFI/AppleImage4 interfaces (libTrustCache
plus the entitlement engine) is required before pearOS can run signed Apple
binaries with platform privileges. Until then this mode is the supported
configuration for the bare kernel, and it is what makes the boot progress past
`trust_cache_init`.
