# Static Mach-O binding diagnostic

Run the standalone audit against one staged image using its absolute guest path:

```sh
python3 scripts/audit-macho-bindings.py --stage build/darwin/stage \
  /System/Library/CoreServices/Dock.app/Contents/MacOS/Dock
python3 -m unittest discover -s tests -p test_macho_binding_audit.py -v
```

The diagnostic reads x86-64 Mach-O chained imports (formats 1–3), classic
regular and lazy bind streams, load-command ordinals and export tries.
Two-level imports are checked against the named provider and its re-exports,
including export-trie aliases. Trie traversal follows dyld's ordered edge
matching, including empty edges used for shared terminals. Guest absolute
symlinks remain inside the stage. Self-ordinal imports in two-level images
are checked against the importing image and its re-exports.
Missing strong imports are **unresolved**; missing weak imports are
**optional**. Exit status is 1 for any unresolved import, 2 for indeterminate
results without unresolved imports, and 0 when all examined imports are
resolved or optional. Both categories are printed when they occur together.

This is not a complete load-closure or runtime verifier. Flat namespace,
other special ordinals (including weak coalescing), `@rpath`, `@executable_path`,
threaded bind opcodes, compressed chained symbol pools, malformed or unsupported
metadata, missing export metadata and re-export cycles are indeterminate.
It does not model environment-based overrides, interposition, dynamic loading,
shared caches, executable context, dylib compatibility versions, code
signatures, resolver execution, or ABI/behavioral compatibility. It checks
imports in the named image only; it does not recursively audit every provider's
own imports or check load commands that have no imports. An absent weak import
does not prove that the rest of the image can load. A zero exit status is
therefore not proof of runtime correctness. Chained import table entries are
audited even if no fixup references them, and lazy binds are audited even if
never called; consequently an unresolved report does not establish a runtime
failure on every execution. The diagnostic is intentionally not a build or CI
gate.
