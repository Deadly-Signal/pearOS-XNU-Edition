# Applying upstream patches safely

The desktop frameworks and apps are pinned upstream checkouts under
`third_party/`. Project changes to those trees are carried as patches in
`patches/` and must not be hand-edited after generation.

## Recommended workflow

1. Copy the upstream source file or tree to a temporary git repository.
2. Commit the pristine upstream state as the baseline.
3. Edit the temporary copy and commit the change (one logical change per
   commit).
4. Generate the patch from Git:

   ```sh
   git diff --full-index --no-ext-diff HEAD^ HEAD > patch.diff
   # or, for a mail-style patch:
   git format-patch -1 --full-index -o /tmp/out HEAD
   ```

5. Apply the result to the pristine build mirror with Git's three-way
   applier:

   ```sh
   git apply --3way --whitespace=error-all patch.diff
   # for format-patch output:
   git am --3way /tmp/out/0001-change.patch
   ```

   `git apply --3way` uses the `index <old>..<new>` blob IDs from the patch
   to perform a real three-way merge when surrounding lines have moved. A
   conflict is reported explicitly instead of silently rejecting a hunk or
   applying it at the wrong offset. `patch --fuzz` should not be used for
   generated project patches: fuzzy matching can hide unintended edits.

6. Run `git apply --check --3way patch.diff` before committing or rebuilding.
   If a patch conflicts after an upstream update, regenerate it from the new
   pinned upstream revision rather than repairing hunk headers by hand.

## Why this replaces hand-edited unified diffs

Hand-editing a unified diff is easy to corrupt: line counts, context lines
and `+` prefixes must match exactly, and `patch --fuzz=0` fails the whole
build for a single stale hunk. Generating the diff with Git and applying it
with three-way metadata keeps the patch tied to the exact upstream blob and
makes drift unambiguous.

For build scripts that run on trees without a usable Git object database,
first materialize the mirror as a temporary Git repository, commit the
pristine upstream tree, and then use `git apply --3way`. Only fall back to
plain `patch` for third-party patches that do not carry Git index metadata.

## Rules for this repository

- Keep one concern per patch and number patches in application order.
- Do not edit a patch body by hand; edit the temporary source and regenerate.
- Keep `patches/` in sync with the build scripts that apply them.
- Pin the upstream commit for every patched checkout.
- Verify the complete patch sequence against a clean copy before rebuilding.
