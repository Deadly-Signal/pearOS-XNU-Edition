#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
meson setup "$build" tests/pci
meson test -C "$build" --print-errorlogs
