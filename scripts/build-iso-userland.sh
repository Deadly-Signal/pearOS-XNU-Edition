#!/usr/bin/env bash
# Both ISO workflows require the same verified desktop and application tree.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
export PEAROS_PD_FLAKE="$PWD/third_party/PureDarwin"
export PEAROS_PD_OUT="$PWD/build/darwin-pd"
export PEAROS_USERLAND_OUT="$PWD/build/darwin"
out=$PEAROS_USERLAND_OUT

# Reject incompatible runners before the ISO-specific Nix fetch.
. ./scripts/lib/darwin-toolchain.sh
DARWIN_CC=$(find_darwin_libcxx_cc)
export DARWIN_CC

# Nix needs revCount. Fetch history without moving the pinned submodule HEAD.
# Check against the index so a locally staged submodule pointer can be built
# before the parent commit, while still rejecting an unrelated checkout.
if [[ $(git -C "$PEAROS_PD_FLAKE" rev-parse --is-shallow-repository) == true ]]; then
    git -C "$PEAROS_PD_FLAKE" fetch --unshallow --no-recurse-submodules origin
fi
PINNED_PD_REV=$(git rev-parse :third_party/PureDarwin)
if [[ $(git -C "$PEAROS_PD_FLAKE" rev-parse HEAD) != "$PINNED_PD_REV" ]]; then
    echo "PureDarwin checkout does not match the pinned revision" >&2
    exit 1
fi
# Retry a transient cache failure once. Nix reuses already verified store paths.
./scripts/fetch-puredarwin-userland.sh --force || {
    status=$?
    if [[ $status != 75 ]]; then exit "$status"; fi
    echo "Retrying interrupted PureDarwin runtime fetch" >&2
    ./scripts/fetch-puredarwin-userland.sh --force
}
./scripts/build-pearos-userland.sh

# Keep guest regressions opt-in; when enabled the test is part of the same
# staged tree and readback verification as the rest of the ISO payload.
if [[ ${PEAROS_XPC_COPY_QEMU_TEST:-0} == 1 ]]; then
    XPC_TEST_OUT="$out/xpc-test" ./scripts/build-xpc-copy-test.sh
    install -D -m 0755 "$out/xpc-test/xpc-copy-test" \
        "$out/stage/usr/libexec/pearos/tests/xpc-copy-test"
    for executable in distnoted lsd-stub tests/xpc-copy-test; do
        python3 ./scripts/audit-macho-bindings.py --stage "$out/stage" \
            "/usr/libexec/pearos/$executable"
    done
fi

# Keep the bootstrap diagnostics, then overlay the verified userland once.
USERLAND_BIN="$out/bootstrap/bin" ROOTFS_SIZE_MB=auto ROOTFS_STAGE_DIR="$out/stage" \
    ./scripts/build-rootfs.sh --force
./scripts/stage-pearos-userland-image.sh --tree "$out/stage" \
    --image "$PWD/build/kexts/ramdisk.ext4"

# debugfs can report success even after individual writes fail. Read back the
# installed files before pearBoot embeds the image, including standalone apps.
check=$(mktemp -d)
trap 'rm -rf -- "$check"' EXIT
# An unprivileged readback cannot restore guest ownership. Compare content
# independently, keeping debugfs diagnostics available on other errors.
LC_ALL=C debugfs -R "rdump / \"$check\"" build/kexts/ramdisk.ext4 \
    2> >(grep -v 'Operation not permitted while changing ownership' >&2)
for target in "$out"/apps/*; do
    name=${target##*/}
    case "$name" in
        dock-cocoa) path=System/Library/CoreServices/Dock.app ;;
        finder-cocoa) path=System/Library/CoreServices/Finder.app ;;
        terminal) path=Applications/Terminal.app ;;
        ainuim) path="System/Library/Input Methods/AinuIM.app" ;;
        topbar) path=usr/libexec/pearos/TopBar ;;
        *) path="Applications/pearOS/$name"
           if [[ ! -d "$check/$path" ]]; then path="usr/libexec/pearos/apps/$name"; fi ;;
    esac
    if [[ ! -e "$check/$path" ]]; then
        echo "Missing app target in ISO root image: $name" >&2
        exit 1
    fi
done
# Extra bootstrap files are expected; verify each staged regular file.
(cd "$out/stage" && rg --files --hidden --no-ignore -0 | xargs -0 sha256sum) |
    (cd "$check" && sha256sum --quiet --check -)
