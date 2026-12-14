// SPDX-License-Identifier: MIT

//! Physical layout of the booter kext payloads and the RAM-disk root image.
//!
//! Everything here is arithmetic on byte ranges: where each blob lands inside
//! the structures tail pearBoot reserves, how much space that needs, and the
//! `/chosen/memory-map` entries that describe it. It is deliberately free of
//! UEFI and `unsafe` so the layout can be checked on the host.
//!
//! Two properties of the XNU side drive the layout:
//!
//! - `_BooterKextFileInfo` holds **32-bit** physical addresses, so a kext's
//!   Info.plist, executable and bundle path all have to sit below 4 GiB, and
//!   the descriptor gets a page of its own.
//! - the `RAMDisk` property is two **64-bit** fields (`uintptr_t[2]`), a base
//!   and a size that `mdevadd()` shifts right by 12, so both must be page
//!   aligned.

/// Page size the layout is computed against. XNU's `mdevadd()` shifts the RAM
/// disk's base and size right by 12, so this is not a tuning knob.
pub const PAGE_SIZE: u64 = 4096;

/// Round a byte count up to whole pages.
///
/// Deliberately not `div_ceil`: this must stay `const` (it is used to compute a
/// static reservation size) and written so a zero page count cannot slip in.
#[allow(clippy::manual_div_ceil)]
pub const fn page_align_up(value: u64) -> u64 {
    (value + PAGE_SIZE - 1) / PAGE_SIZE * PAGE_SIZE
}

/// A placed byte range inside the reserved tail.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct BlobRange {
    pub paddr: u32,
    pub length: u32,
}

/// One placed kext: the three blob ranges the kernel reads and the page holding
/// its `_BooterKextFileInfo`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KextPayload {
    /// Everything above the reserved tail, so callers can detect overruns.
    pub end: u64,
    pub info: BlobRange,
    pub exec: BlobRange,
    pub bundle_path: BlobRange,
    pub file_info_page: u64,
}

/// Ceiling on booter kext bundles the loader can publish. The kernel reads
/// `Driver-*` in property order, so a limit only bounds the loader's buffers.
pub const MAX_BOOTER_KEXTS: usize = 16;

/// A whole plan: the placed kexts followed, optionally, by the RAM disk.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PayloadPlan {
    pub kexts: [Option<KextPayload>; MAX_BOOTER_KEXTS],
    pub ramdisk: Option<BlobRange>,
}

impl PayloadPlan {
    /// How many kexts were placed, which is also how many `Driver-*` entries
    /// the memory map needs.
    pub fn kext_count(&self) -> usize {
        self.kexts.iter().filter(|k| k.is_some()).count()
    }

    /// Total `/chosen/memory-map` entries this plan needs.
    pub fn entry_count(&self) -> usize {
        self.kext_count() + usize::from(self.ramdisk.is_some())
    }

    /// The span this plan occupies above its base.
    ///
    /// Equal to [`reserved_bytes`] for the same inputs, which is what lets the
    /// loader reserve space from lengths alone and then check the plan against
    /// the address it actually got.
    pub fn reserved_bytes(&self) -> u64 {
        let mut cursor = 0u64;
        for kext in self.kexts.iter().flatten() {
            cursor += kext.info.length as u64
                + kext.exec.length as u64
                + kext.bundle_path.length as u64;
            cursor = page_align_up(cursor) + PAGE_SIZE;
        }
        if let Some(ramdisk) = self.ramdisk {
            cursor = page_align_up(cursor) + ramdisk.length as u64;
        }
        cursor
    }
}

/// Place the booter kext payloads, then the RAM-disk image, inside `base`.
///
/// The ranges are laid out back to back with each `_BooterKextFileInfo` on its
/// own page, so a longer file name or image moves only the ranges after it and
/// the plan stays deterministic. Returning `None` means the payload did not fit
/// above `base` and below `limit`, or a blob ends above the 32-bit physical
/// range the kext descriptor can name.
pub fn plan(
    base: u64,
    limit: u64,
    kexts: &[(&[u8], &[u8], &[u8])],
    ramdisk: &[u8],
) -> Option<PayloadPlan> {
    if base >= limit || base >= u32::MAX as u64 || kexts.len() > MAX_BOOTER_KEXTS {
        return None;
    }

    let mut out = PayloadPlan {
        kexts: [None; MAX_BOOTER_KEXTS],
        ramdisk: None,
    };
    let mut cursor = base;

    for (index, (info, exec, path)) in kexts.iter().enumerate() {
        let (info_len, exec_len, path_len) =
            (info.len() as u64, exec.len() as u64, path.len() as u64);
        let info_paddr = cursor;
        let exec_paddr = info_paddr + info_len;
        let bundle_paddr = exec_paddr + exec_len;
        let file_info_page = page_align_up(bundle_paddr + path_len);
        cursor = file_info_page + PAGE_SIZE;

        if cursor > limit || file_info_page > u32::MAX as u64 {
            return None;
        }

        out.kexts[index] = Some(KextPayload {
            end: cursor,
            info: BlobRange {
                paddr: info_paddr as u32,
                length: info_len as u32,
            },
            exec: BlobRange {
                paddr: exec_paddr as u32,
                length: exec_len as u32,
            },
            bundle_path: BlobRange {
                paddr: bundle_paddr as u32,
                length: path_len as u32,
            },
            file_info_page,
        });
    }

    if !ramdisk.is_empty() {
        // `mdevadd()` shifts both fields right by 12, so the base and the size
        // each have to be a whole number of pages.
        let paddr = page_align_up(cursor);
        let length = page_align_up(ramdisk.len() as u64);
        let end = paddr + length;
        if end > limit || paddr > u32::MAX as u64 {
            return None;
        }
        out.ramdisk = Some(BlobRange {
            paddr: paddr as u32,
            length: length as u32,
        });
    }

    Some(out)
}

/// Total reserved bytes for a payload set, computable from lengths alone.
///
/// This is the span the payload occupies above its own base; the caller adds
/// whatever separates the payload from the previous structure (on pearBoot
/// that is the page `boot_args` lives in). It mirrors [`PayloadPlan::reserved_bytes`]
/// exactly, so a plan whose length differs from this is a bug in one of them.
pub const fn reservation_bytes(kexts: &[(&[u8], &[u8], &[u8])], ramdisk: &[u8]) -> u64 {
    let mut cursor = 0u64;
    let mut i = 0;
    while i < kexts.len() {
        let (info, exec, path) = kexts[i];
        cursor += info.len() as u64 + exec.len() as u64 + path.len() as u64;
        cursor = page_align_up(cursor) + PAGE_SIZE;
        i += 1;
    }
    if !ramdisk.is_empty() {
        cursor = page_align_up(cursor) + page_align_up(ramdisk.len() as u64);
    }
    cursor
}
