# Real Darwin userland

How pearOS goes from the bootstrap shell to the real Darwin stack — dyld,
libSystem, and pearOS's own `launchd` — and what is verified and what is not.

## Where the binaries come from

There are two paths, and both are supported:

1. **Substitute the prebuilt artifact** (what a normal build does). A few MB.
2. **Compile from source in CI** (`.github/workflows/darwin-userland-source.yml`).
   Slower, but it proves the sources still build and gives us our own artifacts.

Either way the sources are **PureDarwin's**. [PureDarwin](https://github.com/PureDarwin/PureDarwin)
builds them from Apple's **open-source** trees, and its SDK is assembled from
open headers, so **no Apple SDK is downloaded or redistributed**. PureDarwin
publishes the results on its binary cache, `https://hydra.lab004.dev`.

The artifacts are **not** committed: they are Apple/PSL-licensed binaries, and
both paths reproduce them.

### Path 1: substitute (default)

```sh
scripts/fetch-puredarwin-userland.sh   # download; writes build/darwin-pd/store-paths.env
scripts/stage-darwin-userland.sh       # install into the root image
```

`fetch-puredarwin-userland.sh` needs a Nix with flakes and a PureDarwin checkout
at `third_party/PureDarwin` (override with `PEAROS_PD_FLAKE`). Substitution is
passed with `--option substituters` on the command line, because Nix ignores a
`substituters` line in `nix.conf` for an untrusted user. A custom store
(`PEAROS_NIX_STORE`) works and needs no root — but see the broken-symlink note
under path 2 before using one for a from-source build.

### Path 2: compile from source in CI

`.github/workflows/darwin-userland-source.yml` (manual or weekly) builds at a
pinned PureDarwin revision, checks the outputs are x86_64 Mach-O, packages them
as `darwin-userland-x86_64.tar.gz`, uploads the artifact and publishes a release.
Then:

```sh
PEAROS_USERLAND_TARBALL=/path/to/darwin-userland-x86_64.tar.gz \
  scripts/stage-darwin-userland.sh
```

The job works in two phases. It first fetches the dependencies *and* the
reference outputs, then runs `nix build --rebuild`, which compiles each
component locally and compares the result with the cached output. That is
"compile from source, and check the source still produces what is published".

Two things that do not work, recorded so they are not retried:

- Starting with `--rebuild` fails: `some outputs ... are not valid, so checking
  is not possible`. There has to be an output to compare against.
- Disabling substitution outright (`--option substituters ''`) fails: Nix then
  tries to build nixpkgs' bootstrap sources (`stage0-posix` and friends), which
  exist only as cache artifacts.

**Verified result** (run `userland-src-20261213-4`): the job ran ~1770
compiler/linker invocations, verified every output is `Mach-O 64-bit x86_64`,
published a 5 MB tarball, and an image staged from that tarball boots dyld to
exactly the same point as one staged from the cache. The two paths agree.

Also worth knowing: `external/corecrypto` is a git submodule of PureDarwin's
flake. Without it the configure step fails with `include could not find ...
corecrypto-src/pd/host-static.cmake`.

**Feasibility, as measured rather than assumed:**

- The SDK is a normal cache artifact (`puredarwin-oss-sdk-26.5`, 40 MB, built
  from open headers), not an Apple download.
- A real Apple libSystem source file (`libc/string/bcopy.c`) compiles to x86_64
  Mach-O against that SDK with a stock clang. A source tree needs its own include
  roots — `libplatform/private` supplies `platform/string.h`, and libc *generates*
  `libc_private.h` — which PureDarwin's CMake already enumerates.
- `ld64.lld -dylib -install_name ...` produces x86_64 dylibs, which is what
  libSystem needs.
- A from-source build of the whole tree is ~60 GB and hours; CI runs one
  component set at a time and relies on the cache for the toolchain.

What did **not** work locally, and why CI is unaffected:

- GNU and GitHub tarball mirrors are unreachable from the development host, so a
  dependency fetch timed out. Both caches have those tarballs, and CI has normal
  network access.
- An untrusted Nix user cannot substitute fixed-output derivations, and a custom
  `--store` leaves the cross-toolchain's absolute `/nix/store/...` symlinks
  dangling. CI runs as root with the default store, so neither applies.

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
