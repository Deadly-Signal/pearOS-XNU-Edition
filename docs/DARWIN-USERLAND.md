# Real Darwin userland

How pearOS builds and stages the Darwin runtime, pearOS-bsd services, and desktop
applications on top of dyld, libSystem, and pearOS's own `launchd`.

## Build and stage

The unified entry point uses PureDarwin's pinned binary-cache outputs for
runtime dependencies when available; Nix prefers the signed OSS mirror by its
lower cache priority, with `cache.nixos.org` and PureDarwin Hydra as fallbacks.
Nix builds only cache misses. It then builds the checked-out pearOS-bsd
applications, daemons, services, display stack, and frameworks in dependency
order. It verifies symbols, executable
entry points, architectures, and staged Mach-O load-command closure; it does
not build an ISO or launch QEMU:

```sh
./scripts/build-pearos-userland.sh
```

This avoids rebuilding PureDarwin's full dependency graph on a clean host.
Only uncached PureDarwin outputs, the downstream-patched Onyx2D/CoreGraphics
overlays, and pearOS-bsd targets that need local source changes are compiled
here. Use `--from-source` only when intentionally validating PureDarwin's full
manifest; it rebuilds every output in
`scripts/lib/puredarwin-source-targets.list` and can take hours.
If the local PureDarwin checkout is dirty, the default build creates a temporary
clean worktree at that same pinned commit for Nix cache lookup, preserving the
developer's edited checkout. Set `PEAROS_PD_USE_DIRTY_FLAKE=1` only when testing
local PureDarwin Nix-expression changes.
The staged libSystem is built with the tracked libnv and libxpc overlays.
Libxpc owns `xpc_copy`: it copies value containers independently, wraps handles
while retaining their owners, and rejects unsupported types and excessively deep
graphs.
For ISO guest coverage, set `PEAROS_XPC_COPY_QEMU_TEST=1` when running both
`scripts/build-iso-userland.sh` and `scripts/test-darwin-shell-qemu.sh`. The
build stages the regression and audits its and both daemon bindings; the QEMU
runner requires its success marker and zero exit status. It covers shared and
singleton array values, independent copies, scalar types, errors, cycles and
the depth limit. ISO CI enables this option.
`--inventory` lists the discovered pearOS app recipes without building. The
output tree is `build/pearos-userland`, with the deployable root layout at
`build/pearos-userland/stage`.
In optional `--from-source` mode, the reference and source phases use Nix
`--fallback`: valid cache outputs are still substituted, while a missing or
hash-invalid substitute is rebuilt from its pinned derivation instead of
aborting. When a reference must be built locally, the `--rebuild` phase still
compiles it again, but compares against that local reference rather than an
invalid cache output.

The project uses the canonical machine-wide Nix store at `/nix/store`, since
PureDarwin outputs contain absolute store references. The pinned PureDarwin
flake and its source submodules are used by both build workflows. PureDarwin's
SDK is assembled from open headers; no Apple SDK or private Apple runtime
binaries are downloaded or redistributed.
`scripts/fetch-puredarwin-userland.sh` registers each fetched output as a Nix
garbage-collection root under `build/darwin-pd/nix-roots/`; the text manifest
alone is not visible to Nix's collector. Keep these generated roots while the
manifest is in use.

## Signed PureDarwin cache mirror

The preferred cache is `https://cdn.rx580iloveyou.qzz.io/nix-cache`. It is a
normal Nix binary cache with `Priority: 10`; the public signing key is tracked
at `scripts/lib/puredarwin-cache-public-key`. The private key must stay outside
the repository. The full PureDarwin package set, the downstream-patched
libSystem, and their store closures are published only to an explicitly scoped
OSS prefix:

```sh
PEAROS_PD_CACHE_OSS_URL=oss://my-custom-iso-storage/nix-cache/ \
  ./scripts/publish-puredarwin-cache.sh
```

The publisher requires the configured `ossutil` and a local Nix signing key at
`${XDG_CONFIG_HOME:-$HOME/.config}/nix/pearos-pd-cache.sec` (override with
`PEAROS_PD_CACHE_SIGNING_KEY`). Generate a key pair with
`nix-store --generate-binary-cache-key pearos-pd-cache-1 <secret-file> <public-file>`;
keep the secret file private and commit only the public key. The script stages
the signed closure outside the repository, checks that each `.narinfo` carries
the mirror signature, uploads only to the scoped prefix without deleting OSS
objects or changing their ACLs, and gives immutable NAR objects a long cache TTL.

With a multi-user Nix daemon, only trusted users can add a cache and its key
from a client command. A system administrator should append these settings to
the daemon's `nix.conf` (preserving existing keys) and restart the daemon:

```ini
trusted-substituters = https://cdn.rx580iloveyou.qzz.io/nix-cache
extra-trusted-public-keys = pearos-pd-cache-1:VM2wEp0427TWzNDgN2RsSln+kByNkUnk2oeFW4o+EWk= cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= hydra.lab004.dev-1:gPXVaEarmWgIFDuqmpf+9gXetBCC9jxzkZg+CZ8cC+M=
```

`nix store info` reports `Trusted: 0` when the current client cannot supply
additional daemon settings. Single-user Nix needs no daemon trust change; the
ISO workflows already mark their runner as trusted.

The CDN hostname already serves the OSS bucket. To enable edge caching, add a
Cloudflare Cache Rule matching hostname `cdn.rx580iloveyou.qzz.io` and path
`/nix-cache/*`. Set **Cache eligibility** to **Eligible for cache** (this is the
cache-everything behavior, but scoped to the cache prefix) and set **Edge TTL**
to respect the origin `Cache-Control` header. Do not enable it for the whole
hostname; `nix-cache-info` is short-lived and the signed store objects are
immutable.
The app builder uses the pearOS SDK's provenance-tracked public Apple CUPS
headers. Add Printer links to PureDarwin's open `libcups` runtime; the SDK
headers do not add a CUPS daemon to the image.
Objective-C clients of PureDarwin CoreText are compiled with its
`CORETEXT_INSIDE_BUILD` declaration enabled, matching the runtime's
`KTFont`-backed `CTFontRef` representation while C clients keep the opaque
pointer declaration.

The **Darwin userland from source** workflow builds and stages pearOS-bsd from
source using cached PureDarwin dependencies by default. Its manual
`rebuild_puredarwin` input opts into the slower PureDarwin source verification.
The **Bootable x86_64 ISO** workflow uses the same cache-first unified build
before assembling the root image. Cache outages retain the static
bootstrap-image fallback; configuration and pearOS build errors remain fatal.

| Path in the image | What |
| --- | --- |
| `/usr/lib/dyld` | the dynamic linker `load_dylinker()` execs |
| `/usr/lib/libSystem.B.dylib` | libc, libm, pthread, libdl, libinfo |
| `/usr/lib/system/libdyld.dylib` | libSystem's libdyld |
| `/usr/lib/libobjc.A.dylib` | ObjC runtime (dyld needs it) |
| `/usr/lib/libc++.1.dylib`, `/usr/lib/libc++abi.dylib` | C++ runtime (libobjc needs it) |
| `/usr/lib/{libc,libm,libdl,libpthread,libinfo}.dylib` | symlinks to libSystem, as on macOS |
| `/bin/bash`, `/bin/zsh` | the real shells |
| `/bin/toybox` | one multi-call binary linked as `ls`, `cat`, `grep`, `sed`, `find`, `tar`, … |
| `/sbin/launchd` | pearOS's launchd (`pearOS-bsd/d`) |
| `/usr/sbin/notifyd` | the notification service launchd starts by default |
| `/usr/lib/libCoreDataObjC.dylib` | PureDarwin's open CoreData runtime used by Cocoa |
| `/System/Library/Frameworks/*` | the open frameworks used by the desktop, apps, and services |
| `/System/Library/Frameworks/Cocoa.framework` | PureDarwin's umbrella re-exporting Foundation, AppKit, and CoreData |
| `/System/Library/CoreServices/*` | the desktop shell and bundled core apps |
| `/usr/libexec/pearos/*` | pearOS daemons, system services, and the supported app inventory |
| `/usr/libexec/pearos/jobs/*.plist` | their jobs; launchd loads every plist in this directory at boot |

## pearOS's launchd

`third_party/pearOS-d` vendors the [pearOS-bsd/d](https://github.com/pearOS-bsd/d)
repository: the daemons pearOS runs. Its `darwin/launchd` is the interesting one
for us:

- it makes a port and sets it with `task_set_special_port(TASK_BOOTSTRAP_PORT)`,
  so it becomes the system bootstrap server — **XNU already implements this**
  (`ipc_tt.c`, `TASK_BOOTSTRAP_PORT`);
- it answers the XPC look-up requests libxpc sends there;
- it answers the `check_in2` MIG call (0x192) that `bootstrap_check_in` sends,
  with a port descriptor that moves the receive right;
- it answers the legacy MIG look-up (`look_up2`, 0x194) that
  `bootstrap_look_up(2)` sends, with a one-descriptor complex reply — a
  different MIG layout from `check_in2`, which libSystem validates exactly;
- it loads every `*.plist` in `/System/Library/LaunchDaemons` and in
  `/usr/libexec/pearos/jobs` at the start (a label is loaded once), which is
  where pearOS's own daemons install their jobs;
- it starts a job at load when the plist says `RunAtLoad`, otherwise at the first
  look-up of one of its `MachServices` names (both MIG and XPC look-ups), as on
  a Mac;
- loads notifyd and the console shell as `KeepAlive` jobs from
  `/usr/libexec/pearos/jobs`; both restart after exiting. Built-in definitions
  remain as a fallback for older/minimal root images.

The supported daemon and service targets are inventoried in
`scripts/lib/pearos-daemons.list` and `scripts/lib/pearos-services.list`.
`scripts/build-pearos-userland.sh` builds them after their framework
dependencies, then stages the outputs and their required open runtime closure.

`scripts/build-launchd.sh` builds launchd, notifyd and `pear-console-session`
with the cross toolchain. The console-shell job runs the latter before Bash:
it creates a separate session, acquires the inherited console as its controlling
tty and sets the foreground process group. This allows the BSD tty to deliver
keyboard interrupts and job-control signals to the foreground job rather than
to launchd. If the tty cannot be acquired, it logs the failure and still offers
a recovery shell. The upstream BSD build recipes are used where available;
compatibility adjustments are applied to private source copies rather than
editing the checked-out submodules.

## What is verified

On the QEMU serial console, booting the real userland:

1. `load_init_program` finds `/sbin/launchd`.
2. **dyld runs.** It maps itself, sets the comm page, and resolves everything
   libSystem and launchd need — including libobjc and libc++/libc++abi.
3. launchd is loaded, enters `main`, and serves the bootstrap port.
4. launchd loads the job plists and starts `/usr/sbin/notifyd` and `/bin/bash`;
   bash prints an interactive prompt on the serial console with the login
   environment (`PATH`, `HOME`, `SHELL`, `TERM`, `USER`, `LOGNAME`).
5. Input reaches bash: `echo`, `pwd` and `cd` work, a missing command is
   reported without killing the shell, and `/bin/bash -c ...` forks and execs
   another bash. `exit` ends that shell and launchd starts a new one.
6. A bootstrap look-up of `com.apple.system.opendirectoryd.libinfo` (the
   `lookuptest` diagnostic) starts `opendirectoryd` on demand; it checks its
   libinfo and membership services in and its own `main` runs while the shell
   stays usable.

Getting there needed three fixes to the staged set, each found from a real boot
failure, not a guess:

- `/usr/lib/system/libdyld.dylib` must exist; libSystem re-exports it, and dyld
  aborts with `dyld cache load error` without it. (It has to go in
  `/usr/lib/system/`, which `build-rootfs.sh` now creates.)
- dyld loads `libobjc.A.dylib`, and needs `___objc_personality_v0` from the C++
  runtime; without libobjc it dies with `Symbol not found`.
- libobjc links `libc++.1.dylib` and `libc++abi.dylib`; both are required.

## Solved: launchd used to stop after the comm page

The guest used to print `dyld: setting comm page to 0x800000000` and then
nothing. dyld completed; the stop was in launchd's own first instructions.

The cause was the process environment, not the loader: XNU starts PID 1 with no
open file descriptors, and launchd's `out()` writes to fd 2. Those writes failed
with `EBADF`, so every banner and request log line silently disappeared and a
healthy launchd looked stopped. On macOS launchd opens the console itself;
`init_console()` now does the same (opens `/dev/console` and `dup2`s it onto
0/1/2) before anything else.

With that fixed, `bootstrap_check_in` clients (notifyd) needed a real MIG reply:
`reply_checkin()` returns the 64-byte `check_in2` answer with the port descriptor
that moves the receive right. This is a different protocol from the XPC look-up
reply and must not reuse it.

A third bug was in the default job list: the start loop took its entry count
from `argc`, assuming the built-in list held exactly one program, so any second
default job was silently skipped. It now counts the list.

## Runtime regression (separate)

The build-and-stage command above performs host-side Mach-O checks only. It
does not build or launch a guest. The following runtime regression is a
separate follow-up and requires an ISO assembled as described in
`docs/BUILDING.md`.

```sh
scripts/test-darwin-shell-qemu.sh --toybox --services  # drive bash + daemons
```

The shell test needs `expect`, `nc`, Rust, QEMU with OVMF, and `e2fsprogs`
(`mkfs.ext2` and `debugfs`). It connects QEMU's serial port to a Unix socket:
launchd serves the bootstrap port, starts the console shell, the shell has its
login environment and runs builtins, a failing command leaves it alive, an
external `/bin/bash -c` returns to the prompt, and `exit` makes launchd start
the shell again. Commands print an exit-status marker assembled at runtime so
the serial input echo cannot satisfy a command assertion. The test also mounts
the disposable VirtIO disk with `/sbin/pearmount`, reads and writes files,
unmounts it, and checks the host image and QEMU's flush count. With `--toybox`
it drives the toybox applets, and with
`--services` it uses `lookuptest` to start and check in `opendirectoryd`.

The test configures the BSD Ethernet interface with
`/sbin/pearnet en0 10.0.2.15 24 10.0.2.2 7777`. The last two arguments
select the test peer; omit them to configure only the IPv4 address and
prefix. The peer runs over QEMU's framed Ethernet socket, so the test
does not need host routes or a TAP device.

The same regression checks the default standard-VGA GOP console with QMP
screendumps decoded against XNU's ISO font: buffered kernel messages are
asserted before shell interaction, then a shell marker and prompt are checked
after commands have been sent through the serial socket. Use `--tap --mq
--link-change --virtio-recovery` with an EFI built using
`PEARBOOT_FEATURES=virtio-recovery-test` to additionally test the TAP backend,
two network queue pairs, reset recovery and QMP link events.

`scripts/boot-serial-test.py` logs the whole serial console to a file and stops
early on a panic or a missing library, so a failed boot does not wait out the
timeout. Use `--expect` to wait for a marker and `--send` to type a line.

The static bootstrap path (`scripts/test-shell-qemu.sh`, `pearinit` + `pearsh`)
also still works: it needs neither dyld nor libSystem, so keep it as the
fallback when staging the real userland is not possible.

## Next

1. Exercise CFPreferences read/write requests from a guest client; `cfprefsd`
   already loads and checks its daemon service in the staged runtime.
2. Replace the console-shell job with a stable login/`getty` job that owns the
   console.
3. Replace the `lookuptest` diagnostic with a real `launchctl`-like tool for
   listing and starting jobs.
