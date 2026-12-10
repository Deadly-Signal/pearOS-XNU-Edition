# Objective 
A working version of pearOS x86-64 (with desktop, apps, GUI...) running on Darwin/XNU kernel

# Rules
- Temp files go out the repository
- Never hardcode user path in code (like home dir). Code must work anywhere
- Use meson build
- git commit must always use `-s` argument
- Use Edit tool, not scripted Python/`sed` commands to edit source code.
- Always use websearch when unsure
- We need to crosscompile the kernel here
- Always document important things you find in `docs/`
- Never commit with another git identity, use local repo identity.
- Setup light QEMU tests and GitHub CI.
- Fork and keep XNU version `xnu-12377` (with modifications)
- Properly use the open source licenses, dual license here with MIT (APSL 2.0 for XNU alone)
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
