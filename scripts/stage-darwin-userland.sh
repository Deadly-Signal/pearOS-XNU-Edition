#!/usr/bin/env bash
#
# Install a real Darwin userland into the pearOS root image.
#
# The bootstrap userspace (pearinit + pearsh) exists because there was no
# libSystem or dyld. Both now exist as prebuilt x86_64 Mach-O binaries from
# PureDarwin's binary cache, so this script stages a *real* userland:
#
#   /usr/lib/dyld                 the dynamic linker XNU's load_dylinker() execs
#   /usr/lib/libSystem.B.dylib    libc, libm, pthread, libdl, libinfo, ...
#   /usr/lib/{libc,libm,libdl,libpthread,libinfo}.dylib -> libSystem.B.dylib
#   /usr/lib/libobjc.A.dylib      + libc++ / libc++abi
#   /bin/bash, /bin/zsh           dynamically linked shells
#   /bin/toybox                   multi-call toolbox (ls, cat, grep, sed, ...)
#   /sbin/launchd                 pearOS's launchd (Mach bootstrap server)
#   /usr/sbin/notifyd             the notification service launchd starts
#   /usr/libexec/pearos/*         d's daemons (distnoted, opendirectoryd, ...)
#   /usr/libexec/pearos/jobs/*.plist  their jobs, loaded by launchd at boot
#
# The binaries are NOT built here and are NOT part of the repository: they are
# substituted from https://hydra.lab004.dev (PureDarwin's Nix binary cache, the
# same artifacts its release images use), so no 60 GB Nix build is needed and no
# Apple binary is redistributed. Fetch them first with
# scripts/fetch-puredarwin-userland.sh, which writes the store paths this reads.
#
# Usage:
#   scripts/stage-darwin-userland.sh [--image IMG]
#
# Environment:
#   PEAROS_PD_OUT     directory holding store-paths.env from the fetch script
#                     (default: build/darwin-pd)
#   PEAROS_USERLAND_TARBALL
#                     a darwin-userland-x86_64.tar.gz made by the
#                     "Darwin userland from source" CI workflow; when set, its
#                     files are installed instead of the Nix store paths, so a
#                     from-source build can be used without Nix
#   ROOTFS_IMAGE      image to modify (default: build/kexts/ramdisk.ext4)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
IMAGE=${ROOTFS_IMAGE:-$ROOT/build/kexts/ramdisk.ext4}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
ENVFILE=$PD_OUT/store-paths.env

while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE=$2; shift 2 ;;
        -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
        *) echo "stage-darwin-userland.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$IMAGE" ]; then
    echo "stage-darwin-userland.sh: $IMAGE missing; run scripts/build-rootfs.sh" >&2
    exit 1
fi

# Two sources for the same set of files: a CI-built tarball (from source), or
# the PureDarwin store paths the fetch script recorded.
if [ -n "${PEAROS_USERLAND_TARBALL:-}" ]; then
    TARBALL=$PEAROS_USERLAND_TARBALL
    if [ ! -f "$TARBALL" ]; then
        echo "stage-darwin-userland.sh: $TARBALL missing" >&2
        exit 1
    fi
    UNPACK=$PD_OUT/unpacked
    # Archives can preserve read-only framework files and directories. Restore
    # owner write permission before replacing this generated extraction tree.
    if [ -d "$UNPACK" ]; then
        chmod -R u+w "$UNPACK"
    fi
    rm -rf "$UNPACK"
    mkdir -p "$UNPACK"
    tar -xzf "$TARBALL" -C "$UNPACK"
    USE_TARBALL=1
elif [ -f "$ENVFILE" ]; then
    USE_TARBALL=0
else
    echo "stage-darwin-userland.sh: no userland found" >&2
    echo "  either run scripts/fetch-puredarwin-userland.sh," >&2
    echo "  or set PEAROS_USERLAND_TARBALL to the CI artifact" >&2
    exit 1
fi

# launchd comes from pearOS's own d repository. It is built on the host (it is
# C, a few dozen syscalls, no SDK) unless a prebuilt one is supplied.
LAUNCHD=${PEAROS_LAUNCHD:-$ROOT/build/darwin/launchd}
# notifyd is launchd's default system service. Optional at staging time so an
# image can be built from launchd alone, but both are built together normally.
NOTIFYD=${PEAROS_NOTIFYD:-$ROOT/build/darwin/notifyd}
CONSOLE_SESSION=${PEAROS_CONSOLE_SESSION:-$ROOT/build/darwin/pear-console-session}
FRAMEBUFFER_TEST=${PEAROS_FRAMEBUFFER_TEST:-$ROOT/build/darwin/pear-framebuffer-test}
# The other daemons of pearOS's d and their job plists come from
# scripts/build-pearos-daemons.sh; the source tree supplies the plists.
DAEMONS_OUT=${PEAROS_DAEMONS_OUT:-$ROOT/build/darwin}
DSRC=${PEAR_D_SRC:-$ROOT/third_party/pearOS-d}
DAEMON_LIST=$ROOT/scripts/lib/pearos-daemons.list

# Do not let an inherited variable decide the toolset: each branch below sets
# these from the artifact it actually stages.
TOYBOX_BIN=
TOYBOX_APPLETS=

if [ "$USE_TARBALL" = 0 ]; then
    # The fetch script records real store paths (content hashes), so nothing
    # here depends on a particular PureDarwin revision.
    # shellcheck disable=SC1090
    . "$ENVFILE"
    LIBSYSTEM=$PD_LIBSYSTEM
    LIBOBJC=$PD_LIBOBJC
    LIBCXX=$PD_LIBCXX
    LIBCXXABI=$PD_LIBCXXABI
    BASH=$PD_BASH
    ZSH=$PD_ZSH

    # The recorded store paths are only as durable as the Nix store that holds
    # them: a garbage collection, or a custom store that was removed, leaves
    # them dangling. The same artifacts are normally still unpacked next to the
    # env file (the tarball path extracts them there), so reuse that copy
    # rather than failing on a stale store-paths.env.
    if [ ! -d "$LIBSYSTEM" ] && [ -d "$PD_OUT/unpacked/usr/lib" ]; then
        UNPACK=$PD_OUT/unpacked
        USE_TARBALL=1
        SOURCE_DESC="previously unpacked artifact ($UNPACK)"
    fi
fi

if [ "$USE_TARBALL" = 1 ]; then
    DYLD=$UNPACK/usr/lib/dyld
    LIBSYSTEM_DYLIB=$UNPACK/usr/lib/libSystem.B.dylib
    LIBDYLD=$UNPACK/usr/lib/system/libdyld.dylib
    LIBOBJC_F=$UNPACK/usr/lib/libobjc.A.dylib
    LIBCXX_F=$UNPACK/usr/lib/libc++.1.dylib
    LIBCXXABI_F=$UNPACK/usr/lib/libc++abi.dylib
    COREF_F=$UNPACK/usr/lib/libCoreFoundation.dylib
    FOUNDATION_F=$UNPACK/usr/lib/libFoundation.dylib
    ICU_LIBDIR=$UNPACK/usr/lib
    BASH_BIN=$UNPACK/bin/bash
    ZSH_BIN=$UNPACK/bin/zsh
    TOYBOX_BIN=$UNPACK/bin/toybox
    TOYBOX_APPLETS=$UNPACK/share/toybox/applets.txt
    # SOURCE_DESC is already set when this came from the unpacked fallback.
    SOURCE_DESC=${SOURCE_DESC:-"CI tarball $TARBALL"}
else
    DYLD=$LIBSYSTEM/usr/lib/dyld
    LIBSYSTEM_DYLIB=$LIBSYSTEM/usr/lib/libSystem.B.dylib
    LIBDYLD=$LIBSYSTEM/usr/lib/system/libdyld.dylib
    LIBOBJC_F=$LIBOBJC/usr/lib/libobjc.A.dylib
    LIBCXX_F=$LIBCXX/usr/lib/libc++.1.dylib
    LIBCXXABI_F=$LIBCXXABI/usr/lib/libc++abi.dylib
    COREF_F=${PD_COREF:+$PD_COREF/usr/lib/libCoreFoundation.dylib}
    FOUNDATION_F=${PD_FOUNDATION:+$PD_FOUNDATION/usr/lib/libFoundation.dylib}
    ICU_LIBDIR=${PD_ICU:+$PD_ICU/usr/lib}
    BASH_BIN=$BASH/bin/bash
    ZSH_BIN=$ZSH/bin/zsh
    # toybox is optional: an artifact built before it was added still stages a
    # working bash, just without the utility applets.
    if [ -n "${PD_TOYBOX:-}" ]; then
        TOYBOX_BIN=$PD_TOYBOX/bin/toybox
        TOYBOX_APPLETS=$PD_TOYBOX/applets.txt
    fi
    SOURCE_DESC="PureDarwin store paths ($ENVFILE)"
fi

for f in "$DYLD" "$LIBSYSTEM_DYLIB" "$LIBDYLD" \
         "$LIBOBJC_F" "$LIBCXX_F" "$LIBCXXABI_F" \
         "$ZSH_BIN" "$BASH_BIN" "$LAUNCHD" "$CONSOLE_SESSION"; do
    if [ ! -f "$f" ]; then
        echo "stage-darwin-userland.sh: missing $f" >&2
        exit 1
    fi
done

# toybox is a nice-to-have toolbox, not a prerequisite for the shell: keep an
# older artifact (or a hand-made one) usable and just say what is missing.
if [ -n "${TOYBOX_BIN:-}" ] && { [ ! -f "$TOYBOX_BIN" ] || [ ! -f "$TOYBOX_APPLETS" ]; }; then
    echo "==> no toybox applet set in this artifact; skipping the utilities" >&2
    TOYBOX_BIN=
fi

echo "==> installing the Darwin userland from $SOURCE_DESC"

# debugfs commands: `write` replaces the inode, `sif` fixes the mode (debugfs
# keeps the host umask).
run_dbg() { debugfs -w -f - "$IMAGE" >/dev/null 2>&1 || true; }

# debugfs keeps its working directory when a `cd` fails, which would silently
# put a file in the wrong directory. Emit an explicit `cd` for every non-root
# parent, and let `mkdir -p` style creation happen beforehand.
target_dir() {
    local dir=${1%/*}
    if [ -z "$dir" ]; then dir=/; fi
    echo "cd /"
    [ "$dir" != "/" ] && echo "cd $dir"
}

# Create a directory (and its parents) inside the image. `mkdir` in debugfs
# fails if the parent is missing, so walk the path.
ensure_dir() {
    local dir=$1 path=
    local IFS=/
    for part in $dir; do
        [ -z "$part" ] && continue
        path="$path/$part"
        echo "cd /"
        echo "mkdir $path"
    done
}

install_file() {
    local src=$1 dest=$2 mode=$3 leaf=${2##*/}
    {
        ensure_dir "${dest%/*}"
        target_dir "$dest"
        echo "rm $leaf"
        echo "write $src $leaf"
        echo "sif $leaf mode $mode"
    } | run_dbg
}

install_link() {
    local target=$1 dest=$2 leaf=${2##*/}
    {
        ensure_dir "${dest%/*}"
        target_dir "$dest"
        echo "rm $leaf"
        # debugfs spells it `symlink <link name> <target>`.
        echo "symlink $leaf $target"
    } | run_dbg
}

# dyld must be at the path mach_loader.c's DEFAULT_DYLD_PATH names, or exec of
# a dynamically linked binary fails with "no load command".
install_file "$DYLD" /usr/lib/dyld 0100755
install_file "$LIBSYSTEM_DYLIB" /usr/lib/libSystem.B.dylib 0100755
install_file "$LIBDYLD" /usr/lib/system/libdyld.dylib 0100755

# dyld loads libobjc while it starts (it needs ___objc_personality_v0 for the
# exception personality routines it links). libSystem does not pull it in, so
# without this file dyld dies with "Symbol not found: ___objc_personality_v0".
install_file "$LIBOBJC_F" /usr/lib/libobjc.A.dylib 0100755
install_link libobjc.A.dylib /usr/lib/libobjc.dylib

# libobjc in turn links the C++ runtime, which is where its exception
# personality routines come from.
install_file "$LIBCXX_F" /usr/lib/libc++.1.dylib 0100755
install_link libc++.1.dylib /usr/lib/libc++.dylib
install_file "$LIBCXXABI_F" /usr/lib/libc++abi.dylib 0100755

# These frameworks are needed by cfprefsd and the next layer of system
# daemons. Stage their install-name dylibs when the selected artifact has them.
if [ -n "$COREF_F" ] && [ -f "$COREF_F" ]; then
    install_file "$COREF_F" /usr/lib/libCoreFoundation.dylib 0100755
fi
if [ -n "$FOUNDATION_F" ] && [ -f "$FOUNDATION_F" ]; then
    install_file "$FOUNDATION_F" /usr/lib/libFoundation.dylib 0100755
fi
if [ -n "$ICU_LIBDIR" ] && [ -d "$ICU_LIBDIR" ]; then
    declare -A icu_canonical=()
    for icu in "$ICU_LIBDIR"/libicu*.dylib; do
        [ -e "$icu" ] || [ -L "$icu" ] || continue
        if [ -L "$icu" ]; then
            # ICU ships version aliases as symlinks. Preserve them in the
            # guest image instead of copying the 30 MiB data dylib per alias.
            install_link "$(readlink "$icu")" "/usr/lib/${icu##*/}"
        else
            digest=$(sha256sum "$icu")
            digest=${digest%% *}
            if [ -n "${icu_canonical[$digest]:-}" ]; then
                # Some artifact packagers dereference the source symlinks.
                # Collapse byte-identical aliases back to one image inode.
                install_link "${icu_canonical[$digest]}" "/usr/lib/${icu##*/}"
            else
                icu_canonical[$digest]=${icu##*/}
                install_file "$icu" "/usr/lib/${icu##*/}" 0100755
            fi
        fi
    done
fi

# Apple binaries commonly record the versioned framework executable path,
# even when the corresponding dylib also has an /usr/lib install name. Provide
# the minimal runtime framework layout; headers and build resources are not
# needed by the guest.
stage_framework_runtime() {
    local framework=$1 binary=$2
    local base="/System/Library/Frameworks/${framework}.framework"
    local versioned="$base/Versions/A/$framework"
    install_link "../../../../../../usr/lib/$binary" "$versioned"
    install_link A "$base/Versions/Current"
    install_link "Versions/Current/$framework" "$base/$framework"
}

if [ -n "$COREF_F" ] && [ -f "$COREF_F" ]; then
    stage_framework_runtime CoreFoundation libCoreFoundation.dylib
fi
if [ -n "$FOUNDATION_F" ] && [ -f "$FOUNDATION_F" ]; then
    stage_framework_runtime Foundation libFoundation.dylib
fi

# The compatibility names: binaries link against these, libSystem provides them.
for compat in libc libm libpthread libdl libinfo libresolv.9 libresolv libbsm.0 libbsm; do
    install_link libSystem.B.dylib "/usr/lib/$compat.dylib"
done

install_file "$BASH_BIN" /bin/bash 0100755
install_file "$ZSH_BIN" /bin/zsh 0100755

# toybox: one multi-call binary, linked as every applet it was configured with
# (ls, cat, grep, sed, find, tar, ...). PureDarwin's own images do the same.
# The applet list comes from the artifact, so the set follows the build.
if [ -n "${TOYBOX_BIN:-}" ]; then
    install_file "$TOYBOX_BIN" /bin/toybox 0100755
    {
        echo "cd /bin"
        while IFS= read -r applet; do
            case "$applet" in
                # Never shadow a real program that is already installed, and
                # never link an applet over the multi-call binary itself.
                ""|sh|bash|zsh|toybox|launchd|notifyd) continue ;;
                # applets.txt is generated from CONFIG_* symbols, so a few
                # build knobs (toybox_fork, toybox_lsm_none) appear in it too.
                toybox_*) continue ;;
            esac
            echo "rm $applet"
            echo "symlink $applet toybox"
        done < "$TOYBOX_APPLETS"
    } | run_dbg
fi

# pearOS's launchd replaces the bootstrap pearinit as PID 1.
install_file "$LAUNCHD" /sbin/launchd 0100755

# The notification service launchd starts by default, when it was built.
if [ -f "$NOTIFYD" ]; then
    install_file "$NOTIFYD" /usr/sbin/notifyd 0100755
    install_file "$ROOT/scripts/lib/pearos-notifyd.plist" \
        /usr/libexec/pearos/jobs/com.apple.notifyd.plist 0100644
fi
install_file "$CONSOLE_SESSION" /usr/libexec/pearos/pear-console-session 0100755
if [ -f "$FRAMEBUFFER_TEST" ]; then
    install_file "$FRAMEBUFFER_TEST" \
        /usr/libexec/pearos/pear-framebuffer-test 0100755
fi
install_file "$ROOT/scripts/lib/pearos-console-inputrc" /etc/inputrc 0100644
install_file "$ROOT/scripts/lib/pearos-console-shell.plist" \
    /usr/libexec/pearos/jobs/com.apple.console-shell.plist 0100644

# The rest of d's daemons and their jobs. launchd scans
# /usr/libexec/pearos/jobs at the start, so a plist here is a service that
# comes up on demand (or at load, when it says RunAtLoad).  A daemon that was
# not built is skipped with a note: an image can still be made from launchd
# and the shell alone.
DAEMON_COUNT=0
if [ -f "$DAEMON_LIST" ]; then
    while IFS='|' read -r name src plist cflags lflags; do
        case "$name" in ""|\#*) continue ;; esac
        bin=$DAEMONS_OUT/$name
        if [ "$name" = cfprefsd ] &&
            { [ -z "$COREF_F" ] || [ -z "$FOUNDATION_F" ] ||
              [ ! -f "$COREF_F" ] || [ ! -f "$FOUNDATION_F" ]; }; then
            echo "==> cfprefsd not staged; CoreFoundation/Foundation are absent" >&2
            continue
        fi
        if [ ! -f "$bin" ]; then
            echo "==> $name not built; run scripts/build-pearos-daemons.sh to add it" >&2
            continue
        fi
        install_file "$bin" "/usr/libexec/pearos/$name" 0100755
        if [ -f "$DSRC/darwin/$plist" ]; then
            install_file "$DSRC/darwin/$plist" "/usr/libexec/pearos/jobs/${plist##*/}" 0100644
        else
            echo "==> the job plist of $name is missing ($DSRC/darwin/$plist)" >&2
        fi
        DAEMON_COUNT=$((DAEMON_COUNT + 1))
    done < "$DAEMON_LIST"
fi
# The diagnostic the shell test uses to prove a daemon starts and checks in.
if [ -f "$DAEMONS_OUT/lookuptest" ]; then
    install_file "$DAEMONS_OUT/lookuptest" /usr/libexec/pearos/lookuptest 0100755
fi

echo
echo "installed:"
echo "  /usr/lib/dyld, /usr/lib/libSystem.B.dylib (+ compat names)"
echo "  /bin/bash, /bin/zsh"
if [ -n "${TOYBOX_BIN:-}" ]; then
    echo "  /bin/toybox (+ one symlink per applet)"
fi
echo "  /sbin/launchd (pearOS d)"
echo "  /usr/libexec/pearos/pear-console-session (+ console job and inputrc)"
if [ -f "$FRAMEBUFFER_TEST" ]; then
    echo "  /usr/libexec/pearos/pear-framebuffer-test"
fi
if [ -f "$NOTIFYD" ]; then
    echo "  /usr/sbin/notifyd"
fi
if [ "$DAEMON_COUNT" -gt 0 ]; then
    echo "  /usr/libexec/pearos/ ($DAEMON_COUNT daemons + job plists)"
fi
