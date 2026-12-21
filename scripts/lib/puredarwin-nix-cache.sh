#!/usr/bin/env bash
#
# Shared signed-cache settings for PureDarwin outputs.
#
# The OSS mirror has the lowest cache priority, so it wins whenever multiple
# caches provide the same path. The official Nix cache and Hydra remain
# available as fallbacks.

PEAROS_PD_CACHE=${PEAROS_PD_CACHE:-https://cdn.rx580iloveyou.qzz.io/nix-cache}
PEAROS_PD_UPSTREAM_CACHE=${PEAROS_PD_UPSTREAM_CACHE:-https://hydra.lab004.dev}
PD_NIX_CACHE_NIXOS_PUBLIC_KEY='cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY='
PD_NIX_CACHE_HYDRA_PUBLIC_KEY='hydra.lab004.dev-1:gPXVaEarmWgIFDuqmpf+9gXetBCC9jxzkZg+CZ8cC+M='
PD_NIX_CACHE_PUBLIC_KEY=${PEAROS_PD_CACHE_PUBLIC_KEY:-$(cat "$ROOT/scripts/lib/puredarwin-cache-public-key")}
PD_NIX_CACHE_SUBSTITUTERS="$PEAROS_PD_CACHE https://cache.nixos.org $PEAROS_PD_UPSTREAM_CACHE"
PD_NIX_CACHE_TRUSTED_KEYS="$PD_NIX_CACHE_PUBLIC_KEY $PD_NIX_CACHE_NIXOS_PUBLIC_KEY $PD_NIX_CACHE_HYDRA_PUBLIC_KEY"
PD_NIX_CACHE_NIX_OPTS=(
    --option extra-substituters "$PD_NIX_CACHE_SUBSTITUTERS"
    --option extra-trusted-public-keys "$PD_NIX_CACHE_TRUSTED_KEYS"
)
