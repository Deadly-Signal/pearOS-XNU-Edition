# Project status

**Status: kernel boots under QEMU, mounts a root filesystem, and runs an
interactive shell and the [basic desktop](DARWIN-DESKTOP.md).**

XNU is pinned, the Linux cross-toolchain and fakeroot are built, and a
`DEVELOPMENT` x86_64 Mach-O kernel links (`__TEXT` at `0xffffff8000200000`).
The MIT `pearBoot` UEFI loader boots that kernel through `pstart`, `vstart`,
ACPI discovery and BSD init; Apple's IOStorageFamily and PureDarwin's ext4 kext
load as booter kexts and mount the RAM disk as root. From there the static
bootstrap `pearinit` (installed as `/sbin/launchd`) execs `pearsh` at `/bin/sh`
on the serial console.

The real Darwin userland boots, and WindowServer/SkyLight passes QEMU
window-pixel and keyboard-input checks. A fresh QEMU run also verifies AppKit
drawing, QuartzCore layer rendering, and AppKit keyboard delivery using the
source-built graphics stack. The Darwin image runs the upstream Dock, Finder,
Terminal and TopBar with a bundled wallpaper.

See [todo.md](../todo.md) and the [documentation index](README.md).
