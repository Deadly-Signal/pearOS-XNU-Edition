#!/usr/bin/env bash
#
# Exercise package creation, reproducibility and repository indexing.

set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/pearos-package-test.XXXXXX")
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/payload/usr/bin" "$work/repo"
printf '#!/bin/sh\necho hello\n' > "$work/payload/usr/bin/hello"
chmod 0755 "$work/payload/usr/bin/hello"
ln -s hello "$work/payload/usr/bin/hello-link"

SOURCE_DATE_EPOCH=123456789 "$ROOT/scripts/pkgbuild.sh" hello 1.0 x86_64 "$work/payload" "$work/repo" >/dev/null
cp "$work/repo/hello-1.0-x86_64.pkg.tar" "$work/first.pkg.tar"
SOURCE_DATE_EPOCH=123456789 "$ROOT/scripts/pkgbuild.sh" hello 1.0 x86_64 "$work/payload" "$work/repo" >/dev/null
cmp "$work/first.pkg.tar" "$work/repo/hello-1.0-x86_64.pkg.tar"
"$ROOT/scripts/pkg-repo-index.sh" "$work/repo" >/dev/null
awk -F '\t' '$1 == "hello" && $2 == "1.0" && $3 == "x86_64" && $4 == "hello-1.0-x86_64.pkg.tar" { found=1 } END { exit !found }' \
    "$work/repo/Packages"
tar -tf "$work/repo/hello-1.0-x86_64.pkg.tar" | grep -q '^root/usr/bin/hello$'
tar -xOf "$work/repo/hello-1.0-x86_64.pkg.tar" +MANIFEST | grep -q '^format = pearos-pkg-v1$'
tar -tvf "$work/repo/hello-1.0-x86_64.pkg.tar" | grep -q 'root/usr/bin/hello-link -> hello$'
expected_hash=$(sha256sum "$work/repo/hello-1.0-x86_64.pkg.tar"); expected_hash=${expected_hash%% *}
awk -F '\t' -v hash="$expected_hash" '$1 == "hello" && $6 == hash { found=1 } END { exit !found }' \
    "$work/repo/Packages"
if "$ROOT/scripts/pkgbuild.sh" '../escape' 1.0 x86_64 "$work/payload" "$work/repo" >/dev/null 2>&1; then
    echo "FAIL: invalid package name was accepted" >&2
    exit 1
fi
echo "PASS: package contents, reproducible archive and repository index"
