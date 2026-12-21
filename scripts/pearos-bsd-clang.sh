#!/usr/bin/env bash
# Host clang adapter for upstream pearOS BSD build recipes.
#
# Some recipes use -nostdinc and need public headers that PureDarwin ships in
# framework packages rather than the SDK's usr/include tree. The app builder
# exposes only those additional directories through SDK_WORK's include overlay.

set -euo pipefail

HOST_CLANG=${PEAROS_HOST_CLANG:?PEAROS_HOST_CLANG must name host clang}
args=()
# NS_NOESCAPE's placement inside the block type in generated Mach-O SDK
# declarations is rejected by upstream clang. It is only a call-site
# optimization hint, so omitting it preserves the callable block ABI.
args+=(-DNS_NOESCAPE=)
if [ -n "${SDK_WORK:-}" ] && [ -d "$SDK_WORK/sdk/include-overlay" ]; then
    args+=(-isystem "$SDK_WORK/sdk/include-overlay")
fi

exec "$HOST_CLANG" "${args[@]}" "$@"
