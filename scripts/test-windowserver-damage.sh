#!/usr/bin/env bash
# Run the pinned compositor's pixel oracle and our KMS cursor regression.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
ws=$(mktemp -d)
trap 'rm -rf "$ws"' EXIT
git -C "$root/third_party/pearOS-WindowServer" archive HEAD | tar -x -C "$ws"
patch --silent --fuzz=0 -p0 -d "$ws/src" \
    < "$root/patches/windowserver/0005-stationary-cursor.patch"
cp "$root/src/display/tests/stationary_cursor.c" "$ws/test/"
make -C "$ws" -f Makefile -f - SKYLIGHT="$root/third_party/pearOS-SkyLight" \
    stationary_cursor test_damage <<'MAKE'
stationary_cursor: $(CORE) test/stationary_cursor.c
	$(CC) $(CFLAGS) -o $@ $^ $(LDLIBS)
MAKE
"$ws/stationary_cursor"
"$ws/test_damage" 200 1
