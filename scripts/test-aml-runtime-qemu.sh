#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# PEARBOOT_EFI selects the staged image with the AML runtime and fixed SCI.
set -euo pipefail
exec python3 "$(dirname "$0")/test-aml-runtime-qemu.py" "$@"
