# Real Darwin userland

How pearOS goes from the bootstrap shell to the real Darwin stack — dyld,
libSystem, and pearOS's own `launchd` — and what is verified and what is not.

## Where the binaries come from

We do not build libSystem, dyld, libobjc, libc++ or the shells. They are
Apple-licensed and a from-source build needs Nix and roughly 60 GB of disk.

[PureDarwin](https://github.com/PureDarwin/PureDarwin) builds them from Apple's
**open-source** trees (its own SDK is assembled from open headers) and publishes
the results on its binary cache, `https://hydra.lab004.dev`. **Substituting a
prebuilt artifact is a download of a few MB** and needs no 60 GB build.

That is the approach from now on: **take the PureDarwin artifact, do not build
it**, unless we need to change a library itself.

```sh
scripts/fetch-puredarwin-userland.sh   # download; writes build/darwin-pd/store-paths.env
scripts/stage-darwin-userland.sh       # install into the root image
```

`fetch-puredarwin-userland.sh` needs a Nix with flakes and a PureDarwin checkout
at `third_party/PureDarwin` (override with `PEAROS_PD_FLAKE`). Substitution is
passed with `--option substituters` on the command line, because Nix ignores a
`substituters` line in `nix.conf` for an untrusted user. A custom store
(`PEAROS_NIX_STORE`) works and needs no root.

The artifacts are **not** committed: they are Apple/PSL-licensed binaries, and
the fetch script reproduces them from the cache.

| Path in the image | What |
| --- | --- |
| `/usr/lib/dyld` | the dynamic linker `load_dylinker()` execs |
| `/usr/lib/libSystem.B.dylib` | libc, libm, pthread, libdl, libinfo |
| `/usr/lib/system/libdyld.dylib` | libSystem's libdyld |
| `/usr/lib/libobjc.A.dylib` | ObjC runtime (dyld needs it) |
| `/usr/lib/libc++.1.dylib`, `/usr/lib/libc++abi.dylib` | C++ runtime (libobjc needs it) |
| `/usr/lib/{libc,libm,libdl,libpthread,libinfo}.dylib` | symlinks to libSystem, as on macOS |
| `/bin/bash`, `/bin/zsh` | the real shells |
| `/sbin/launchd` | pearOS's launchd (`pearOS-bsd/d`) |

## pearOS's launchd

`third_party/pearOS-d` vendors the [pearOS-bsd/d](https://github.com/pearOS-bsd/d)
repository: the daemons pearOS runs. Its `darwin/launchd` is the interesting one
for us:

- it makes a port and sets it with `task_set_special_port(TASK_BOOTSTRAP_PORT)`,
  so it becomes the system bootstrap server — **XNU already implements this**
  (`ipc_tt.c`, `TASK_BOOTSTRAP_PORT`);
- it answers the XPC look-up requests libxpc sends there;
- it starts jobs from `/System/Library/LaunchDaemons` plists on demand.

`scripts/build-launchd.sh` builds it with our own toolchain. The repo's
`Makefile` hardcodes `/usr/local/llvm21`; the script finds `ld64.lld` instead and
links against the `libSystem.tbd` stub, so no SDK is needed. Of `d`'s 16 Darwin
daemons, **all 16 build** with clang + `ld64.lld`; the rest need a working
libSystem first, which we now have on the image.

## What is verified

On the QEMU serial console, booting the real userland:

1. `load_init_program` finds `/sbin/launchd`.
2. **dyld runs.** It maps itself, sets the comm page, and resolves everything
   libSystem and launchd need — including libobjc and libc++/libc++abi.
3. launchd is loaded and entered.

Getting there needed three fixes to the staged set, each found from a real boot
failure, not a guess:

- `/usr/lib/system/libdyld.dylib` must exist; libSystem re-exports it, and dyld
  aborts with `dyld cache load error` without it. (It has to go in
  `/usr/lib/system/`, which `build-rootfs.sh` now creates.)
- dyld loads `libobjc.A.dylib`, and needs `___objc_personality_v0` from the C++
  runtime; without libobjc it dies with `Symbol not found`.
- libobjc links `libc++.1.dylib` and `libc++abi.dylib`; both are required.

## Known open issue: launchd stops after the comm page

After dyld finishes, the guest prints `dyld: setting comm page to 0x800000000`
and then nothing: no launchd banner, no panic, no exit. The control test — a
dynamically linked `/bin/bash` as PID 1 instead of launchd — reaches the same
point and fails there with `exit status 126` instead, so **dyld itself
completes** and the stop is in the program's first few instructions, before it
calls anything of its own.

`malformed`/`Library not loaded`/`Symbol not found` are all gone: the remaining
problem is not a missing image or export. Candidates to check next:

- launchd's very first Mach calls (`mach_port_allocate` on `mach_task_self_`);
  on Darwin that variable is a dyld-provided pointer that must be initialised, so
  a wrong value would fault rather than hang;
- `shared_region: ... vm_shared_region_start_address() returned 0x1` in the boot
  log, a shared-cache setup the kernel reports as failing;
- whether the stop is a fault that the kernel does not surface because no
  exception handler is installed for PID 1 in this configuration.

## Testing

```sh
scripts/build-rootfs.sh --force          # image with the bootstrap userland
scripts/fetch-puredarwin-userland.sh     # real libSystem/dyld/shells (download)
scripts/build-launchd.sh --force         # pearOS launchd
scripts/stage-darwin-userland.sh         # replace the bootstrap binaries
scripts/build-pearboot.sh                # embed kernel + image
scripts/boot-serial-test.py --timeout 200
```

`boot-serial-test.py` logs the whole serial console to a file and stops early on
a panic or a missing library, so a failed boot does not wait out the timeout.
Use `--expect` to wait for a marker and `--send` to type a line.

The bootstrap path (`scripts/test-shell-qemu.sh`, `pearinit` + `pearsh`) still
works and is the fallback while launchd is being brought up: it is static, so it
needs neither dyld nor libSystem. Keep it until launchd serves look-ups.

## Next

1. Find why launchd stops after dyld sets the comm page (see above).
2. Once launchd accepts a look-up, start the rest of `d`'s daemons and wire
   notifyd into `/System/Library/LaunchDaemons`.
3. Make launchd PID 1 and drop `pearinit` from the real image (keep it as the
   static fallback).
