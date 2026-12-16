# Objective 
A working version of pearOS x86-64 (with desktop, apps, GUI...) running on Darwin/XNU kernel

# Rules
- Read `README.md`
- **You must think/reason concisely; Never burn your time on long, unnecessary chains of reasoning blocks, just act.**
- Temp files go out the repository.
- Never hardcode user path in code (like home dir) nor `/tmp/opencode`. Code must work anywhere.
- Never guess at bugs, always reproduce whenever possible.
- Always push directly to the default branch.
- Use meson build (and cargo for rust subprojects).
- All risky implementations are accepted.
- GitHub CLI is available.
- There are no time constraints.
- When debugging issues, your logs must be as detailed and helpful as possible.
- **Always aim for the best long-term fix; You should never implement quick hacks/workarounds; this is very important for the final pearOS**
- Always add helpful comments in the code.
- You may not need very long command timeouts, use mark detection whenever possible.
- Always be systematic.
- Note: every CI ISO build/test costs a ~30-40min run. If it fails and requires further debugging, consider a temporary use of https://github.com/owenthereal/action-upterm.
- Check things out and at least attempt a quick test before concluding that a given task will take a long time or is too large.
- Always keep `patches/` up-to-date.
- Do not create multiple unnecessary/irrelevant docs.
- README should be short and concise.
- Always commit both `xnu` (xnu must be pushed first) and this local repo and keep them in sync.
- Prefer early return for failure/success on test scripts whenever possible.
- Preserve kexts, kernel source, 3rd party files, patch fixes tracked.
- Always keep `docs/`, GitHub Workflows and `todo.md` updated. Read `todo.md` in full and update any stale info.
- Everything that needs a real hardware to test should be moved to Deferred section in `todo.md`.
- Only document what is actually relevant for us.
- Use subagents (max 5) when needed for audit/implementations (general subagent). Using different worktrees is recommended if subagents are touching the same file.
- Never include/commit or push this host-specific environment details, internal caveats, current machine limitations, credentials, local paths, or operational notes to this repo.
- Always redirect logs to a log file in `/tmp` for long running commands.
- `/var/tmp` and any other temp files should be cleaned up when done.
- Always prefer things to be auto-growable over fixed values whenever possible.
- Prefer `rg` tool over `grep`; only use `grep` if the environment lacks `rg`.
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
- **You MUST use Edit tool call/function; Do NOT use scripted Python/`sed` shell commands to edit source code. Scripted edits may break the code!**
- Its good to also have automated build scripts (auto download, setup, etc).
- Always use websearch when unsure or to look up a solution for a problem you are facing.
- We need to crosscompile the kernel here.
- Always document important things you find in `docs/`.
- Never commit with another git identity, use local repo identity.
- Never commit closed source Apple's binaries/KDK/Sdk files.
- Setup light QEMU tests and GitHub CI.
- Fork and keep XNU version `xnu-12377` (with modifications).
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
- Research sources: https://github.com/pearOS-bsd and https://pearos-bsd.github.io/codemap/ (these have everything we'll need, so always peek pearOS-bsd), https://github.com/PureDarwin/PureDarwin
At any time, you may take a look at the repositories at https://github.com/pearOS-bsd, as there is already a substantial infrastructure there—developed or rebuilt for the BSD version—which could be useful to us and make our work easier.
You are able to inspect all of their repos with: https://api.github.com/orgs/pearOS-bsd/repos
