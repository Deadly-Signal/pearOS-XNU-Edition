# PureDarwin ext4 (vendored)

PureDarwin's read-write ext4 filesystem driver for XNU, taken from
<https://github.com/PureDarwin/PureDarwin/tree/main/src/Kernel/Extensions/ext4>
(upstream commit `0e59641d2b3c676192195c5d7a1b332f41ff1288`).

Vendored files are the directory's `*.c`, `*.h`, `*.cpp`, `Info.plist` and
`CMakeLists.txt`. `macos/` is not vendored: it is an out-of-tree loader shim for
a different, higher KPI version (`20.0`); this kernel synthesises `12.0`
components and `Info.plist` already declares `12.0`.

Upstream has no per-directory license file; the sources carry no license header
and `Info.plist` credits "PureDarwin Project". `LICENSE.txt` therefore records
the PureDarwin Project's BSD-2-Clause terms (the text PureDarwin itself
distributes); keep it with the sources when redistributing. `README.md` here is
pearOS's note.

### Local changes

One source change, `ext4_xattr.c` `ibody_area()`: it read `i_extra_isize`
(offset 128 of the ext4 inode) before checking `em_inode_size > 128`. On a
classic 128-byte inode that read is past the inode and can cross into the next,
unmapped page: `ext4_xattr_get()` runs on every `ext4_vget()`, so it panicked
the kernel the first time an inode landed at the end of its block. The check
now comes first, which also matches the `em_inode_size <= 128` early return the
function already had. Upstream should get the same fix.

The IOKit shim also publishes `PearExt4RootReady` after successful VFS
registration so the RAM-disk root mount can synchronize with the driver. The bundle needs a `_kmod_info`
that a kernel-collection build provides from `__PRELINK_INFO`, so
`src/kexts/ext4/glue.cpp` adds the `KMOD_EXPLICIT_DECL`. Build flags live in
`scripts/build-kexts.sh`.

`-mno-red-zone` is required for every kext: x86-64 leaf functions would
otherwise keep locals in the 128-byte red zone below `%rsp` on the shared
kernel stack, where an interrupt handler overwrites them. That corrupted
`ext4_vget`'s file type and reproduced the intermittent launchd EIO.

`E4LOG` is compiled out: the kernel config sets `CONFIG_NO_KPRINTF_STRINGS`,
which maps `kprintf()` to a no-op for `KERNEL_PRIVATE` code. The driver is still
the one mounting the image; see `docs/KEXT-SUPPORT.md` for the evidence.

## How it gets mounted

`Info.plist` gives the kext an `IOResources`/`IOBSD` personality, so the
IOCatalogue requests and starts it once BSD is up. `ext4_iokit.cpp`'s
`org_puredarwin_filesystems_ext4::start()` calls `ext4_vfs_register()`, which
calls `vfs_fsadd()` with `VFS_TBLCANMOUNTROOT`; `vfs_mountroot()` then tries
ext4 for the root. `CMakeLists.txt` is kept for reference but the pearOS build
does not use it.
