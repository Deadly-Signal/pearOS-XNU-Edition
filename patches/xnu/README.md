# XNU patches

This directory holds kernel changes that are **not** part of the fork yet.
The pearOS kernel modifications now live on the `pearos` branch of
[`Deadly-Signal/xnu`](https://github.com/Deadly-Signal/xnu), and the `xnu`
submodule points there. The patches here are the Linux-portability series that
the build still applies, plus experiments.

## Kernel fork

| Item | Value |
| --- | --- |
| Fork | `git@github.com:Deadly-Signal/xnu.git` |
| Branch | `pearos`, based on tag `xnu-12377.121.6` (`ac9718fb`) |
| Submodule | `.gitmodules` points `xnu` at the fork (`branch = pearos`) |

The first pearOS commit on the branch, `pearos: boot a bare mach_kernel without
kexts or a kernel collection`, carries the platform expert, CPU bring-up, the
no-corecrypto crypto fallbacks, the in-kernel pthread provider, the
provider-less code-signing configuration and `CONFIG_KXLD`. Read its message and
`docs/` for the rationale. Add new kernel changes as further commits on the
branch; keep this directory for what is not on the branch.

The shared x86 external-interrupt dispatcher lives in the fork's
`iokit/Kernel/PearPlatformExpert.cpp`. Rebuild the kernel before embedding
the MSI-X-capable PCI and VirtIO kexts (see [BUILD-LOG](../../docs/BUILD-LOG.md)).
The same file owns SCI/GPE masking and worker dispatch. The fork links
`PEAR_AML_ARCHIVE` from `scripts/build-xnu.sh`; `PearAmlRuntime.inc` provides
the XNU allocator, timer and SystemIO boundary for `src/kernel/aml`.
The experimental `acpi-ec` loader feature also requires the matching fork
changes for bounded EC port access and GPE ownership checks. The resident
PCIConfig read callback is supplied by PearPCIScan. `PearInterruptRemap.inc`
connects the versioned multi-domain DMAR handoff to the Rust VT-d
controller in `src/kernel/aml`, with per-route unit ownership and target-CPU
LAPIC drain checks before vector reclamation. The versioned PCI allocation
call carries the bridge ancestry used to match nested subtree scopes. The kernel
also validates the read-only FADT PM timer port and emits Mach-O I/O error
diagnostics.
The pre-publication PCI IRQ reservation and link transaction hold are in
`PearPciIrqReservation.h`; `src/kernel/aml/src/link_transaction.rs`
exercises the real XNU hold with isolated synthetic AML methods.
The same header stages complete proposed route sets from canonical link
identities and can hold their old/new union as one operation; it does not
by itself authorize writes or publish changed routes. The opt-in Q35 APIC
fixture connects the hold to verified AML writes and pre-publication route
reservation; arbitrary chipsets and post-publication changes are unsupported.
Quarantined holds continue blocking allocations but do not authorize the
fixture's chipset callback.
The same opt-in test lends a thread-bound, pre-publication ICH9 PIRQ
callback from PearPCIScan to the firmware AML fixture.
VT-d interrupt remapping verifies exact requester IDs, validated
PCIe-to-PCI bridge bus-range aliases, and x2APIC extended destinations when
the unit advertises EIM. Retired IRTE indices are recycled only on the PCI
provider's authenticated source-quiescence proof; unproven releases stay
permanently invalid.
Rebuild the loader, kernel and PCI provider together.

The console mirror and video-console attach helpers are fork additions in
`osfmk/console/serial_console.c` and `osfmk/console/video_console.c`; their
symbols are exported through `config/IOKit.exports` because KXLD only permits
third-party kexts to depend on Apple's public KPI interfaces.
The pinned fork also includes the linear GOP text-console selection
(`pear_gop_console=1`) and the exported
`pear_video_console_uses_gop()` ownership query. These changes are carried
in the submodule rather than duplicated as local patches. The PC console
keyboard is likewise implemented in the XNU fork under `osfmk/i386`, using
ACPI FADT detection, IOAPIC IRQ1 delivery and the existing BSD console input
thread. The same fork owns MADT source overrides, shared PCI INTx filters and
opt-in fixed-event SCI delivery; these changes require the matching kernel
and loader/kext build.

## Current state

The Linux portability series applies to the pearOS XNU fork. The first five
patches were imported from
[`Allenwdk/xnu-linux-toolchain`](https://github.com/Allenwdk/xnu-linux-toolchain)
at commit `961412e84745aa1a4c9a8183b583cbb6c7c95ba5` and verified on 2026-12-11.

| File | Upstream name | Change |
| --- | --- | --- |
| `0001-linux-host-tools.patch` | `linux-host-tools.patch` | Finds `XCRUN`, `PAX`, `PLUTIL` and `HOST_CODESIGN` through `PATH`; adds host-compat flags; runs `doconf` with the host `tcsh`; drops hard-coded `/usr/sbin/sysctl`. **Rebased** for the new `doconf` argument list. |
| `0002-portable-kalloc-type-builtins.patch` | `portable-kalloc-type-builtins.patch` | Replaces Apple-clang-only `__builtin_xnu_type_*` with a conservative fallback. |
| `0003-llvm-clang-arm64-crypto-asm.patch` | `llvm-clang-arm64-crypto-asm.patch` | Selects `qN` or `vN.4s` assembler syntax by parser capability. |
| `0004-iig-method-forwarders.patch` | `iig-method-forwarders.patch` | Hand-written forwarders for methods the Python `iig` does not generate. |
| `0005-linux-link-shims.patch` | `linux-link-shims.patch` | PGO hooks, `__cxa_atexit`, and old VM test API names. **Rebased** for the new `osfmk/conf/files` VM source list. |
| `0006-clang-portable-bit-scan-builtins.patch` | pearOS | Uses width-specific bit-scan builtins with explicit zero handling so the fork builds with the Clang versions provided by Ubuntu 24.04. |

The two rebases are context-only changes: `conf/Makefile` gained
`$(PLATFORM_FOR_CONFIG)` and `$(DOCONF_*)` arguments, and `osfmk/conf/files`
gained `vm_upl.c` and the `vm_sanitize*` sources. The design of each patch is
unchanged.

Kernel changes that used to live here as patches `0006`-`0010` (TSC bus ratio
guard, kalloc type parsing for a bare kernel, the built-in crypto RNG
fallbacks, the PRNG ordering fix, `PearPlatformExpert`, `PearCPU`, the
in-kernel pthread provider, the provider-less code-signing configuration and
`CONFIG_KXLD`) are now **committed on the fork's `pearos` branch**. Their
rationale is in the commit message and in `docs/`:

| Topic | Document |
| --- | --- |
| Platform expert and CPU bring-up | `docs/X86-CPU-BRINGUP.md` |
| pthread provider | `docs/PTHREAD-PROVIDER.md` |
| Code signing without AMFI/Image4 | `docs/CODE-SIGNING-NO-KEXT.md` |
| Kext support | `docs/KEXT-SUPPORT.md` |

## Long-term workflow

1. ~~Create/fork `apple-oss-distributions/xnu` under the pearOS organisation.~~
   Done: `Deadly-Signal/xnu`, branch `pearos`.
2. ~~Create a `pearos` branch from tag `xnu-12377.121.6`.~~ Done.
3. Commit kernel modifications there, one logical change per commit, each
   signed off (`git commit -s`). The first bring-up commit is already there.
4. ~~Point the `xnu` submodule at the fork and pin the branch commit.~~ Done:
   `.gitmodules` names the fork and the gitlink is the branch head.
5. Keep this directory only for patches that are not yet upstreamed to the
   fork, or for experiments. The Linux-portability patches (`0001`-`0005`)
   stay because the build applies them at build time rather than committing
   them to the branch.

## Patch rules

- One concern per patch; do not mix formatting and behaviour.
- Include the upstream context and a short rationale.
- Keep Apple copyright/license headers. Patches to XNU are **APSL 2.0**.
- Name patches `NNNN-short-description.patch` (ordered).
- Test the whole series with `git apply` against the pinned tag before
  committing a patch.
- Record the source commit of any imported third-party patch.
- Never add Apple SDK/KDK files or Apple binaries.

## Applying

From the repository root, against a clean `xnu/`:

```sh
for p in patches/xnu/*.patch; do
    git -C xnu apply "$(pwd)/$p" || break
done
```

`git -C` changes the working directory for the patch lookup, so pass an
absolute path (or `cd xnu` first). To undo in a scratch tree:

```sh
git -C xnu checkout -- .
git -C xnu clean -fdq
```

Do not run that if you have uncommitted kernel work you care about.
