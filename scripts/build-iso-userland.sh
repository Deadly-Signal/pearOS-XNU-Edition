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
if [[ $(git -C "$PEAROS_PD_FLAKE" rev-parse --is-shallow-repository) == true ]]; then
    git -C "$PEAROS_PD_FLAKE" fetch --unshallow --no-recurse-submodules origin
fi
if [[ $(git -C "$PEAROS_PD_FLAKE" rev-parse HEAD) != "$(git rev-parse HEAD:third_party/PureDarwin)" ]]; then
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
