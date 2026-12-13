#!/bin/sh
# diskarbitrationd for Mach-O programs, from Apple's open source (IOKit/upstream/DiskArbitration, APSL 2.0), on FreeBSD.
#   sh build.sh OUTDIR [WORK]      -> OUTDIR/diskarbitrationd
# WORK is the work directory of dyld/tools/sdk/build-dyld.sh (its header tree dyld-sdk, xnu, libdispatch, migcom); more open sources are cloned into it.
set -e
H="$(cd "$(dirname "$0")" && pwd)"; O="$(mkdir -p "${1:-$H/out}" && cd "${1:-$H/out}" && pwd)"; W="${2:-/root/oss}"
IOKIT="${IOKIT:-$H/../../../IOKit}"; U="$IOKIT/upstream"; SYSCONF="${SYSCONF:-$IOKIT/../SystemConfiguration}"; SRC="$U/DiskArbitration/diskarbitrationd"
CLANG="${CLANG:-/usr/local/llvm21/bin/clang}"; RES="${RES:-/usr/local/llvm21/lib/clang/21}"; LD64="${LD64:-/usr/local/llvm21/bin/ld64.lld}"
MIG="$W/build/mig/migcom"; SDK="$W/dyld-sdk/usr/include"
for f in "$SRC/DAMain.c" "$MIG" "$SDK/mach/mach.h"; do [ -e "$f" ] || { echo "missing: $f" >&2; exit 1; }; done
for p in IOStorageFamily Libnotify launchd; do [ -d "$W/$p" ] || git clone -q --depth 1 "https://github.com/apple-oss-distributions/$p" "$W/$p"; done

# the header tree: what the SDK of a Mac would give, gathered from the open sources
F="$O/hdr"; rm -rf "$F"; mkdir -p "$F/IOKit/storage" "$F/DiskArbitration" "$F/SystemConfiguration" "$F/dispatch" "$F/os" "$F/mach" "$F/device" "$F/servers"
cp -R "$W/xnu/iokit/IOKit/." "$F/IOKit/"; cp "$U"/IOKitUser/*.h "$F/IOKit/"
for d in pwr_mgt kext hid; do mkdir -p "$F/IOKit/$d"; cp "$U/IOKitUser/$d.subproj"/*.h "$F/IOKit/$d/"; done
cp "$W"/IOStorageFamily/*.h "$F/IOKit/storage/"
cp "$U"/DiskArbitration/DiskArbitration/*.h "$F/DiskArbitration/"
sed -i "" "s/^#define DA_FSKIT/#undef DA_FSKIT/" "$F/DiskArbitration/DiskArbitrationPrivate.h"	# FSKit is closed and absent: the daemon keeps its own paths without it
cp "$SYSCONF"/upstream/configd/SystemConfiguration.fproj/*.h "$F/SystemConfiguration/"
cp "$W"/libdispatch/private/*.h "$F/dispatch/"; cp "$W"/xnu/libkern/os/*.h "$F/os/"; cp "$W"/libplatform/private/os/*.h "$F/os/" 2>/dev/null || true; cp "$W"/libdispatch/os/*.h "$F/os/"; cp -R "$H/compat/os/." "$F/os/"
cp -Rn "$W"/xnu/libsyscall/mach/mach/. "$F/mach/" 2>/dev/null || true; cp "$W"/xnu/osfmk/device/*.h "$F/device/"
cp "$W"/launchd/liblaunch/bootstrap.h "$F/servers/"; cp "$W"/Libnotify/notify.h "$W"/Libnotify/notify_keys.h "$W"/xnu/libsyscall/wrappers/libproc/libproc.h "$F/"
# the xnu headers, not the shorter ones of the dyld tree
mkdir -p "$F/sys"; cp "$W"/xnu/bsd/sys/spawn.h "$F/sys/"; cp "$W"/xnu/osfmk/mach/notify.h "$F/mach/"
cp -R "$H/compat/." "$F/"

# the MIG server of DAServer.defs (the protocol DiskArbitration.framework speaks)
"$CLANG" --target=x86_64-apple-macos12.0 -E -x c -P -D__MIGCOM__ -DKERNEL_USER=1 -DMACH_KERNEL_PRIVATE=0 -nostdinc -isystem "$F" -isystem "$SDK" -I"$W/xnu/osfmk" "$SRC/DAServer.defs" > "$O/DAServer.pp"
"$MIG" -sheader "$F/DAServerServer.h" -server "$O/DAServerServer.c" -user /dev/null -header /dev/null < "$O/DAServer.pp"

CF="--target=x86_64-apple-macos12.0 -nostdinc -include $F/prelude.h -isystem $F -isystem $SDK -isystem $RES/include -I$SRC -I$U/DiskArbitration/DiskArbitration -D__DISKARBITRATIOND__ -DXNU_PLATFORM_MacOSX -fblocks -fcommon -O1 -fno-stack-protector -Wno-everything"
rm -f "$O"/*.o; bad=0
for c in "$SRC"/*.c "$O/DAServerServer.c" "$H"/src/*.c; do
	[ -f "$c" ] || continue
	n="$(basename "$(dirname "$c")")-$(basename "$c" .c)"
	"$CLANG" $CF -x c -c "$c" -o "$O/$n.o" 2>"$O/$n.log" || { bad=$((bad+1)); echo "FAILED ${c##*/}: $(grep -m1 'error:' "$O/$n.log" | sed 's|.*error: ||')"; }
done
for m in DASupport; do
	"$CLANG" $CF -x objective-c -fobjc-arc -c "$SRC/$m.m" -o "$O/$m.o" 2>"$O/$m.log" || { bad=$((bad+1)); echo "FAILED $m.m: $(grep -m1 'error:' "$O/$m.log" | sed 's|.*error: ||')"; }
done
echo "failed: $bad"
[ "$bad" = 0 ] || exit 1

# link: the Mac libraries come from the shared cache at run time; a text stub per library gives the load command, the symbols are looked up flat
tbd() { printf -- "--- !tapi-tbd\ntbd-version: 4\ntargets: [ x86_64-macos ]\ninstall-name: '%s'\nexports:\n  - targets: [ x86_64-macos ]\n    symbols: [ %s ]\n...\n" "$2" "$3" > "$O/$1.tbd"; LIBS="$LIBS $O/$1.tbd"; }
LIBS=""
tbd libSystem /usr/lib/libSystem.B.dylib dyld_stub_binder
tbd libobjc /usr/lib/libobjc.A.dylib _objc_msgSend
for f in CoreFoundation:A Foundation:C IOKit:A SystemConfiguration:A Security:A; do n=${f%:*}; tbd $n "/System/Library/Frameworks/$n.framework/Versions/${f#*:}/$n" _wsbsd_none_$n; done
"$LD64" -arch x86_64 -platform_version macos 12.0 12.0 -e _main -undefined dynamic_lookup -o "$O/diskarbitrationd" "$O"/*.o $LIBS
echo "built $O/diskarbitrationd"

# dacheck: a client of the Mac's DiskArbitration.framework
"$CLANG" $(echo "$CF" | sed "s/-D__DISKARBITRATIOND__//") -x c -c "$H/dacheck.c" -o "$O/dacheck.o.check"
tbd DiskArbitration /System/Library/Frameworks/DiskArbitration.framework/Versions/A/DiskArbitration _wsbsd_none_DiskArbitration
"$LD64" -arch x86_64 -platform_version macos 12.0 12.0 -e _main -undefined dynamic_lookup -o "$O/dacheck" "$O/dacheck.o.check" "$O/libSystem.tbd" "$O/CoreFoundation.tbd" "$O/DiskArbitration.tbd"
echo "built $O/dacheck"

# symcheck: which names of the daemon no library on the machine exports
"$CLANG" $(echo "$CF" | sed "s/-D__DISKARBITRATIOND__//") -x c -c "$H/symcheck.c" -o "$O/symcheck.o.check"
"$LD64" -arch x86_64 -platform_version macos 12.0 12.0 -e _main -undefined dynamic_lookup -o "$O/symcheck" "$O/symcheck.o.check" $LIBS
"${NM:-/usr/local/llvm21/bin/llvm-nm}" -u --format=just-symbols "$O/diskarbitrationd" > "$O/undefined.txt"
echo "built $O/symcheck ($(grep -c . "$O/undefined.txt") names to check)"
