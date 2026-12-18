#!/usr/bin/env bash
# Host clang adapter for upstream pearOS BSD build recipes.
#
# Some recipes use -nostdinc and need public headers that PureDarwin ships in
# framework packages rather than the SDK's usr/include tree. The app builder
# exposes only those additional directories through SDK_WORK's include overlay.

set -euo pipefail

HOST_CLANG=${PEAROS_HOST_CLANG:?PEAROS_HOST_CLANG must name host clang}
args=()
if [ -n "${SDK_WORK:-}" ] && [ -d "$SDK_WORK/sdk/include-overlay" ]; then
    args+=(-isystem "$SDK_WORK/sdk/include-overlay")
fi

exec "$HOST_CLANG" "${args[@]}" "$@"
