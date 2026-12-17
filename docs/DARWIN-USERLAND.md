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

`fetch-puredarwin-userland.sh` needs a PureDarwin checkout at
`third_party/PureDarwin` (override with `PEAROS_PD_FLAKE`). The project uses one
machine-wide Nix store at `/nix/store`; do not set a custom `--store` or create
per-project Nix stores. PureDarwin toolchain outputs contain absolute references
to this canonical path, so separate stores leave dependencies dangling and waste
disk space. `scripts/lib/nix-toolchain.sh` prefers the supported Nix CLI from the
system profile, even when an older Nix is earlier on `PATH`. If no supported
CLI is available, `scripts/setup-nix.sh` installs the official single-user
client and enables flakes plus the PureDarwin cache in the user's Nix
configuration. Nix setup can also be run explicitly. Substitution is passed with
`--option substituters` on the command line, because Nix ignores a
`substituters` line in `nix.conf` for an untrusted user.
Nix also needs PureDarwin's full Git history to compute the flake's `revCount`.
If the submodule was initialized with `--depth 1`, run
`git -C third_party/PureDarwin fetch --unshallow` before fetching the runtime.

The script first probes `$PEAROS_PD_CACHE/nix-cache-info` (default
`https://hydra.lab004.dev`) with a bounded timeout. On an upstream outage it
exits 75 (`EX_TEMPFAIL`) without touching an existing `store-paths.env`. The
script also retries transient HTTP 408/429/5xx errors while substituting an
artifact, then returns 75 if the cache remains unavailable. The bootable-ISO
workflow warns and builds/tests the ISO with the static bootstrap root image
for either outage path; configuration and flake errors remain fatal. Once the
cache is available again, the normal Darwin userland stage resumes.

### Path 2: compile from source in CI

`.github/workflows/darwin-userland-source.yml` (manual or weekly) builds at the
PureDarwin revision pinned by this repository's submodule, checks the outputs
are x86_64 Mach-O, packages them as `darwin-userland-x86_64.tar.gz` and uploads
it as a GitHub Actions artifact. The ISO and source-build workflows both use
that gitlink, so their PureDarwin package sets cannot drift independently. Both
clone the pinned revision with full history because Nix needs PureDarwin's
`revCount` during flake evaluation; the source workflow does not publish
releases automatically.
Then:

```sh
PEAROS_USERLAND_TARBALL=/path/to/darwin-userland-x86_64.tar.gz \
  scripts/stage-darwin-userland.sh
```

To fetch the newest CI artifact without leaving the shell:

```sh
gh run download "$(gh run list --workflow 'Darwin userland from source' \
    --limit 1 --json databaseId -q '.[0].databaseId')" \
    --name darwin-userland-x86_64 --dir /tmp/userland
PEAROS_USERLAND_TARBALL=/tmp/userland/darwin-userland-x86_64.tar.gz \
  scripts/stage-darwin-userland.sh
scripts/test-darwin-shell-qemu.sh --toybox
```

The artifact contains bash, zsh, **toybox** and its `applets.txt`. Toybox is one
multi-call binary configured with ~90 applets (`ls`, `cat`, `grep`, `sed`,
`find`, `tar`, `gzip`, `diff`, `sort`, …), which is how PureDarwin ships the
utilities its own images use; there is no separate package per GNU tool. The
staging script links every applet that does not shadow an already installed
program, so `/bin/bash` and the static `/bin/sh` stay as they are; it also drops
the `toybox_*` build knobs that `applets.txt` lists as if they were applets.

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
- An untrusted Nix user cannot substitute fixed-output derivations. CI runs as
  root with the standard store, so that restriction does not apply there.

| Path in the image | What |
| --- | --- |
| `/usr/lib/dyld` | the dynamic linker `load_dylinker()` execs |
| `/usr/lib/libSystem.B.dylib` | libc, libm, pthread, libdl, libinfo |
| `/usr/lib/system/libdyld.dylib` | libSystem's libdyld |
| `/usr/lib/libobjc.A.dylib` | ObjC runtime (dyld needs it) |
| `/usr/lib/libc++.1.dylib`, `/usr/lib/libc++abi.dylib` | C++ runtime (libobjc needs it) |
| `/usr/lib/{libc,libm,libdl,libpthread,libinfo}.dylib` | symlinks to libSystem, as on macOS |
| `/bin/bash`, `/bin/zsh` | the real shells |
| `/bin/toybox` | one multi-call binary linked as `ls`, `cat`, `grep`, `sed`, `find`, `tar`, … (when the artifact carries it) |
| `/sbin/launchd` | pearOS's launchd (`pearOS-bsd/d`) |
| `/usr/sbin/notifyd` | the notification service launchd starts by default |
| `/usr/libexec/pearos/*` | d's other daemons: `distnoted`, `opendirectoryd`, `runningboardd`, `tccd` |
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

The daemons that need nothing but libSystem are built by
`scripts/build-pearos-daemons.sh` from `scripts/lib/pearos-daemons.list`:
`distnoted`, `opendirectoryd`, `runningboardd`, `tccd`, plus the `lookuptest`
diagnostic. The Foundation/CoreFoundation daemons of `d` (and `cfprefsd`) wait
until those frameworks are staged.

`scripts/build-launchd.sh` builds launchd, notifyd and `pear-console-session`
with our own toolchain. The console-shell job runs the latter before Bash:
it creates a separate session, acquires the inherited console as its controlling
tty and sets the foreground process group. This allows the BSD tty to deliver
keyboard interrupts and job-control signals to the foreground job rather than
to launchd. If the tty cannot be acquired, it logs the failure and still offers
a recovery shell.
The repo's `Makefile` hardcodes `/usr/local/llvm21`; the scripts find `ld64.lld`
instead and link against the `libSystem.tbd` stubs, so no SDK is needed. Of
`d`'s 16 Darwin daemons, **all 16 build** with clang + `ld64.lld`; the ones that
are not staged need CoreFoundation/Foundation at run time.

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

## Testing

```sh
scripts/build-userland.sh                # static bootstrap tools, including pearmount and pearnet
scripts/build-rootfs.sh --force          # image with the bootstrap userland
scripts/fetch-puredarwin-userland.sh     # real libSystem/dyld/shells (download)
scripts/build-launchd.sh --force         # pearOS launchd + notifyd + console session
scripts/build-pearos-daemons.sh --force  # distnoted, opendirectoryd, ...
scripts/stage-darwin-userland.sh         # replace the bootstrap binaries
scripts/build-kexts.sh --only PearVirtIO --force  # rebuild storage/network driver
scripts/build-pearboot.sh                # embed kernel + image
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

1. Verify the Foundation-based daemons of `d` after the CI artifact includes
   CoreFoundation/Foundation/ICU. `cfprefsd` now loads and checks its daemon
   service in from the expanded artifact; exercise CFPreferences read/write
   requests from a guest client next.
2. Replace the console-shell job with a stable login/`getty` job that owns the
   console.
3. Replace the `lookuptest` diagnostic with a real `launchctl`-like tool for
   listing and starting jobs.
