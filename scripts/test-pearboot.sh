#!/usr/bin/env bash
#
# Host tests for pearBoot's pure core: Mach-O parsing, address planning,
# boot_args layout and device-tree writer.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

cd "$ROOT/src/pearboot"
cargo test --target x86_64-unknown-linux-gnu
