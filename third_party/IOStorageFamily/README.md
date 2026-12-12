# IOStorageFamily (vendored)

Apple's I/O Kit storage family, taken from
<https://github.com/apple-oss-distributions/IOStorageFamily> (`main`,
`IOStorageFamily-337.100.1`, upstream commit
`7edb88fbae296fb7c8ce2f64e115e116e566d51c`).

Only the sources needed to build a root-disk stack are vendored: `IOStorage`,
`IOMedia`, `IOBlockStorageDriver`, `IOBlockStorageDevice`, the partition
schemes and the `IOMediaBSDClient` that publishes BSD device nodes. The
DriverKit framework target is vendored as `BlockStorageDeviceDriverKit/` for
completeness, but only its `.iig` definition is used: the `.cpp` half needs the
dext SDK to compile and nothing in the kernel calls it.

`APPLE_LICENSE` is the upstream license (Apple Public Source License 2.0).

## Local changes

Kept to the minimum needed to compile against this kernel tree:

1. **No DriverKit (dext) block-storage implementation is compiled.**
   `IOUserBlockStorageDevice` only exists in the dext SDK. The `.iig` file is
   vendored and turned into the kernel-side header plus RPC forwarders at build
   time by `.toolchain/xnu-linux/bin/iig`, because `IOBlockStorageDriver` casts
   its provider to that class in `handleStart()`. Nothing instantiates it in a
   booter kext, so the class is only linked, not exercised. The dext-side
   `IOUserBlockStorageDevice.cpp` and the framework `Info.plist` are vendored
   only for completeness and are not built.
2. **No edits to the `.cpp`/`.h` sources.** Every one is byte-identical to
   upstream. The build differences (include paths, `TARGET_OS_OSX`,
   `XNU_PLATFORM_MacOSX`, the SDK shims `TargetConditionals.h`) live in
   `scripts/build-kexts.sh`.
3. **`Info.plist` is unifdef'd** with `-DTARGET_OS_OSX` at build time: upstream
   keeps an `#if TARGET_OS_OSX` block that a plain plist parser rejects.
4. **A `_kmod_info` comes from pearOS glue**, not from the vendored sources:
   `src/kexts/iostoragefamily/glue.cpp` adds `KMOD_EXPLICIT_DECL` so KXLD can
   find the linked image's kmod_info (a kernel-collection build gets that from
   `__PRELINK_INFO` instead), plus a `PearIOStorageBootstrap` anchor personality
   added to the generated plist by `add-load-anchor.py`.
