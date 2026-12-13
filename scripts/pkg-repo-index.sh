#!/usr/bin/env bash
#
# Generate a deterministic Packages index for pearOS .pkg.tar archives.
#
# Usage: scripts/pkg-repo-index.sh REPOSITORY_DIR

set -euo pipefail
[ "$#" -eq 1 ] || { echo "Usage: $0 REPOSITORY_DIR" >&2; exit 2; }
repo=$1
[ -d "$repo" ] || { echo "pkg-repo-index: directory not found: $repo" >&2; exit 1; }
command -v sha256sum >/dev/null || { echo "pkg-repo-index: sha256sum is required" >&2; exit 1; }

index="$repo/Packages"
tmp=$(mktemp "$repo/.Packages.XXXXXX")
trap 'rm -f "$tmp"' EXIT

printf '# pearOS package index v1\n# name\\tversion\\tarchitecture\\tfilename\\tsize\\tsha256\n' > "$tmp"
while IFS= read -r -d '' archive; do
    manifest=$(tar -xOf "$archive" +MANIFEST) || {
        echo "pkg-repo-index: missing or unreadable +MANIFEST: $archive" >&2
        exit 1
    }
    field() {
        awk -F ' = ' -v key="$1" '$1 == key { print substr($0, length(key) + 4); found=1; exit }
            END { if (!found) exit 1 }' <<< "$manifest"
    }
    format=$(field format) && name=$(field name) && version=$(field version) &&
        arch=$(field architecture) || {
            echo "pkg-repo-index: malformed manifest: $archive" >&2
            exit 1
        }
    [ "$format" = pearos-pkg-v1 ] || {
        echo "pkg-repo-index: unsupported package format in $archive" >&2
        exit 1
    }
    for value in "$name" "$version" "$arch"; do
        case "$value" in
            ''|*[!A-Za-z0-9.+_-]*)
                echo "pkg-repo-index: unsafe metadata value in $archive" >&2
                exit 1
                ;;
        esac
    done
    filename=${archive##*/}
    [ "$filename" = "$name-$version-$arch.pkg.tar" ] || {
        echo "pkg-repo-index: filename does not match package metadata: $filename" >&2
        exit 1
    }
    size=$(stat -c %s "$archive")
    digest=$(sha256sum "$archive"); digest=${digest%% *}
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$version" "$arch" "$filename" "$size" "$digest" >> "$tmp"
done < <(find "$repo" -maxdepth 1 -type f -name '*.pkg.tar' -print0 | sort -z)

mv "$tmp" "$index"
trap - EXIT
printf 'indexed packages in %s\n' "$index"
