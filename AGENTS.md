# Objective 
A working version of pearOS x86-64 (with desktop, apps, GUI...) running on Darwin/XNU kernel

# Rules
- Read `README.md`
- Temp files go out the repository.
- Never hardcode user path in code (like home dir) nor `/tmp/opencode`. Code must work anywhere, generalize them all.
- Never guess at bugs, always reproduce whenever possible.
- Always push directly to the default branch.
- Keep your responses concise by default.
- Use meson build (and cargo for rust subprojects).
- Fix rust warnings when possible.
- Include the `SPDX-License-Identifier: MIT` to our own code.
- Don't track user reports to `todo.md` unless explicitly asked to.
- All risky implementations are accepted.
- All QEMU-related tests should be off by default and instead use a variable(s)/preprocessor(s) to toggle them on.
- All QEMU-related tests should use the .iso from now on.
- Instead of creating more tests, use your QEMU MCP to interact with the VM directly if available.
- **QEMU MCP boot recipe** (pearOS desktop ISO):
  - Copy the OVMF vars template to a fresh temp file first (e.g. `cp /usr/share/OVMF/OVMF_VARS_4M.fd "$TMPDIR/pearos-ovmf-vars.fd"`), then call `qemu_boot` with `name`, `iso="build/pearos-appearance-live.iso"`, `memory_mb=2048`, `smp=2`, `machine="q35"`, `cpu="Haswell"`, and `extra_args="-drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd -drive if=pflash,format=raw,unit=1,file=$TMPDIR/pearos-ovmf-vars.fd -device virtio-gpu-pci,disable-legacy=on -device virtio-tablet-pci -vga none"`. Do not add `-accel kvm` unconditionally.
  - Wait for `WindowServer` on the serial log, then `qemu_wait_screen`; Dock icons load asynchronously under emulation, so allow extra time and keep a `qemu_qmp` `screendump` PPM of each desktop attempt under `$TMPDIR` (e.g /tmp/opencode).
- Avoid hardcoding anything that is meant to change later; it also applies to the OS desktop shell (it should never own other apps in the same binary for instance); **You should use upstream pearOS-bsd implementations instead of inventing custom ones whenever possible.**
- GitHub CLI is available.
- There are no time constraints.
- **Add and turn on by default auto VM screenshot to any QEMU script tests when testing the desktop shell.**
- When debugging issues, your logs must be as detailed and helpful as possible, convering all parts of the code.
- **Always aim for the best long-term fix; You should never implement quick hacks/workarounds; this is very important for the final pearOS**
- Always add helpful comments in the code.
- You may not need very long command timeouts (e.g >90 seconds), use mark detection whenever possible.
- Always be systematic.
- Note: every CI ISO build/test costs a ~30-40min run. If it fails and requires further debugging, consider a temporary use of https://github.com/owenthereal/action-upterm.
- Check things out and at least attempt a quick test before concluding that a given task will take a long time or is too large.
- Always keep `patches/` up-to-date.
- Do not create multiple unnecessary/irrelevant docs.
- **Important: You should prefer copying and editing the source file directly into a temp directory, and then create a patch file out of the edited file.** Also explicitly tell this to all subagents when they need to modify files. Generate patches from Git (`git diff --full-index` or `git format-patch`) and apply them with `git apply --3way` / `git am --3way`; do not hand-edit hunk headers or rely on `patch --fuzz`. See `docs/PATCHING.md`.
- README should be short and concise. Keep all other docs concise.
- Always commit both `xnu` (xnu must be pushed first) and this local repo and keep them in sync.
- Prefer early return for failure/success on test scripts whenever possible.
- Preserve kexts, kernel source, 3rd party files, patch fixes tracked.
- Always keep `docs/`, GitHub Workflows and `todo.md` updated. Read `todo.md` in full and update any stale info.
- Keep all `BUGLIST.md` concise and updated. Fix anything stale on it from start to finish.
- ISO Build CI should always be updated.
- Everything that needs a real hardware to test should be moved to Deferred section in `todo.md`.
- Only document what is actually relevant for us.
- Use subagents (max 5) when needed for audit/implementations (general subagent). Using different worktrees is recommended if subagents are touching the same file.
- Never include/commit or push this host-specific environment details, internal caveats, current machine limitations, credentials, local paths, or operational notes to this repo.
- Use the single machine-wide Nix store at `/nix/store`; do not create project-local Nix stores or duplicate Nix caches. Migrate or rebuild active dependencies into the canonical store before deleting duplicate store data.
- Always redirect logs to a log file in `/tmp` for long running commands.
- All stale, old or unused temp files should be cleaned up from `/var/tmp`, `/tmp/opencode`, `/tmp` and `~/.cache/opencode`.
- **Disk cleanup**: keep the root filesystem below ~90% full and reclaim space before starting a large build. Only delete regenerable artifacts listed below; never delete sources, tracked files, `patches/`, `third_party/` checkouts, `xnu/`, licenses or docs.
  - **Nix**: use only the machine-wide `/nix/store`; never create project-local stores (e.g. `.nix-portable`, or repo-local `--store` directories) and migrate active dependencies to the canonical store first. Reclaim dead paths with `nix-collect-garbage -d`; never `rm` store paths by hand and keep `flake.lock` so live dependencies stay reproducible.
  - **Rust/cargo**: remove `target/` per crate with `cargo clean --manifest-path <crate>/Cargo.toml` (e.g. `src/pearboot`, `third_party/rust-acpi`); keep `Cargo.lock`. Prune `~/.rustup/downloads`, and uninstall unused toolchains with `rustup toolchain uninstall` only after checking `rust-toolchain*` files and CI pins (the kernel and bootloader use nightly).
  - **Meson/ninja**: `build/` and `build-qemu/` are regenerable outputs; remove stale copies or reconfigure with `meson setup --wipe`. Keep `meson.build`, `meson.options`, and subproject sources.
  - **QEMU/ISO tests**: generated `.iso`/`.img` files, disk overlays, screenshots, and serial logs under `build/` and temp dirs are disposable; clean them after the run unless they are attached to a report.
  - **Python**: delete `__pycache__/`, `.pytest_cache/` and other interpreter caches; recreate `.venv` from the documented setup instead of deleting an environment that cannot be rebuilt.
  - **Git**: run `git gc --prune=now` (including submodules) when loose objects accumulate; never delete `.git/`, submodule gitdirs, or tracked content as "cleanup".
  - **Logs/temp**: keep long build logs in `/tmp` only while the task is active; remove stale ones and other regenerable temp files when done, as required above.
- Always prefer things to be auto-growable over fixed values whenever possible.
- Prefer `rg` tool over `grep`; only use `grep` if the environment lacks `rg`.
- Prefer `fdfind` tool over `find`; only use `find` if the environment lacks `fdfind`. You can see its usage with `fdfind --help`.
- Default filesystem: `ext4`.
- Most things (e.g, drivers) might need to be ported from FreeBSD, such as Intel's `i915kms` and AMD's `amdgpu` graphics stack drivers.
- git commit must always use `-s` argument. Git commit style:
```
<type>(<optional scope>): <description>

<body>

<footer(s)>
```
- Always update build setup step by step in `docs` with good details.
- Always quick review git diff before commiting.
- **You MUST use Edit tool call/function; You must NEVER use scripted Python/`sed` shell commands to edit source code. Scripted edits may break the code!**
- Its good to also have automated build scripts (auto download, setup, etc).
- Always use websearch when unsure or to look up a solution for a problem you are facing.
- We need to crosscompile the kernel here.
- Always default your subagents to `GPT-6 Luna` model; Use another model only if it's unavailable. `GPT-6 Luna` require very detailed instructions.
- Always document important things you find in `docs/`.
- Never commit with another git identity, use local repo identity.
- Never commit closed source Apple's binaries/KDK/Sdk files.
- Setup light QEMU tests and GitHub CI.
- Fork and keep XNU version `xnu-12377` (with modifications).
- **Mandatory, must always check: keep an up-to-date NOTICE file containing all external open source projects/code we use here, along with a copy of their respective licenses.**
- Properly use the open source licenses, dual license here with MIT (APSL 2.0 for XNU alone).
- Prefer .iso/.img format.
- Always prefer Rust first for implementations, C/C++ as a fallback when Rust is not possible.
- Extra careful usage of `unsafe` blocks when using Rust.
- Use proper directory layout:
```
xnu/ <- the modified xnu kernel source
src/ <- our own code here for userspace apps...
docs/ <- documentation and TODO.md phases
README.md
LICENSE
...
```
- Research sources: https://github.com/pearOS-bsd, https://github.com/PureDarwin/PureDarwin.
At any time, you may take a look at the repositories at https://github.com/pearOS-bsd, as there is already a substantial infrastructure there—developed or rebuilt for the BSD version—which could be useful to us and make our work easier.
You are able to inspect all of their repos with: https://api.github.com/orgs/pearOS-bsd/repos
- pearOS-bsd key repositories:
1. [darwinator](https://github.com/pearOS-bsd/darwinator) — runs Mach-O apps on FreeBSD.
2. [dyld](https://github.com/pearOS-bsd/dyld) — loads those apps and their frameworks.
3. [d](https://github.com/pearOS-bsd/d) — session daemons and background services.
4. [IOKit](https://github.com/pearOS-bsd/IOKit) — hardware registry and input support.
5. [WindowServer](https://github.com/pearOS-bsd/WindowServer) — window management, input, IPC, and compositing.
6. [SkyLight](https://github.com/pearOS-bsd/SkyLight) — the window server protocol and client API.
7. [QuartzCore](https://github.com/pearOS-bsd/QuartzCore) — Core Animation compatibility.
8. [CoreUI](https://github.com/pearOS-bsd/CoreUI) — UI assets, symbols, and appearance catalogs.
9. [SDK](https://github.com/pearOS-bsd/SDK) — compatibility frameworks and headers.
10. [AppKit](https://github.com/pearOS-bsd/AppKit) — app UI and its backend for the window server.
11. [open](https://github.com/pearOS-bsd/open) — launches Mac apps and prepares them to use pearOS frameworks.
12. [LaunchServices](https://github.com/pearOS-bsd/LaunchServices) — app registration, icons, file types, and desktop pictures.
13. [apps](https://github.com/pearOS-bsd/apps) — Dock, Finder, menu bar, login window, and other desktop apps.
14. [iso](https://github.com/pearOS-bsd/iso) — assembles the components into a bootable image.
- Most of pearOS-bsd repositories listed above are constantly getting new commits updates (multiple commits per day). You should always update them in `third_party/`, but you must review what upstream changed first so you can do a safer update.
