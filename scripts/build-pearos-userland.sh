#!/usr/bin/env bash
#
# Dependency-ordered, host-side build and staging entry point for pearOS's
# Darwin userland. This deliberately never launches an ISO or a virtual machine.
#
# Usage:
#   scripts/build-pearos-userland.sh [--from-source] [--no-stage]
#   scripts/build-pearos-userland.sh --inventory
#
# Environment:
#   PEAROS_USERLAND_OUT     build and staging root (default: build/pearos-userland)
#   PEAROS_PD_OUT           PureDarwin package paths (default: build/darwin-pd)
#   PEAROS_PD_FLAKE         PureDarwin flake (default: third_party/PureDarwin)
#   PEAROS_PD_USE_DIRTY_FLAKE   set 1 to use uncommitted PureDarwin flake edits
#   PEAROS_DARWIN_SDK       PureDarwin open-source SDK (resolved from the flake)
#   DARWIN_CC               Darwin-targeting clang with libc++ support (auto)
#   LD64_LLD                Mach-O linker (resolved from PATH or /nix/store)
#   PEAROS_BUILD_LOG_DIR    long-running build logs (default: $TMPDIR/pearos-userland)
#
# The normal path prefers pinned PureDarwin outputs from the signed OSS mirror,
# falls back to the official Nix and PureDarwin Hydra caches, then builds cache
# misses plus pearOS-bsd sources locally. --from-source is an opt-in, expensive
# check that rebuilds every PureDarwin target in puredarwin-source-targets.list.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${PEAROS_USERLAND_OUT:-$ROOT/build/pearos-userland}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
PD_FLAKE=${PEAROS_PD_FLAKE:-$ROOT/third_party/PureDarwin}
LOG_DIR=${PEAROS_BUILD_LOG_DIR:-${TMPDIR:-/tmp}/pearos-userland}
SOURCE_TARGETS=$ROOT/scripts/lib/puredarwin-source-targets.list
FROM_SOURCE=0
NO_STAGE=0
INVENTORY=0
PD_FLAKE_GIT=
PD_CACHE_WORKTREE_ROOT=
PD_CACHE_WORKTREE=
PD_REQUIRED_VARS=(
    PD_LIBSYSTEM PD_LIBSYSTEM_UPSTREAM PD_LIBSYSTEM_LINK PD_LIBOBJC
    PD_LIBCXX PD_LIBCXXABI
    PD_BASH PD_ZSH PD_TOYBOX PD_COREF PD_FOUNDATION PD_ICU PD_ONYX2D
    PD_CORETEXT PD_COREGRAPHICS PD_FREETYPE PD_LIBPNG PD_LIBJPEG PD_ZLIB
    PD_LIBZ_DYLIB PD_LIBICONV PD_FONTCONFIG PD_EXPAT PD_MESA PD_LLVM \
    PD_VIRGL_SHIM \
    PD_APP_FRAMEWORKS PD_APPKIT PD_COREDATA PD_COCOA \
    PD_AUDIO_TOOLBOX PD_CARBON PD_COREVIDEO \
    PD_IOSURFACE PD_OPENGL_FRAMEWORK PD_GLU \
    PD_DISK_ARBITRATION PD_SECURITY PD_IOKIT PD_SYSTEM_CONFIGURATION \
    PD_SYMPTOM_REPORTER PD_SQLITE3 PD_LIBSQLITE3
)

usage() {
    cat <<'EOF'
Usage: scripts/build-pearos-userland.sh [options]

Builds the checked-out pearOS Darwin runtime, daemons, display server,
frameworks, and desktop applications in dependency order. It writes build logs
outside the repository and never runs QEMU.

Options:
  --from-source  also rebuild all listed PureDarwin outputs (slow; cache-first by default)
  --no-stage     compile and verify without making the staging tree
  --inventory    list upstream app build recipes without compiling
  -h, --help     show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --from-source) FROM_SOURCE=1 ;;
        --no-stage) NO_STAGE=1 ;;
        --inventory) INVENTORY=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "build-pearos-userland.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ "$INVENTORY" = 1 ]; then
    exec "$ROOT/scripts/build-pearos-apps.sh" --inventory
fi

run_step() {
    local name=$1
    shift
    local log=$LOG_DIR/$name.log
    printf '==> %s\n' "$name"
    if "$@" >"$log" 2>&1; then
        tail -20 "$log"
    else
        status=$?
        echo "FAILED: $name (exit $status); full log: $log" >&2
        tail -100 "$log" >&2
        return "$status"
    fi
}

. "$ROOT/scripts/lib/darwin-toolchain.sh"
DARWIN_CC=$(find_darwin_libcxx_cc)
export DARWIN_CC
export PEAROS_HOST_CLANG=${PEAROS_HOST_CLANG:-$DARWIN_CC}
echo "==> Darwin compiler: $DARWIN_CC"
for tool in clang llvm-nm llvm-objdump file python3; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "build-pearos-userland.sh: required host tool not found: $tool" >&2
        exit 1
    }
done

# A dirty PureDarwin Git tree changes Nix's source hash and therefore every
# cached output path, even when the edited files are unrelated to that output.
# In the normal cache-first mode, evaluate Nix against a clean worktree of the
# same pinned commit while preserving the user's working checkout for sources.
# Full source validation intentionally keeps using the requested checkout.
if [ "$FROM_SOURCE" = 0 ] &&
    [ "${PEAROS_PD_USE_DIRTY_FLAKE:-0}" != 1 ] &&
    git -C "$PD_FLAKE" rev-parse --git-dir >/dev/null 2>&1 &&
    [ -n "$(git -C "$PD_FLAKE" status --porcelain --untracked-files=all)" ]; then
    PD_FLAKE_GIT=$PD_FLAKE
    PD_CACHE_WORKTREE_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pearos-pd-flake.XXXXXX")
    PD_CACHE_WORKTREE=$PD_CACHE_WORKTREE_ROOT/checkout
    cleanup_pd_cache_worktree() {
        if [ -n "$PD_CACHE_WORKTREE" ]; then
            # Git requires --force for removing a worktree with initialized
            # submodules. This isolated tree was created by this script.
            git -C "$PD_FLAKE_GIT" worktree remove --force "$PD_CACHE_WORKTREE" \
                >/dev/null 2>&1 || true
        fi
        if [ -n "$PD_CACHE_WORKTREE_ROOT" ]; then
            rmdir "$PD_CACHE_WORKTREE_ROOT" 2>/dev/null || true
        fi
    }
    trap cleanup_pd_cache_worktree EXIT
    pinned_commit=$(git -C "$PD_FLAKE_GIT" rev-parse HEAD)
    echo "PureDarwin checkout has local edits; preserving it and using a clean Nix cache view at $pinned_commit"
    git -C "$PD_FLAKE_GIT" worktree add --detach "$PD_CACHE_WORKTREE" "$pinned_commit"
    git -C "$PD_CACHE_WORKTREE" submodule update --init --recursive --depth 1
    PD_FLAKE=$PD_CACHE_WORKTREE
fi

mkdir -p "$OUT" "$LOG_DIR"

# All PureDarwin outputs reference the canonical machine-wide Nix store.
# Re-fetch only if the recorded paths are absent or stale.
pd_paths_valid=1
if [ ! -f "$PD_OUT/store-paths.env" ]; then
    pd_paths_valid=0
else
    for variable in "${PD_REQUIRED_VARS[@]}"; do
        if ! rg -q "^${variable}=" "$PD_OUT/store-paths.env"; then
            pd_paths_valid=0
            break
        fi
    done
    while IFS='=' read -r key value; do
        case "$key" in
            PD_*)
                value=${value#\"}
                value=${value%\"}
                [ -d "$value" ] || pd_paths_valid=0
                ;;
        esac
    done < "$PD_OUT/store-paths.env"
fi
if [ "$pd_paths_valid" -ne 1 ]; then
    run_step puredarwin-fetch env PEAROS_PD_OUT="$PD_OUT" \
        PEAROS_PD_FLAKE="$PD_FLAKE" \
        "$ROOT/scripts/fetch-puredarwin-userland.sh" --force
fi

# A manifest is valid only when it contains the full dependency closure the
# app/framework builders consume, not just the original desktop subset.
# shellcheck disable=SC1090
. "$PD_OUT/store-paths.env"
for variable in "${PD_REQUIRED_VARS[@]}"; do
    eval "value=\${$variable:-}"
    if [ -z "$value" ] || [ ! -d "$value" ]; then
        echo "build-pearos-userland.sh: $variable is absent or stale in $PD_OUT/store-paths.env" >&2
        exit 1
    fi
done

. "$ROOT/scripts/lib/nix-toolchain.sh"
NIX=$(find_supported_nix) || {
    echo "build-pearos-userland.sh: Nix >= 2.27 using /nix/store is required" >&2
    exit 1
}
# All PureDarwin Nix operations prefer the signed OSS mirror and retain the
# official and upstream caches as fallbacks.
# shellcheck disable=SC1091
. "$ROOT/scripts/lib/puredarwin-nix-cache.sh"

# Foundation is a shared dependency of every desktop client. Rebuild the pinned
# derivation with the repository's KVC and number-formatting fixes before
# staging or compiling apps; the helper updates only the generated path map.
run_step puredarwin-foundation-compat \
    "$ROOT/scripts/build-patched-puredarwin-foundation.sh" \
    --manifest "$PD_OUT/store-paths.env"
. "$PD_OUT/store-paths.env"

if [ -z "${PEAROS_DARWIN_SDK:-}" ]; then
    sdk_log=$LOG_DIR/puredarwin-sdk.log
    # The host linker supports x86_64/arm64 TAPI targets, but not
    # PureDarwin's additional riscv64 target. Use its maintained SDK
    # variant that removes that unsupported target from every stub.
    if ! sdk_root=$(
        "$NIX" build --no-link --print-out-paths \
            --extra-experimental-features 'nix-command flakes' \
            "${PD_NIX_CACHE_NIX_OPTS[@]}" \
            "$PD_FLAKE#legacyPackages.x86_64-linux.toolchain.apple-sdk-xcode" \
            2>"$sdk_log" | tail -1
    ); then
        echo "build-pearos-userland.sh: PureDarwin SDK resolution failed; log: $sdk_log" >&2
        tail -100 "$sdk_log" >&2
        exit 1
    fi
    PEAROS_DARWIN_SDK=$sdk_root/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
fi
if [ ! -d "$PEAROS_DARWIN_SDK/usr/include" ]; then
    echo "build-pearos-userland.sh: invalid open-source Darwin SDK: $PEAROS_DARWIN_SDK" >&2
    exit 1
fi

if [ -z "${LD64_LLD:-}" ]; then
    LD64_LLD=$(command -v ld64.lld 2>/dev/null || true)
fi
if [ -z "${LD64_LLD:-}" ]; then
    store=${NIX_STORE_DIR:-/nix/store}
    candidates=("$store"/*-lld-*/bin/ld64.lld)
    for candidate in "${candidates[@]}"; do
        if [ -x "$candidate" ]; then
            if [ -z "${LD64_LLD:-}" ] || [[ "$candidate" > "$LD64_LLD" ]]; then
                LD64_LLD=$candidate
            fi
        fi
    done
fi
if [ -z "${LD64_LLD:-}" ] || [ ! -x "$LD64_LLD" ]; then
    echo "build-pearos-userland.sh: ld64.lld not found; set LD64_LLD" >&2
    exit 1
fi

if [ "$FROM_SOURCE" = 1 ]; then
    # First materialize pinned reference outputs, preferring PureDarwin's cache.
    # If a substitute is missing or hash-invalid, --fallback builds the pinned
    # derivation locally so the subsequent --rebuild phase can still compile it.
    while IFS= read -r attr || [ -n "$attr" ]; do
        case "$attr" in ''|\#*) continue ;; esac
        safe_name=${attr##*.}
        # Prefer cached references, but rebuild a derivation locally if a
        # substituter returns a corrupt or unavailable output.
        run_step "puredarwin-reference-$safe_name" "$NIX" build -L --fallback --no-link \
            --extra-experimental-features 'nix-command flakes' \
            "${PD_NIX_CACHE_NIX_OPTS[@]}" \
            "$PD_FLAKE#$attr"
    done < "$SOURCE_TARGETS"
    while IFS= read -r attr || [ -n "$attr" ]; do
        case "$attr" in ''|\#*) continue ;; esac
        safe_name=${attr##*.}
        run_step "puredarwin-source-$safe_name" "$NIX" build -L --rebuild --fallback --no-link \
            --extra-experimental-features 'nix-command flakes' \
            "${PD_NIX_CACHE_NIX_OPTS[@]}" \
            "$PD_FLAKE#$attr"
    done < "$SOURCE_TARGETS"
fi

export PEAROS_PD_OUT="$PD_OUT"
export PEAROS_DARWIN_SDK
export LD64_LLD
export WINDOWSERVER_OUT="$OUT"
export LAUNCHD_OUT="$OUT"
export DAEMONS_OUT="$OUT"
export PEAR_FRAMEBUFFER_CLIENT_OUT="$OUT"
# Link CoreGraphics against the archive produced by this invocation.
export PEAROS_FRAMEBUFFER_CLIENT_LIB="$OUT/libpearframebuffer.a"
export PEAROS_BUILD_ONYX2D_FROM_SOURCE=1
export PEAROS_BUILD_COREGRAPHICS_FROM_SOURCE=1

# Bootstrap tools, daemon set, display server, dependencies, and apps are built
# in dependency order. No image is booted by any command in this list.
run_step bootstrap-userland env USERLAND_OUT="$OUT/bootstrap" \
    "$ROOT/scripts/build-userland.sh" --force
run_step launchd "$ROOT/scripts/build-launchd.sh" --force
run_step pearos-daemons "$ROOT/scripts/build-pearos-daemons.sh" --force
run_step framebuffer-client "$ROOT/scripts/build-pearframebuffer-client.sh" --force
run_step windowserver "$ROOT/scripts/build-windowserver.sh" --force
run_step desktop-frameworks "$ROOT/scripts/build-desktop-frameworks.sh"
run_step pearos-frameworks "$ROOT/scripts/build-pearos-frameworks.sh"
run_step desktop-dependencies "$ROOT/scripts/build-desktop-dependencies.sh"
run_step pearos-daemon-extras "$ROOT/scripts/build-pearos-daemon-extras.sh"
run_step pearos-system-services "$ROOT/scripts/build-pearos-services.sh"
run_step desktop-apps "$ROOT/scripts/build-desktop-apps.sh"
# Diagnostic only: source manifests omit some nested and dynamically loaded
# dependencies, and a Mach-O provider may itself be an incomplete stub.
audit_roots=(--root "$OUT")
while IFS='=' read -r key value; do
    case "$key" in PD_*)
        value=${value#\"}
        value=${value%\"}
        [ ! -d "$value" ] || audit_roots+=(--root "$value")
        ;;
    esac
done < "$PD_OUT/store-paths.env"
run_step app-framework-audit python3 "$ROOT/scripts/audit-app-frameworks.py" \
    --apps "$ROOT/third_party/pearOS-apps" "${audit_roots[@]}"
run_step upstream-apps "$ROOT/scripts/build-pearos-apps.sh"

if [ "$NO_STAGE" = 0 ]; then
    stage=$OUT/stage
    if [ -L "$stage" ]; then
        echo "build-pearos-userland.sh: refusing to replace symlinked stage path: $stage" >&2
        exit 1
    fi
    if [ -d "$stage" ]; then
        shopt -s dotglob nullglob
        stage_contents=("$stage"/*)
        shopt -u dotglob nullglob
        if [ -f "$stage/.pearos-userland-build" ] &&
            [ ! -L "$stage/.pearos-userland-build" ] &&
            rg -Fxq 'architecture=x86_64' "$stage/.pearos-userland-build" &&
            rg -Fxq 'source=pearOS-bsd plus PureDarwin open-source runtime dependencies' \
                "$stage/.pearos-userland-build"; then
            # A previous staging run owns this marker tree. Start clean so
            # stale frameworks cannot make the dependency check pass falsely.
            chmod -R u+w -- "$stage" 2>/dev/null || true
            rm -rf -- "$stage"
        elif [ "${#stage_contents[@]}" -ne 0 ]; then
            echo "build-pearos-userland.sh: refusing to overwrite unmanaged stage directory: $stage" >&2
            exit 1
        fi
    fi
    mkdir -p "$stage"
    run_step stage-darwin-userland env \
        PEAROS_LAUNCHD="$OUT/launchd" \
        PEAROS_NOTIFYD="$OUT/notifyd" \
        PEAROS_DAEMONS_OUT="$OUT" \
        WINDOWSERVER_OUT="$OUT" \
        "$ROOT/scripts/stage-pearos-userland.sh" --output "$stage"
    # The staged verifier also validates every compiled output. Running a
    # separate pre-stage scan duplicates a full llvm-nm/file walk of OUT.
    # These two read-only checks cover disjoint properties, so overlap them
    # after staging to reduce elapsed time without weakening either check.
    run_step staged-symbol-verification env \
        WINDOWSERVER_OUT="$OUT" \
        LLVM_NM=llvm-nm LLVM_OBJDUMP=llvm-objdump FILE=file \
        "$ROOT/scripts/verify-pearos-userland-symbols.sh" --stage "$stage" &
    symbol_pid=$!
    run_step dependency-verification env \
        WINDOWSERVER_OUT="$OUT" PEAROS_USERLAND_STAGE="$stage" \
        LLVM_OBJDUMP=llvm-objdump FILE=file \
        "$ROOT/scripts/verify-pearos-userland-dependencies.sh" &
    dependency_pid=$!
    # Wait for both so failures from either verifier remain fatal and both
    # diagnostic logs are complete.
    symbol_status=0
    dependency_status=0
    wait "$symbol_pid" || symbol_status=$?
    wait "$dependency_pid" || dependency_status=$?
    if [ "$symbol_status" -ne 0 ] || [ "$dependency_status" -ne 0 ]; then
        if [ "$symbol_status" -ne 0 ]; then
            exit "$symbol_status"
        fi
        exit "$dependency_status"
    fi
else
    run_step symbol-verification env WINDOWSERVER_OUT="$OUT" \
        LLVM_NM=llvm-nm LLVM_OBJDUMP=llvm-objdump FILE=file \
        "$ROOT/scripts/verify-pearos-userland-symbols.sh"
fi

echo "pearOS Darwin userland build and verification complete."
echo "Build output: $OUT"
echo "Staging tree: $OUT/stage"
echo "Build logs: $LOG_DIR"
