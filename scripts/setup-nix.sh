#!/usr/bin/env bash
#
# Install the official single-user Nix client when no supported Nix is available.
#
# Prefer the system profile, which uses the machine-wide /nix store. A
# single-user install is only the fallback when that shared Nix is unavailable.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/scripts/lib/nix-toolchain.sh"

if NIX=$(find_supported_nix); then
    echo "setup-nix.sh: supported Nix $(nix_version "$NIX") is available: $NIX"
    exit 0
fi

case "$(uname -s)" in
    Linux) ;;
    *)
        echo "setup-nix.sh: automatic installation is currently supported on Linux" >&2
        exit 1
        ;;
esac

if ! command -v curl >/dev/null 2>&1; then
    echo "setup-nix.sh: curl is required to download the official Nix installer" >&2
    exit 1
fi

INSTALLER=$(mktemp "${TMPDIR:-/tmp}/pearos-nix-install.XXXXXX")
trap 'rm -f "$INSTALLER"' EXIT

echo "==> downloading the official Nix installer"
curl --fail --silent --show-error --location \
    --connect-timeout 10 --max-time 120 \
    https://nixos.org/nix/install -o "$INSTALLER"

echo "==> installing Nix in single-user mode (no daemon, no sudo)"
sh "$INSTALLER" --no-daemon --yes

 # The installer updates shell startup files, which do not affect this process.
# Resolve its standard profile path explicitly so callers can use Nix now.
NIX=$(find_supported_nix || true)
if [ -z "$NIX" ]; then
    echo "setup-nix.sh: installer completed without a supported Nix CLI" >&2
    exit 1
fi
if ! nix_is_supported "$(nix_version "$NIX")"; then
    echo "setup-nix.sh: installed Nix is older than 2.27; cannot evaluate PureDarwin's flake" >&2
    exit 1
fi

CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}
mkdir -p "$CONFIG_HOME/nix"
NIX_CONFIG_FILE=$CONFIG_HOME/nix/nix.conf
touch "$NIX_CONFIG_FILE"
for setting in \
    "experimental-features = nix-command flakes" \
    "extra-substituters = https://hydra.lab004.dev" \
    "extra-trusted-public-keys = hydra.lab004.dev-1:gPXVaEarmWgIFDuqmpf+9gXetBCC9jxzkZg+CZ8cC+M="; do
    if ! grep -Fqx "$setting" "$NIX_CONFIG_FILE"; then
        printf '%s\n' "$setting" >> "$NIX_CONFIG_FILE"
    fi
done

echo "setup-nix.sh: using $("$NIX" --version)"
echo "setup-nix.sh: Nix CLI is $NIX"
