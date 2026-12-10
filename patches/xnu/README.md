# XNU patches

This directory is for kernel changes that are not yet committed to the pearOS
XNU fork.

## Current state

No patches are applied yet. The submodule is a clean checkout of
`xnu-12377.121.6`. Phase 1 imports the Linux portability patches from the
pinned `xnu-linux-toolchain` checkout (see
[../../docs/KERNEL-TOOLCHAIN.md](../../docs/KERNEL-TOOLCHAIN.md)).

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
- Test `git apply --check` against the pinned tag before committing.
- Record the source commit of any imported third-party patch.
- Never add Apple SDK/KDK files or Apple binaries.

## Applying

```sh
for p in patches/xnu/*.patch; do
    git -C xnu apply --check "$p" && git -C xnu apply "$p"
done
```

To undo in a scratch tree:

```sh
git -C xnu checkout -- .
```

Do not run that if you have uncommitted kernel work you care about.
