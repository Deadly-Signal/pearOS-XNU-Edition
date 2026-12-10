# XNU patches

This directory is for kernel changes that are not yet committed to the pearOS
XNU fork.

## Current state

Five Linux portability patches apply in series to the pristine
`xnu-12377.121.6` tag. They were imported from
[`Allenwdk/xnu-linux-toolchain`](https://github.com/Allenwdk/xnu-linux-toolchain)
at commit `961412e84745aa1a4c9a8183b583cbb6c7c95ba5` and verified on 2026-12-11.

| File | Upstream name | Change |
| --- | --- | --- |
| `0001-linux-host-tools.patch` | `linux-host-tools.patch` | Finds `XCRUN`, `PAX`, `PLUTIL` and `HOST_CODESIGN` through `PATH`; adds host-compat flags; runs `doconf` with the host `tcsh`; drops hard-coded `/usr/sbin/sysctl`. **Rebased** for the new `doconf` argument list. |
| `0002-portable-kalloc-type-builtins.patch` | `portable-kalloc-type-builtins.patch` | Replaces Apple-clang-only `__builtin_xnu_type_*` with a conservative fallback. |
| `0003-llvm-clang-arm64-crypto-asm.patch` | `llvm-clang-arm64-crypto-asm.patch` | Selects `qN` or `vN.4s` assembler syntax by parser capability. |
| `0004-iig-method-forwarders.patch` | `iig-method-forwarders.patch` | Hand-written forwarders for methods the Python `iig` does not generate. |
| `0005-linux-link-shims.patch` | `linux-link-shims.patch` | PGO hooks, `__cxa_atexit`, and old VM test API names. **Rebased** for the new `osfmk/conf/files` VM source list. |

The two rebases are context-only changes: `conf/Makefile` gained
`$(PLATFORM_FOR_CONFIG)` and `$(DOCONF_*)` arguments, and `osfmk/conf/files`
gained `vm_upl.c` and the `vm_sanitize*` sources. The design of each patch is
unchanged.

## Long-term workflow

1. Create/fork `apple-oss-distributions/xnu` under the pearOS organisation.
2. Create a `pearos` branch from tag `xnu-12377.121.6`.
3. Commit kernel modifications there, one logical change per commit, each
   signed off (`git commit -s`).
4. Point the `xnu` submodule at the fork and pin the branch commit.
5. Keep this directory only for patches that are not yet upstreamed to the
   fork, or for experiments.

## Patch rules

- One concern per patch; do not mix formatting and behaviour.
- Include the upstream context and a short rationale.
- Keep Apple copyright/license headers. Patches to XNU are **APSL 2.0**.
- Name patches `NNNN-short-description.patch` (ordered).
- Test the whole series with `git apply` against the pinned tag before
  committing a patch.
- Record the source commit of any imported third-party patch.
- Never add Apple SDK/KDK files or Apple binaries.

## Applying

From the repository root, against a clean `xnu/`:

```sh
for p in patches/xnu/*.patch; do
    git -C xnu apply "$(pwd)/$p" || break
done
```

`git -C` changes the working directory for the patch lookup, so pass an
absolute path (or `cd xnu` first). To undo in a scratch tree:

```sh
git -C xnu checkout -- .
git -C xnu clean -fdq
```

Do not run that if you have uncommitted kernel work you care about.
