#!/usr/bin/env bash
#
# Create a reproducible pearOS package from a staged filesystem tree.
#
# Usage: scripts/pkgbuild.sh NAME VERSION ARCH PAYLOAD_DIR OUTPUT_DIR

set -euo pipefail

usage() {
    echo "Usage: $0 NAME VERSION ARCH PAYLOAD_DIR OUTPUT_DIR" >&2
    exit 2
}

[ "$#" -eq 5 ] || usage
name=$1 version=$2 arch=$3 payload=$4 output=$5

# Keep metadata line-oriented and filenames unambiguous in repository indexes.
for value in "$name" "$version" "$arch"; do
    case "$value" in
        ''|*[!A-Za-z0-9.+_-]*) echo "pkgbuild: invalid metadata value: $value" >&2; exit 2 ;;
    esac
done
[ -d "$payload" ] || { echo "pkgbuild: payload directory not found: $payload" >&2; exit 1; }
command -v tar >/dev/null || { echo "pkgbuild: GNU tar is required" >&2; exit 1; }

epoch=${SOURCE_DATE_EPOCH:-0}
case "$epoch" in
    ''|*[!0-9]*) echo "pkgbuild: SOURCE_DATE_EPOCH must be a non-negative integer" >&2; exit 2 ;;
esac

mkdir -p "$output"
stage=$(mktemp -d "${TMPDIR:-/tmp}/pearos-pkgbuild.XXXXXX")
archive_tmp=
trap 'rm -rf "$stage"; rm -f "$archive_tmp"' EXIT
archive_tmp=$(mktemp "$output/.pearos-package.XXXXXX")
mkdir "$stage/root"

# Copy payload into a dedicated root/ directory so extraction has a stable,
# explicit root and package metadata cannot collide with installed paths.
cp -a "$payload"/. "$stage/root/"
cat > "$stage/+MANIFEST" <<EOF
format = pearos-pkg-v1
name = $name
version = $version
architecture = $arch
EOF

archive="$output/$name-$version-$arch.pkg.tar"
tar --format=gnu --sort=name --mtime="@$epoch" --owner=0 --group=0 --numeric-owner \
    -cf "$archive_tmp" -C "$stage" +MANIFEST root
mv "$archive_tmp" "$archive"
printf 'built %s\n' "$archive"
