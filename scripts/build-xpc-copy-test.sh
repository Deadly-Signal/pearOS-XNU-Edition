#!/usr/bin/env bash
# Cross-build the guest XPC regression against the patched libSystem provider.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${XPC_TEST_OUT:-"$ROOT/build/xpc-test"}
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)
NM=${NM:-llvm-nm}
PD_LIBSYSTEM=$("$ROOT/scripts/build-puredarwin-patched-libsystem.sh" | tail -1)
mkdir -p "$OUT"
"$CC" --target=x86_64-apple-macosx12.0 -ffreestanding -fno-builtin \
    -Wall -Wextra -Werror -c "$ROOT/tests/xpc/copy.c" -o "$OUT/copy.o"
"$LD" -arch x86_64 -platform_version macos 12.0 12.0 \
    -syslibroot "$PD_LIBSYSTEM" -e _main \
    -o "$OUT/xpc-copy-test" "$OUT/copy.o" "$PD_LIBSYSTEM/usr/lib/libSystem.B.dylib"
"$NM" -m -u "$OUT/xpc-copy-test" | rg -q '_xpc_copy \(from libSystem\)$'
echo "Built $OUT/xpc-copy-test; run it in a guest using the same patched libSystem."
