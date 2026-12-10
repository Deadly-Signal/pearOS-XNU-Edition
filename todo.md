# pearOS XNU Edition — TODO

Status: **Phase 0 (bootstrap)**. `[x]` = done and present in this repository,
`[ ]` = not done. Keep this file honest: only tick an item when the result is
committed and reproducible.

Target for **v0.1**: XNU boots in QEMU (arm64, `-M virt`) far enough to start a
pearOS/Darwin `init` and print a shell prompt over serial.

---

## Phase 0 — Project infrastructure

- [x] Initialise the git repository with the `xnu/`, `src/`, `docs/`,
      `patches/`, `scripts/` and `tests/` layout.
- [x] Add dual licensing: MIT for this project's code, APSL 2.0 for XNU alone
      (`LICENSE`, `LICENSES/APSL-2.0.txt`).
- [x] Clone Apple's XNU as a git submodule pinned to **`xnu-12377.121.6`**.
- [x] Research how to cross-compile XNU on a Linux host and document it
      (`docs/KERNEL-BUILD-LINUX.md`, `docs/KERNEL-TOOLCHAIN.md`).
- [x] Create the meson userspace skeleton (`src/libpearos`, a hello app, tests).
- [x] Add host dependency check and Debian installer scripts.
- [x] Set up the light QEMU smoke test (`tests/qemu`, separate meson project).
- [x] Add GitHub Actions CI for userspace, QEMU smoke and cross-compile checks.
- [x] Document architecture, QEMU plan, licensing and docs index.
- [ ] Fork `apple-oss-distributions/xnu` under the pearOS organisation and
      point the submodule at the fork.
- [ ] Create the `pearos/xnu-12377` branch in the fork; commit project
      modifications there instead of only carrying patches out of tree.
- [ ] Add `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md` and a DCO/sign-off check in
      CI (all commits must be made with `git commit -s`).
- [ ] Add `SECURITY.md` and a vulnerability-reporting address.
- [ ] Pin the external toolchain repository by commit SHA and record it in
      `docs/KERNEL-TOOLCHAIN.md`.
- [ ] Decide the canonical build-entry command for kernel + userspace (a single
      `./build.sh` wrapper around meson and the kernel makefiles).

## Phase 1 — Linux cross toolchain and kernel build

- [ ] Install the missing Debian 13 host packages (`autoconf`, `automake`,
      `unifdef`, `tcsh`, `lzfse`/`liblzfse-dev`, `libdispatch`/BlocksRuntime
      sources as needed). The current host has no passwordless sudo.
- [ ] Bootstrap [`xnu-linux-toolchain`](https://github.com/Allenwdk/xnu-linux-toolchain)
      into a project-local prefix: MIG, cctools-port ld64, libdispatch,
      BlocksRuntime, host compatibility library and shims.
- [ ] Verify clang cross-compiles a Mach-O arm64 object from this x86_64 host.
- [ ] Verify cctools ld64 links with the full XNU arm64 kernel option set
      (`-image_base`, `-segaddr`, `-segment_order`, `-alias_list`, …).
- [ ] Verify MIG processes the real xnu `.defs` files with the Linux build.
- [ ] Apply and upstream the Linux portability patches
      (`linux-host-tools`, `portable-kalloc-type-builtins`,
      `llvm-clang-arm64-crypto-asm`, `iig-method-forwarders`,
      `linux-link-shims`).
- [ ] Rebase `linux-host-tools` and `linux-link-shims` for
      `xnu-12377.121.6` (the other three already apply cleanly).
- [ ] Build `libfirehose_kernel` without `xcodebuild`.
- [ ] Build a `DEVELOPMENT` ARM64 kernel as a Mach-O with `__TEXT` at
      `0xfffffff007004000`.
- [ ] Build a `RELEASE` ARM64 kernel and the required kexts.
- [ ] Confirm the build is deterministic (two clean builds, same SHA-256).
- [ ] Add a GitHub Actions job that builds the kernel on `ubuntu-latest`.
- [ ] Decide 4K vs 16K page size for the target (macOS-like 16K vs iOS/QEMU
      friendly 4K); record the decision in `docs/DECISIONS.md`.

## Phase 2 — Kernel boot in QEMU

- [ ] Choose and integrate the arm64 virtual platform expert
      ([UniXNU `ArmVirtPlatform`](https://github.com/UniXNU/ArmVirtPlatform) or
      the macOS-DroidVM equivalent).
- [ ] Generate the QEMU `virt` device tree and teach the kernel to consume it.
- [ ] Add a UEFI payload/bootloader (UniXNU `DarwinBoot` or an equivalent).
- [ ] Link a bootable kernel collection (kernel + kexts) on Linux.
- [ ] Boot XNU to its console in `qemu-system-aarch64 -M virt -nographic`.
- [ ] Add virtio-blk root disk, virtio-net and serial console plumbing.
- [ ] Replace the bare-metal smoke payload with an automated XNU boot test
      (timeout + serial log markers) once the kernel boots.
- [ ] Collect panic and fault logs from the QEMU serial console in CI.

## Phase 3 — Darwin userspace

- [ ] Write the userspace ABI strategy: reuse open Darwin components
      (dyld, libSystem, libdispatch, libobjc, libc++) and the
      [pearOS BSD](https://github.com/pearOS-bsd) userland where ABI-compatible.
- [ ] Build dyld and the base runtime libraries for arm64 Darwin.
- [ ] Bring up `launchd` (or a minimal pearOS `init`) as PID 1.
- [ ] Create a minimal root filesystem image with `/System`, `/usr`, `/etc`,
      `/var` and a writable data volume.
- [ ] Get a shell running on the serial console.
- [ ] Bring up the pearOS package tooling (`pkgbuild` / package-repo format).
- [ ] Define the `macdeps` policy: no Apple binaries in the repository; users
      may supply their own system disk.

## Phase 4 — pearOS desktop

- [ ] Bring up `WindowServer` + `SkyLight` from the pearOS BSD stack.
- [ ] Bring up `AppKit`, `QuartzCore` and `CoreGraphics` equivalents.
- [ ] Write virtio-gpu display support (framebuffer first, accelerated later).
- [ ] Write virtio keyboard/pointer input support.
- [ ] Port the pearOS desktop shell: Dock, menu bar, Control Center, Spotlight,
      Finder, Terminal, TextEdit.
- [ ] pearOS theming and Liquid Glass (`Solarium`) on XNU.
- [ ] Installer and first-boot experience (auto-login for the VM image).

## Phase 5 — Quality, CI and release

- [ ] Pipeline: userspace build → kernel build → QEMU boot → desktop smoke test.
- [ ] Reproducible-build verification in CI.
- [ ] Publish versioned QEMU images and a kernel/kext kit.
- [ ] Document a hardware bring-up guide (Apple Silicon and non-Apple arm64).
- [ ] Website and release notes at pearos.xyz.
- [ ] Security policy and update mechanism.

---

## Current blockers / notes

- **Host resources:** this machine is Debian 13 x86_64, 2 vCPU, ~7 GB RAM,
  30 GB free. A cold XNU build measured ~205 s on 32 cores upstream; expect
  tens of minutes here and possible memory pressure. CI should do the heavy
  kernel builds; local runs should use `JOBS=2`.
- **No Apple SDK:** the kernel path must use generated headers (`installhdrs`),
  a fakeroot, and the host-compat shims. No Xcode/KDK.
- **No sudo on this host:** `scripts/install-deps-debian.sh` needs a user with
  sudo; otherwise build missing tools into a local prefix.
- **No fork yet:** the submodule points at Apple upstream until the pearOS fork
  exists. Do not commit kernel modifications directly to a detached upstream
  submodule; turn them into patches or move them to the fork.
- **QEMU on x86_64:** TCG emulation only (no KVM for arm64 guests). Fine for
  boot smoke tests, not for a usable desktop; desktop tests need an arm64 host
  or Apple Silicon.
- **GUI is the hard part:** XNU is open; AppKit/WindowServer are not. The
  project depends on the pearOS BSD open userland being portable to the Darwin
  ABI, or on building replacements.
