# Objective 
A working version of pearOS x86-64 (with desktop, apps, GUI...) running on Darwin/XNU kernel

# Rules
- Temp files go out the repository
- Never hardcode user path in code (like home dir) nor `/tmp/opencode`. Code must work anywhere.
- Use meson build (and cargo for rust subprojects).
- There are no time constraints
- README should be short and concise
- Preserve kexts, kernel source, 3rd party files, patch fixes tracked
- Always keep `docs/` updated.
- Never include/commit or push this host-specific environment details, internal caveats, current machine limitations, credentials, local paths, or operational notes to this repo.
- Always redirect logs to a log file in `/tmp` for long running commands.
- git commit must always use `-s` argument
- Always update build setup step by step in `docs` with good details.
- Use Edit tool, not scripted Python/`sed` commands to edit source code.
- Its good to also have automated build scripts (auto download, setup, etc)
- Always use websearch when unsure
- We need to crosscompile the kernel here
- Always document important things you find in `docs/`
- Never commit with another git identity, use local repo identity.
- Setup light QEMU tests and GitHub CI.
- Fork and keep XNU version `xnu-12377` (with modifications)
- Properly use the open source licenses, dual license here with MIT (APSL 2.0 for XNU alone)
- Prefer .iso.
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
- Research sources: https://github.com/pearOS-bsd
