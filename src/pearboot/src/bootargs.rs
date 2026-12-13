// SPDX-License-Identifier: MIT

//! The XNU `boot_args` v2 block.
//!
//! The field offsets below are taken from
//! `xnu/pexpert/pexpert/i386/boot.h` and asserted at compile time. The block is
//! exactly 4096 bytes; pearBoot writes it with offset-typed accessors instead of
//! a packed struct so nothing depends on Rust struct layout.

use core::mem::size_of;

use crate::video::Framebuffer;

pub const BOOT_ARGS_SIZE: usize = 4096;
pub const BOOT_LINE_LENGTH: usize = 1024;
pub const BOOT_ARGS_VERSION: u16 = 2;
/// A non-slid `mach_kernel` boot: `KC_hdrs_vaddr` stays zero, so `vstart()`
/// skips the kernel-collection slide path.
pub const BOOT_ARGS_REVISION: u16 = 0;
pub const EFI_MODE_64: u8 = 64;

// Field offsets, matching the C structure.
const OFF_REVISION: usize = 0;
const OFF_VERSION: usize = 2;
const OFF_EFI_MODE: usize = 4;
const OFF_CMDLINE: usize = 8;
const OFF_MEMORY_MAP: usize = 1032;
const OFF_MEMORY_MAP_SIZE: usize = 1036;
const OFF_MEMORY_MAP_DESC_SIZE: usize = 1040;
const OFF_MEMORY_MAP_DESC_VERSION: usize = 1044;
const OFF_VIDEO_V1: usize = 1048;
const OFF_DEVICE_TREE: usize = 1072;
const OFF_DEVICE_TREE_LENGTH: usize = 1076;
const OFF_KADDR: usize = 1080;
const OFF_KSIZE: usize = 1084;
const OFF_EFI_RUNTIME_PAGE_START: usize = 1088;
const OFF_EFI_RUNTIME_PAGE_COUNT: usize = 1092;
const OFF_EFI_RUNTIME_VIRTUAL_PAGE_START: usize = 1096;
const OFF_EFI_SYSTEM_TABLE: usize = 1104;
const OFF_KSLIDE: usize = 1108;
const OFF_PHYSICAL_MEMORY_SIZE: usize = 1144;
const OFF_FSB_FREQUENCY: usize = 1152;
const OFF_KC_HDRS_VADDR: usize = 1256;

#[derive(Clone)]
pub struct BootArgs {
    bytes: [u8; BOOT_ARGS_SIZE],
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    CommandLineTooLong,
}

impl Default for BootArgs {
    fn default() -> Self {
        Self::new()
    }
}

impl BootArgs {
    pub fn new() -> Self {
        let mut bytes = [0u8; BOOT_ARGS_SIZE];
        bytes[OFF_REVISION..OFF_REVISION + 2].copy_from_slice(&BOOT_ARGS_REVISION.to_le_bytes());
        bytes[OFF_VERSION..OFF_VERSION + 2].copy_from_slice(&BOOT_ARGS_VERSION.to_le_bytes());
        bytes[OFF_EFI_MODE] = EFI_MODE_64;
        Self { bytes }
    }

    pub fn as_bytes(&self) -> &[u8; BOOT_ARGS_SIZE] {
        &self.bytes
    }

    pub fn as_bytes_mut(&mut self) -> &mut [u8; BOOT_ARGS_SIZE] {
        &mut self.bytes
    }

    pub fn command_line(&mut self, line: &[u8]) -> Result<(), Error> {
        if line.len() + 1 > BOOT_LINE_LENGTH {
            return Err(Error::CommandLineTooLong);
        }
        self.bytes[OFF_CMDLINE..OFF_CMDLINE + BOOT_LINE_LENGTH].fill(0);
        self.bytes[OFF_CMDLINE..OFF_CMDLINE + line.len()].copy_from_slice(line);
        Ok(())
    }

    pub fn set_memory_map(
        &mut self,
        addr: u32,
        size: u32,
        descriptor_size: u32,
        descriptor_version: u32,
    ) {
        put_u32(&mut self.bytes, OFF_MEMORY_MAP, addr);
        put_u32(&mut self.bytes, OFF_MEMORY_MAP_SIZE, size);
        put_u32(&mut self.bytes, OFF_MEMORY_MAP_DESC_SIZE, descriptor_size);
        put_u32(
            &mut self.bytes,
            OFF_MEMORY_MAP_DESC_VERSION,
            descriptor_version,
        );
    }

    /// Set the v2 `Boot_VideoV1` fields in their reserved 24-byte slot.
    pub fn set_video_v1(&mut self, framebuffer: Framebuffer) {
        let off = OFF_VIDEO_V1;
        put_u32(&mut self.bytes, off, framebuffer.base as u32);
        put_u32(&mut self.bytes, off + 4, 1); // GRAPHICS_MODE
        put_u32(&mut self.bytes, off + 8, framebuffer.row_bytes());
        put_u32(&mut self.bytes, off + 12, framebuffer.width);
        put_u32(&mut self.bytes, off + 16, framebuffer.height);
        put_u32(&mut self.bytes, off + 20, 32);
    }

    pub fn video_v1(&self) -> [u32; 6] {
        let off = OFF_VIDEO_V1;
        core::array::from_fn(|i| get_u32(&self.bytes, off + i * 4))
    }

    pub fn set_device_tree(&mut self, addr: u32, length: u32) {
        put_u32(&mut self.bytes, OFF_DEVICE_TREE, addr);
        put_u32(&mut self.bytes, OFF_DEVICE_TREE_LENGTH, length);
    }

    /// Physical kernel range. XNU derives `physfree` as `align_up(kaddr + ksize)`,
    /// so this must cover every byte pearBoot used, not only the Mach-O segments.
    pub fn set_kernel_range(&mut self, kaddr: u32, ksize: u32) {
        put_u32(&mut self.bytes, OFF_KADDR, kaddr);
        put_u32(&mut self.bytes, OFF_KSIZE, ksize);
    }

    pub fn set_efi_runtime_pages(&mut self, first_page: u32, page_count: u32) {
        put_u32(&mut self.bytes, OFF_EFI_RUNTIME_PAGE_START, first_page);
        put_u32(&mut self.bytes, OFF_EFI_RUNTIME_PAGE_COUNT, page_count);
    }

    /// Virtual page number of the first defragmented runtime page.
    pub fn set_efi_runtime_virtual_page(&mut self, first_page: u64) {
        put_u64(
            &mut self.bytes,
            OFF_EFI_RUNTIME_VIRTUAL_PAGE_START,
            first_page,
        );
    }

    pub fn set_efi_system_table(&mut self, addr: u32) {
        put_u32(&mut self.bytes, OFF_EFI_SYSTEM_TABLE, addr);
    }

    pub fn set_kslide(&mut self, slide: u32) {
        put_u32(&mut self.bytes, OFF_KSLIDE, slide);
    }

    pub fn set_physical_memory_size(&mut self, size: u64) {
        put_u64(&mut self.bytes, OFF_PHYSICAL_MEMORY_SIZE, size);
    }

    pub fn set_fsb_frequency(&mut self, hz: u64) {
        put_u64(&mut self.bytes, OFF_FSB_FREQUENCY, hz);
    }

    /// `KC_hdrs_vaddr`; left at zero for a bare `mach_kernel` boot.
    pub fn set_kc_hdrs_vaddr(&mut self, addr: u64) {
        put_u64(&mut self.bytes, OFF_KC_HDRS_VADDR, addr);
    }

    pub fn revision(&self) -> u16 {
        get_u16(&self.bytes, OFF_REVISION)
    }

    pub fn version(&self) -> u16 {
        get_u16(&self.bytes, OFF_VERSION)
    }

    pub fn efi_mode(&self) -> u8 {
        self.bytes[OFF_EFI_MODE]
    }

    pub fn command_line_bytes(&self) -> &[u8] {
        &self.bytes[OFF_CMDLINE..OFF_CMDLINE + BOOT_LINE_LENGTH]
    }

    pub fn memory_map(&self) -> (u32, u32, u32, u32) {
        (
            get_u32(&self.bytes, OFF_MEMORY_MAP),
            get_u32(&self.bytes, OFF_MEMORY_MAP_SIZE),
            get_u32(&self.bytes, OFF_MEMORY_MAP_DESC_SIZE),
            get_u32(&self.bytes, OFF_MEMORY_MAP_DESC_VERSION),
        )
    }

    pub fn device_tree(&self) -> (u32, u32) {
        (
            get_u32(&self.bytes, OFF_DEVICE_TREE),
            get_u32(&self.bytes, OFF_DEVICE_TREE_LENGTH),
        )
    }

    pub fn kernel_range(&self) -> (u32, u32) {
        (
            get_u32(&self.bytes, OFF_KADDR),
            get_u32(&self.bytes, OFF_KSIZE),
        )
    }
}

fn put_u32(buf: &mut [u8], off: usize, v: u32) {
    buf[off..off + 4].copy_from_slice(&v.to_le_bytes());
}

fn put_u64(buf: &mut [u8], off: usize, v: u64) {
    buf[off..off + 8].copy_from_slice(&v.to_le_bytes());
}

fn get_u16(buf: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([buf[off], buf[off + 1]])
}

fn get_u32(buf: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]])
}

// Layout guards: these fail the build if the XNU header ever shifts.
const _: () = assert!(size_of::<BootArgs>() == BOOT_ARGS_SIZE);
const _: () = assert!(OFF_CMDLINE + BOOT_LINE_LENGTH == OFF_MEMORY_MAP);
const _: () = assert!(OFF_MEMORY_MAP + 4 == OFF_MEMORY_MAP_SIZE);
const _: () = assert!(OFF_MEMORY_MAP_SIZE + 4 == OFF_MEMORY_MAP_DESC_SIZE);
const _: () = assert!(OFF_MEMORY_MAP_DESC_SIZE + 4 == OFF_MEMORY_MAP_DESC_VERSION);
const _: () = assert!(OFF_MEMORY_MAP_DESC_VERSION + 4 + 24 == OFF_DEVICE_TREE); // Boot_VideoV1
const _: () = assert!(OFF_DEVICE_TREE + 4 == OFF_DEVICE_TREE_LENGTH);
const _: () = assert!(OFF_DEVICE_TREE_LENGTH + 4 == OFF_KADDR);
const _: () = assert!(OFF_KADDR + 4 == OFF_KSIZE);
const _: () = assert!(OFF_KSIZE + 4 == OFF_EFI_RUNTIME_PAGE_START);
const _: () = assert!(OFF_EFI_RUNTIME_PAGE_START + 4 == OFF_EFI_RUNTIME_PAGE_COUNT);
const _: () = assert!(OFF_EFI_RUNTIME_PAGE_COUNT + 4 == OFF_EFI_RUNTIME_VIRTUAL_PAGE_START);
const _: () = assert!(OFF_EFI_RUNTIME_VIRTUAL_PAGE_START + 8 == OFF_EFI_SYSTEM_TABLE);
const _: () = assert!(OFF_EFI_SYSTEM_TABLE + 4 == OFF_KSLIDE);
const _: () = assert!(OFF_PHYSICAL_MEMORY_SIZE + 8 == OFF_FSB_FREQUENCY);
const _: () = assert!(OFF_KC_HDRS_VADDR + 8 == 1264); // arvRootHashStart
