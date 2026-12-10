# Contributing

## Ground rules

- **Sign off every commit:** `git commit -s`. CI will enforce DCO eventually.
  Never add a sign-off for someone else.
- **Keep the license boundary:** original code is MIT; `xnu/` and
  `patches/xnu/` are APSL 2.0. See [docs/LICENSING.md](docs/LICENSING.md).
- **No Apple binaries** (frameworks, fonts, system disks, SDK/KDK files) in the
  repository or releases.
- **Use the tools the project uses:** Meson + Ninja for userspace; XNU's own
  makefiles for the kernel; QEMU for boot tests.
- **Never hardcode a user's home directory** in code or scripts. Resolve paths
  relative to the repository or accept an environment override.
- Temp files and build output stay outside the source tree (or in git-ignored
  directories such as `build/`, `.cache/`, `.toolchain/`).

## Development

```sh
./scripts/check-host.sh
meson setup build --werror
meson compile -C build
meson test -C build --print-errorlogs
```

QEMU smoke test:

```sh
meson setup build-qemu tests/qemu
meson compile -C build-qemu
meson test -C build-qemu --print-errorlogs
```

Kernel work is described in
[docs/KERNEL-BUILD-LINUX.md](docs/KERNEL-BUILD-LINUX.md). Read the licensing
and architecture notes before touching the kernel.

## Commit style

- One logical change per commit.
- Imperative subject line, at most ~72 characters.
- Explain *why* in the body when the change is not obvious.
- Reference the TODO phase when relevant (e.g. `Phase 1: bootstrap MIG`).
- Always `-s`.

## Pull requests

- Describe what was tested and how (commands, QEMU output, logs).
- Keep kernel and userspace changes in separate commits where practical.
- Do not include generated files, downloaded toolchains or Apple SDK content.
- Update [todo.md](todo.md) when an item is genuinely complete.
