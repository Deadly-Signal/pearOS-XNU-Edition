#!/bin/sh
# sh build.sh OUTDIR -> OUTDIR/runningboardd (Mach-O x86_64, built on FreeBSD with clang + ld64.lld; libSystem of the Mac at run time)
set -e
H="$(cd "$(dirname "$0")" && pwd)"; O="${1:-$H/out}"; mkdir -p "$O"
cc --target=x86_64-apple-macosx12.0 -fblocks -O1 -ffreestanding -fno-builtin -fno-stack-protector -c "$H/runningboardd.c" -o "$O/runningboardd.o"
/usr/local/llvm21/bin/ld64.lld -arch x86_64 -platform_version macos 12.0 12.0 -e _main -o "$O/runningboardd" "$O/runningboardd.o" -L"$H" -lSystem
