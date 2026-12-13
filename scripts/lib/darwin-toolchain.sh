# Shared host toolchain for building x86_64 Mach-O programs of the pearOS
# userland (clang + ld64.lld + the libSystem .tbd stubs in third_party/pearOS-d).
#
# This is sourced by scripts/build-launchd.sh and
# scripts/build-pearos-daemons.sh.  It sets no variables of its own: the caller
# picks the compiler and the linker and passes them to the build.

# clang that can target x86_64-apple-macosx (any host clang does; no SDK is
# needed because the .tbd stubs declare the symbols).
find_darwin_cc() {
    if [ -n "${DARWIN_CC:-}" ]; then echo "$DARWIN_CC"; return 0; fi
    if command -v clang >/dev/null 2>&1; then command -v clang; return 0; fi
    local p
    p=$(find /usr/lib/llvm-*/bin/clang /usr/local/llvm*/bin/clang 2>/dev/null | sort -V | tail -1)
    [ -n "$p" ] && { echo "$p"; return 0; }
    return 1
}

# ld64.lld ships with LLVM; prefer an explicit override, then whatever is on
# the host, then the versioned Debian path.
find_darwin_ld64() {
    if [ -n "${LD64_LLD:-}" ]; then echo "$LD64_LLD"; return 0; fi
    if command -v ld64.lld >/dev/null 2>&1; then command -v ld64.lld; return 0; fi
    local p
    p=$(find /usr/lib/llvm-*/bin/ld64.lld /usr/local/llvm*/bin/ld64.lld 2>/dev/null | sort -V | tail -1)
    [ -n "$p" ] && { echo "$p"; return 0; }
    return 1
}
