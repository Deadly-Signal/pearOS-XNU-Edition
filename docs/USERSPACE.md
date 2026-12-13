# Bootstrap userspace

How pearOS gets from "the kernel mounted a root filesystem" to "an interactive
shell on the serial console", and what replaces each missing piece until the
real Darwin userland (dyld, libSystem, launchd) exists.

## What runs

| Path | Source | What it is |
| --- | --- | --- |
| `/sbin/launchd` | `src/userspace/init` | Bootstrap PID 1 (`pearinit`). |
| `/bin/sh` | `src/userspace/sh` | Interactive shell (`pearsh`). |

Both are **static, `no_std` Rust `MH_EXECUTE` Mach-O binaries** for
`x86_64-apple-darwin`. They link nothing: no libSystem, no dyld, no libc.
XNU's `load_init_program()` execs `/sbin/launchd` and panics if that fails, so a
real `launchd` cannot be used yet — it needs libSystem, dyld, libxpc and
libdispatch.

### pearinit

1. opens `/dev/console` and points fds 0/1/2 at it (PID 1 inherits none);
2. prints a boot banner;
3. forks and execs `/bin/sh`, and re-execs it whenever it exits — PID 1 must
   never exit, because the kernel panics with "initproc failed to start";
4. reaps every child (the shell and reparented orphans) so no zombies build up.

### pearsh

Builtins: `echo`, `cd`, `pwd`, `help`, `exit`. Anything else is exec'd from
`/bin/NAME`, `./NAME` or an absolute path, inheriting the console descriptors.
The shell keeps its own `cwd` because Darwin resolves relative paths in the
kernel and there is no `getcwd()` syscall.

## The syscall ABI

`src/userspace/rt` is a small syscall runtime: each wrapper issues the
`syscall` instruction with the BSD class in the high bits of `RAX`
(`0x02000000 | number`), passes arguments in `RDI, RSI, RDX, R10`, and reads the
carry flag to turn the kernel's error return into `-errno`.

**XNU writes a second return value to `RDX` on every syscall**
(`unix_syscall64()` in `bsd/dev/i386/systemcalls.c`). The inline asm must
declare `RDX` clobbered (`lateout`/`inlateout`), otherwise LLVM is free to keep
a live value there across the call. That bug produced a subtle failure: a
`chdir` length calculation stayed in `RDX`, the next `memcpy` got a huge length
and ran into the stack guard page. Keep every wrapper's clobber list complete —
`RDX`, `RCX`, `R11`.

`src/userspace/rt/src/mem.rs` provides `memcpy`, `memmove`, `memset`, `memcmp`,
`strlen` and `__bzero`, which rustc emits calls to for ordinary Rust code.

## Console input needs `serial=3`

pearBoot's boot arguments use `serial=3`, not `serial=1`:

- bit 1 (`1`) — serial output;
- bit 2 (`2`) — serial input, which starts the kernel's serial keyboard poll
  thread (`serial_keyboard_init()` checks `SERIALMODE_INPUT`).

With only `serial=1` the console prints, but typed characters never reach
userspace.

## Building and testing

```sh
scripts/build-userland.sh --force   # cargo build -> build/userspace/bin
scripts/build-rootfs.sh --force     # ext2 image with /sbin/launchd, /bin/sh
scripts/build-pearboot.sh           # embed kernel + root image in pearboot.efi
scripts/test-shell-qemu.sh          # boots QEMU and asserts the shell path
```

`scripts/build-userland.sh` uses `scripts/xnu-userld`, which links the Rust
objects with the project's cctools `ld64` as a static `MH_EXECUTE`
(`-static -e __start`) — there is no macOS SDK on the host.

`scripts/test-shell-qemu.sh` drives the shell over a Unix-socket serial console
with `expect` and checks: pearinit runs, pearsh starts, `pwd`/`echo`/`cd`
(absolute and relative)/`help`, error paths (a missing directory for `cd`, a
command that cannot be exec'd) report errno and leave the shell running, an
external `/bin/sh` runs and returns, and pearinit restarts the shell after it
exits.

## Next step

The real stack now boots: dyld + libSystem, pearOS's `launchd` as PID 1, and an
interactive `/bin/bash` on the console. See [DARWIN-USERLAND.md](DARWIN-USERLAND.md)
and `scripts/test-darwin-shell-qemu.sh`.

Keep pearinit and pearsh small, static and dependency-free: they are the
fallback when the PureDarwin userland cannot be staged, and they are the
reference for what the kernel's user/kernel ABI must support.
