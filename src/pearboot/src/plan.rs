// SPDX-License-Identifier: MIT

//! Physical-memory planning for a bare `mach_kernel` boot.
//!
//! XNU's `pstart` runs with paging off and expects the Mach-O at the *low*
//! physical addresses derived from its link-time addresses: `pstart` lives at
//! `0xffffff8000101000`, so it must be copied to `0x00101000`. GRUB does this
//! by masking every `vmaddr` with `0x0fffffff`; pearBoot does the same and
//! allocates one contiguous run starting at the lowest masked segment.
//!
//! ```text
//! 0x00100000  __HIB        (pstart at 0x00101000)
//! 0x00200000  __TEXT       (2 MiB aligned, KERNEL_BASE_OFFSET + __TEXT)
//! ...         __DATA, __DATA_CONST, __KLDDATA, __VECTORS, __KLD, ...
//! 0x018dc000  end of segments -> boot_args, device tree, memory map, stack
//! ```
//!
//! `kaddr`/`ksize` describe the whole run, because XNU derives `physfree` as
//! `align_up(kaddr + ksize)` and then gives all memory beyond it to the VM.

use crate::macho::{MachO, Segment};
use crate::PAGE_SIZE;

/// Mask applied to Mach-O `vmaddr` values to obtain the physical load address.
pub const PHYS_MASK: u64 = 0x0fff_ffff;

/// Room reserved after the segment run for pearBoot's own structures.
pub const BOOT_STRUCT_PAGES: u64 = 24;
/// Maximum size pearBoot reserves for the UEFI memory-map copy.
pub const MAP_MAX_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    AddressTooHigh,
    EmptyImage,
    UnalignedPage,
}

#[derive(Debug, Clone, Copy)]
pub struct SegmentPlacement {
    pub name: [u8; 16],
    pub source_offset: u64,
    pub source_len: u64,
    pub dst_phys: u64,
    pub mem_size: u64,
}

pub const MAX_SEGMENTS: usize = 16;

#[derive(Debug)]
pub struct Layout {
    pub base: u64,
    pub kernel_end: u64,
    /// Where `boot_args` goes (page aligned).
    pub bootargs: u64,
    /// Start of the reserved booter-payload area after the boot-args page.
    pub booter_payload: u64,
    /// Where the flattened device tree goes (page aligned).
    pub devtree: u64,
    /// Where the UEFI memory-map copy goes (page aligned).
    pub memory_map: u64,
    /// Where the copied EFI system/runtime/configuration tables go.
    pub efi_tables: u64,
    /// Where the self-contained 32-bit hand-off stub is copied (page aligned).
    pub stub: u64,
    /// Top of the 32-bit stack handed to `pstart` (page aligned).
    pub stack_top: u64,
    /// Total run covered by `kaddr`/`ksize`, page aligned.
    pub total_size: u64,
    pub entry_phys: u64,
    pub placements: [Option<SegmentPlacement>; MAX_SEGMENTS],
    pub nplacements: usize,
}

impl Layout {
    pub fn placements(&self) -> impl Iterator<Item = &SegmentPlacement> {
        self.placements[..self.nplacements]
            .iter()
            .map(|p| p.as_ref().expect("placement"))
    }
}

pub fn page_align_up(v: u64) -> u64 {
    (v + PAGE_SIZE - 1) & !(PAGE_SIZE - 1)
}

/// Compute the segment run and the addresses pearBoot will hand to XNU.
///
/// `booter_payload_size` and `memory_map_size` are the sizes of the structures
/// placed after the boot-args page; each is rounded up to a page. Keeping
/// payloads in their own range prevents an executable kext from overlapping the
/// device tree.
///
/// The device tree follows the payload, so it needs no place of its own here;
/// callers reserve its maximum by making `booter_payload_size` cover it.
pub fn plan(
    macho: &MachO<'_>,
    booter_payload_size: u64,
    _devtree_size: u64,
    memory_map_size: u64,
) -> Result<Layout, Error> {
    let mut start = u64::MAX;
    let mut end = 0u64;

    for seg in macho.segments() {
        if seg.vmsize == 0 {
            continue;
        }
        let base = seg.vmaddr & PHYS_MASK;
        let top = base.checked_add(seg.vmsize).ok_or(Error::AddressTooHigh)?;
        if base & (PAGE_SIZE - 1) != 0 {
            return Err(Error::UnalignedPage);
        }
        start = start.min(base);
        end = end.max(top);
    }
    if start == u64::MAX || end <= start {
        return Err(Error::EmptyImage);
    }
    if end > PHYS_MASK {
        return Err(Error::AddressTooHigh);
    }

    // __HIB must sit page-aligned below the 2 MiB-aligned __TEXT base. This is
    // what `pstart`'s initial layout comment requires.
    let hib = macho
        .segments()
        .find(|s| s.name_str() == "__HIB")
        .ok_or(Error::EmptyImage)?;
    if (hib.vmaddr & PHYS_MASK) != start {
        return Err(Error::UnalignedPage);
    }

    let kernel_end = page_align_up(end);
    let bootargs = kernel_end;
    let booter_payload = bootargs + PAGE_SIZE;
    let devtree = booter_payload + page_align_up(booter_payload_size.max(1));
    let memory_map = devtree + page_align_up(memory_map_size.max(MAP_MAX_BYTES).max(1));
    let efi_tables = memory_map + page_align_up(MAP_MAX_BYTES.max(1));
    let stub = efi_tables + PAGE_SIZE;
    let stack_top = stub + BOOT_STRUCT_PAGES * PAGE_SIZE;
    let total_size = stack_top - start;

    let mut placements = [None; MAX_SEGMENTS];
    let mut nplacements = 0usize;
    for seg in macho.segments() {
        if seg.vmsize == 0 {
            continue;
        }
        if nplacements == MAX_SEGMENTS {
            return Err(Error::AddressTooHigh);
        }
        let dst = seg.vmaddr & PHYS_MASK;
        placements[nplacements] = Some(SegmentPlacement {
            name: seg.name,
            source_offset: seg.fileoff,
            source_len: seg.filesize.min(seg.vmsize),
            dst_phys: dst,
            mem_size: seg.vmsize,
        });
        nplacements += 1;
    }

    Ok(Layout {
        base: start,
        kernel_end,
        bootargs,
        booter_payload,
        devtree,
        memory_map,
        efi_tables,
        stub,
        stack_top,
        total_size,
        entry_phys: macho.entry & PHYS_MASK,
        placements,
        nplacements,
    })
}

/// The physical address the loader copies a segment to, given the run base.
pub fn segment_destination(seg: &Segment) -> u64 {
    seg.vmaddr & PHYS_MASK
}
