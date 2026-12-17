#!/usr/bin/env bash
#
# Resolve a Nix CLI that uses the machine-wide /nix store. PureDarwin outputs
# contain absolute /nix/store references, so per-project stores are unsupported.

MIN_NIX_MAJOR=2
MIN_NIX_MINOR=27

nix_version() {
    "$1" --version 2>/dev/null | awk '{ print $3 }'
}

nix_is_supported() {
    local version=$1 major minor
    if [[ ! "$version" =~ ^([0-9]+)\.([0-9]+) ]]; then
        return 1
    fi
    major=${BASH_REMATCH[1]}
    minor=${BASH_REMATCH[2]}
    (( major > MIN_NIX_MAJOR || (major == MIN_NIX_MAJOR && minor >= MIN_NIX_MINOR) ))
}

find_supported_nix() {
    local candidate version found
    local candidates=()

    if [ -n "${NIX_BIN:-}" ]; then
        candidates+=("$NIX_BIN")
    fi
    # Prefer the system profile so all projects share the daemon and /nix/store,
    # even when an older Nix happens to appear earlier on PATH.
    candidates+=(/nix/var/nix/profiles/default/bin/nix)
    found=$(command -v nix 2>/dev/null || true)
    [ -z "$found" ] || candidates+=("$found")
    if [ -n "${HOME:-}" ]; then
        candidates+=("$HOME/.nix-profile/bin/nix")
    fi

    for candidate in "${candidates[@]}"; do
        [ -x "$candidate" ] || continue
        version=$(nix_version "$candidate") || continue
        if nix_is_supported "$version"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}
