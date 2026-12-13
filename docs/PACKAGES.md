# pearOS packages

The initial package format is a plain GNU tar archive named
`NAME-VERSION-ARCH.pkg.tar`. It contains:

- `+MANIFEST`: UTF-8, line-oriented metadata (`format`, `name`, `version`,
  `architecture`), with format version `pearos-pkg-v1`;
- `root/`: the filesystem tree to merge into `/` during installation.

Archives are uncompressed for simple streaming and inspection. GNU tar sorts
entries, fixes ownership to root, and uses `SOURCE_DATE_EPOCH` (default `0`) so
identical payloads produce identical archives. A repository is a directory of
packages plus a generated `Packages` TSV index containing name, version,
architecture, filename, byte size and SHA-256. The archive hash protects
downloads; it is not a package signature.

Only packages built from redistributable sources may be published. In
particular, packages, indexes and release artifacts must not contain Apple
binaries. A user-supplied macOS disk or locally extracted files may be used for
private experiments, but stay outside the repository and published package
repositories; see [LICENSING.md](LICENSING.md).

Build and index a package on the host:

```sh
scripts/pkgbuild.sh hello 1.0 x86_64 path/to/staged-root build/repo
scripts/pkg-repo-index.sh build/repo
```

The package tree is expected to contain its final absolute paths beneath the
payload directory (`usr/bin/hello` becomes `root/usr/bin/hello`). Package
installation, dependency solving, signing and repository trust policy are not
implemented yet; do not treat an unsigned `Packages` index as trusted.

Run the format smoke test with:

```sh
scripts/test-package-tools.sh
```
