# Licensing

pearOS XNU Edition combines code under two licenses, plus third-party
components under their own terms.

## The split

| Path | License | Notes |
| --- | --- | --- |
| `src/`, `scripts/`, `tests/`, `docs/`, top-level files | **MIT** | Original project code. See `LICENSE`. |
| `xnu/` | **APSL 2.0** | Apple's XNU source. See `xnu/APPLE_LICENSE` and `LICENSES/APSL-2.0.txt`. |
| `patches/xnu/*` | **APSL 2.0** | Derivatives of XNU. Keep Apple's notices. |
| Code imported from pearOS BSD | **BSD-2-Clause** | MIT-compatible; keep the original copyright notice. |
| External toolchain, cctools, MIG, libdispatch, lzfse | their own licenses | Do not vendor without recording the license. |
| `third_party/trustcache/` | **APSL 2.0** | XNU's `EXTERNAL_HEADERS/TrustCache` from Apple, needed by the kernel build. |
| `third_party/IOStorageFamily/` | **APSL 2.0** | Apple's I/O Kit storage family (`IOStorageFamily-337.100.1`), built as a booter kext. See its `APPLE_LICENSE`. |
| `third_party/puredarwin-ext4/` | **BSD-2-Clause** | PureDarwin's ext4 kext, built as a booter kext. See its `LICENSE.txt`. |
| `third_party/pearOS-d/` | **BSD-2-Clause** | pearOS's daemons (launchd and friends), vendored without history. See its `LICENSE` and `README.pearos.md`. |
| `third_party/xnu-sdk-shims/` | **MIT** | Small compatibility headers for KDK-private interfaces (and `TargetConditionals.h`) with no open-source release. |
| `src/pearboot/` Rust crate `r-efi` 5.3.0 | **MIT OR Apache-2.0 OR LGPL-2.1-or-later** | UEFI protocol/table definitions only; pinned in `Cargo.lock`. See `LICENSES/r-efi-5.3.0.txt`. pearBoot is MIT. |
| `src/pearboot/` Rust crate `acpi` 6.1.1 and its transitive dependencies | **MIT option** | [rust-osdev/acpi](https://github.com/rust-osdev/acpi), pre-boot interpreter; vendored release 6.1.1 in `third_party/rust-acpi/` with local bounds and operation-region changes; other registry dependencies are pinned in `Cargo.lock`. MIT license texts in `LICENSES/pearboot-aml.txt`. Not linked into XNU. |

The rule from the project brief is: **dual license, with APSL 2.0 for XNU
alone**. MIT covers this project's original work; APSL covers Apple's kernel and
patches to it.

## Apple Public Source License 2.0

APSL 2.0 is a source-available license with patent and trademark terms. In
practice, for this project:

- Keep Apple's copyright and license notices in `xnu/` and in any patch that
  contains Apple code.
- Do not relicense XNU or APSL-derived patches as MIT.
- APSL 2.0 is not GPL-compatible. Do not import GPL-only code into the kernel
  side. Userspace components can have their own licenses, but keep the boundary
  visible (separate directories, separate binaries where possible).
- Apple trademarks (macOS, Darwin, XNU, etc.) belong to Apple. This project is
  not affiliated with or endorsed by Apple. Do not use Apple branding to imply
  endorsement.

## No Apple binaries

The repository, release images and CI artifacts must not contain:

- Apple frameworks, libraries, fonts or applications;
- a macOS system disk or kernelcache extracted from an IPSW;
- Apple SDK/KDK files.

`macdeps`-style scripts may copy files from a user's own Mac for local
experimentation, but those files must stay local and uncommitted. Builds must
work from open components; a user-supplied disk is optional.

The real userland follows the same rule. dyld, libSystem, libobjc, libc++ and
the shells are Apple-licensed and are **not** committed:
`scripts/fetch-puredarwin-userland.sh` substitutes them from PureDarwin's binary
cache into the root image at build time. What is committed is the script and the
store-path record, so the image is reproducible without shipping Apple binaries.

## Third-party components

`NOTICE` at the repository root indexes external source trees and the license
texts retained beside them.

Before importing a component, record:

1. the upstream repository and commit;
2. the license and copyright notice;
3. whether it is linked into the kernel side or the userspace side;
4. any patent or trademark restrictions.

Add a `LICENSES/<name>.txt` and a row to this table. `docs/README.md` lists the
main upstream projects used for research.

## Developer Certificate of Origin (DCO)

Every commit must be signed off:

```sh
git commit -s -m "your message"
```

This adds:

```
Signed-off-by: Your Name <you@example.com>
```

The sign-off certifies the [Developer Certificate of Origin](https://developercertificate.org/):
you have the right to submit the contribution under the project's license.
Never add a sign-off for someone else. CI should reject commits without a
matching `Signed-off-by` line (see
[todo.md](../todo.md#phase-0--project-infrastructure)).

Because the kernel submodule is APSL 2.0, sign-offs on changes to `xnu/` or
`patches/xnu/` certify contribution under APSL 2.0. Sign-offs on everything
else certify contribution under MIT.

## SPDX headers

New source files should carry an SPDX identifier:

```c
/* SPDX-License-Identifier: MIT */
```

Kernel-side files and patches:

```c
/* SPDX-License-Identifier: APSL-2.0 */
```

Do not add SPDX headers to files copied from upstream if that would contradict
the upstream file; keep the upstream notice instead.
