// SPDX-License-Identifier: MIT

//! pearBoot — minimal UEFI loader for the XNU x86_64 kernel.
//!
//! It embeds the `mach_kernel` Mach-O at build time, copies each segment to the
//! low physical address `pstart` expects, builds the 4096-byte `boot_args` v2
//! block and a minimal XNU device tree, exits boot services and enters 32-bit
//! protected mode at `pstart`.
//!
//! This build deliberately stops before the first QEMU boot test.

#![no_std]
#![no_main]

mod arch;

use core::panic::PanicInfo;
use r_efi::efi;
use r_efi::protocols::simple_text_output;

use pearboot_core::bootargs::{self, BootArgs};
use pearboot_core::devtree::{self, ConfigTable};
use pearboot_core::macho::MachO;
use pearboot_core::plan;

/// The kernel artifact copied into `OUT_DIR` by `build.rs`.
static KERNEL: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/xnu_kernel.bin"));

const FSB_FREQUENCY: u64 = 100_000_000;
const CMDLINE: &[u8] = b"-v keepsyms=1 debug=0x144";
const DEVICE_TREE_MAX: usize = 16 * 1024;
const MAX_CONFIG_TABLES: usize = 16;
const MAP_BUFFER_BYTES: u64 = plan::MAP_MAX_BYTES;

// ---------------------------------------------------------------------------
// Logging (no allocation)
// ---------------------------------------------------------------------------

unsafe fn outb(port: u16, value: u8) {
    core::arch::asm!("out dx, al", in("dx") port, in("al") value, options(nomem, nostack));
}

unsafe fn inb(port: u16) -> u8 {
    let value: u8;
    core::arch::asm!("in al, dx", out("al") value, in("dx") port, options(nomem, nostack));
    value
}

/// Polled COM1 output, so a serial log exists even before ConOut is usable.
fn serial_write(s: &str) {
    for &byte in s.as_bytes() {
        if byte == b'\n' {
            unsafe {
                while inb(0x3f8 + 5) & 0x20 == 0 {}
                outb(0x3f8, b'\r');
            }
        }
        unsafe {
            while inb(0x3f8 + 5) & 0x20 == 0 {}
            outb(0x3f8, byte);
        }
    }
}

struct Console {
    out: *mut simple_text_output::Protocol,
}

impl Console {
    fn puts(&self, s: &str) {
        serial_write(s);
        if self.out.is_null() {
            return;
        }
        let mut buf = [0u16; 256];
        let mut n = 0usize;
        for ch in s.chars() {
            if n + 1 >= buf.len() {
                break;
            }
            buf[n] = ch as u16;
            n += 1;
        }
        buf[n] = 0;
        // SAFETY: `out` is the firmware's Simple Text Output protocol and `buf`
        // is NUL terminated.
        unsafe {
            ((*self.out).output_string)(self.out, buf.as_mut_ptr());
        }
    }

    fn hex(&self, label: &str, value: u64) {
        self.puts(label);
        self.puts("0x");
        let mut buf = [0u8; 16];
        let mut n = 16;
        let mut v = value;
        loop {
            n -= 1;
            buf[n] = b"0123456789abcdef"[(v & 0xf) as usize];
            v >>= 4;
            if v == 0 {
                break;
            }
        }
        // SAFETY: the buffer only contains ASCII digits.
        self.puts(core::str::from_utf8(&buf[n..]).unwrap_or("?"));
        self.puts("\n");
    }
}

// ---------------------------------------------------------------------------
// UEFI helpers
// ---------------------------------------------------------------------------

fn is_error(status: efi::Status) -> bool {
    status.is_error()
}

fn alloc_pages_at(
    bs: &mut efi::BootServices,
    phys: u64,
    pages: u64,
    mem_type: efi::MemoryType,
) -> Result<u64, efi::Status> {
    let mut addr = phys;
    // SAFETY: `bs` is the firmware boot-services table; `addr` is a valid
    // out-parameter for AllocatePages.
    let status = (bs.allocate_pages)(efi::ALLOCATE_ADDRESS, mem_type, pages as usize, &mut addr);
    if is_error(status) {
        Err(status)
    } else {
        Ok(addr)
    }
}

/// Returns `(map_size, map_key, descriptor_size, descriptor_version)`.
fn get_memory_map(
    bs: &mut efi::BootServices,
    buffer: *mut u8,
    capacity: usize,
) -> Result<(usize, usize, usize, u32), efi::Status> {
    let mut size = capacity;
    let mut key = 0usize;
    let mut desc_size = 0usize;
    let mut desc_version = 0u32;
    // SAFETY: `buffer` has `capacity` writable bytes; all other pointers are
    // valid out-parameters.
    let status = (bs.get_memory_map)(
        &mut size,
        buffer as *mut efi::MemoryDescriptor,
        &mut key,
        &mut desc_size,
        &mut desc_version,
    );
    if is_error(status) {
        Err(status)
    } else {
        Ok((size, key, desc_size, desc_version))
    }
}

fn memory_total(bs: &mut efi::BootServices, buffer: *mut u8, size: usize, desc_size: usize) -> u64 {
    let _ = bs;
    let mut total = 0u64;
    let mut off = 0usize;
    while off + desc_size <= size {
        // SAFETY: the firmware wrote descriptors of `desc_size` bytes each.
        let desc = unsafe { &*(buffer.add(off) as *const efi::MemoryDescriptor) };
        if matches!(
            desc.r#type,
            efi::LOADER_CODE
                | efi::LOADER_DATA
                | efi::BOOT_SERVICES_CODE
                | efi::BOOT_SERVICES_DATA
                | efi::CONVENTIONAL_MEMORY
        ) {
            total += desc
                .number_of_pages
                .saturating_mul(pearboot_core::PAGE_SIZE);
        }
        off += desc_size;
    }
    total
}

fn collect_config_tables(st: *mut efi::SystemTable) -> ([ConfigTable; MAX_CONFIG_TABLES], usize) {
    let mut tables = [ConfigTable {
        guid: [0; 16],
        table: 0,
    }; MAX_CONFIG_TABLES];
    let mut n = 0usize;
    // SAFETY: the system table is valid for the lifetime of the UEFI app.
    let (count, ptr) = unsafe { ((*st).number_of_table_entries, (*st).configuration_table) };
    for i in 0..count.min(MAX_CONFIG_TABLES) {
        // SAFETY: `ptr` points at `count` entries per the UEFI spec.
        let entry = unsafe { &*ptr.add(i) };
        tables[n] = ConfigTable {
            guid: *entry.vendor_guid.as_bytes(),
            table: entry.vendor_table as u64,
        };
        n += 1;
    }
    (tables, n)
}

/// Firmware vendor as the UTF-16 bytes XNU's device-tree code expects.
fn firmware_vendor(st: *mut efi::SystemTable, buf: &mut [u8; 128]) -> &[u8] {
    // SAFETY: `firmware_vendor` is a NUL-terminated UCS-2 string in the table.
    let ptr = unsafe { (*st).firmware_vendor };
    if ptr.is_null() {
        return &[];
    }
    let mut n = 0usize;
    let mut i = 0usize;
    loop {
        // SAFETY: the string is NUL terminated; the scan is capped.
        let ch = unsafe { *ptr.add(i) };
        if ch == 0 || i >= 63 {
            break;
        }
        if n + 2 > buf.len() {
            break;
        }
        buf[n..n + 2].copy_from_slice(&ch.to_le_bytes());
        n += 2;
        i += 1;
    }
    if n + 2 <= buf.len() {
        buf[n..n + 2].copy_from_slice(&0u16.to_le_bytes());
        n += 2;
    }
    &buf[..n]
}

// ---------------------------------------------------------------------------
// Loader
// ---------------------------------------------------------------------------

fn load(console: &Console, image: efi::Handle, st: *mut efi::SystemTable) -> ! {
    match try_load(console, image, st) {
        Ok(()) => {}
        Err(_status) => {
            console.puts("pearboot: stopping\n");
        }
    }
    // UEFI applications cannot resume a partially written image; halt so the
    // serial log is the evidence of where loading stopped.
    loop {
        // SAFETY: `hlt` is valid at CPL0.
        unsafe { core::arch::asm!("hlt", options(nomem, nostack)) };
    }
}

fn try_load(
    console: &Console,
    image: efi::Handle,
    st: *mut efi::SystemTable,
) -> Result<(), efi::Status> {
    let macho = MachO::parse(KERNEL).map_err(|_| {
        console.puts("pearboot: bad Mach-O\n");
        efi::Status::LOAD_ERROR
    })?;

    console.puts("pearboot: kernel ");
    console.hex("entry ", macho.entry);
    console.hex("segments ", macho.nsegments as u64);

    // Build the device tree once into scratch space to learn its size.
    let mut scratch = [0u8; DEVICE_TREE_MAX];
    let (tables, ntables) = collect_config_tables(st);
    // SAFETY: `st` is valid; runtime services is a firmware pointer.
    let runtime_services = unsafe { (*st).runtime_services as u64 };
    // SAFETY: plain system-table field.
    let firmware_revision = unsafe { (*st).firmware_revision };
    let mut vendor_buf = [0u8; 128];
    let vendor = firmware_vendor(st, &mut vendor_buf);
    let devtree_len = devtree::build(
        &mut scratch,
        vendor,
        firmware_revision,
        FSB_FREQUENCY,
        &tables[..ntables],
        runtime_services,
    )
    .map_err(|_| efi::Status::LOAD_ERROR)?;

    let layout = plan::plan(&macho, devtree_len as u64, MAP_BUFFER_BYTES).map_err(|_| {
        console.puts("pearboot: cannot plan image\n");
        efi::Status::LOAD_ERROR
    })?;

    let bs = unsafe { &mut *(*st).boot_services };
    if !arch::fits_u32(layout.entry_phys)
        || !arch::fits_u32(layout.bootargs)
        || !arch::fits_u32(layout.stack_top)
        || !arch::fits_u32(layout.devtree)
        || !arch::fits_u32(layout.memory_map)
        || !arch::fits_u32(layout.stub)
    {
        console.puts("pearboot: image does not fit in 32-bit physical space\n");
        return Err(efi::Status::LOAD_ERROR);
    }
    let pages = layout.total_size / pearboot_core::PAGE_SIZE;
    // The run holds the kernel's `__TEXT` and the hand-off stub, both executed
    // before XNU installs its own page tables, so request executable pages.
    match alloc_pages_at(bs, layout.base, pages, efi::LOADER_CODE) {
        Ok(addr) if addr == layout.base => {}
        Ok(addr) => {
            console.hex("pearboot: firmware moved image to ", addr);
            return Err(efi::Status::LOAD_ERROR);
        }
        Err(_) => {
            console.hex("pearboot: cannot reserve physical image at ", layout.base);
            console.hex("pearboot: pages ", pages);
            return Err(efi::Status::OUT_OF_RESOURCES);
        }
    }
    console.hex("pearboot: image base ", layout.base);
    console.hex("pearboot: image size ", layout.total_size);

    // Copy the segments. The kernel is *not* copied contiguously from file
    // offset 0: each segment lands at its own masked physical address.
    for p in layout.placements() {
        if p.source_offset.saturating_add(p.source_len) > KERNEL.len() as u64 {
            console.puts("pearboot: segment exceeds kernel file\n");
            return Err(efi::Status::LOAD_ERROR);
        }
        let src = unsafe { KERNEL.as_ptr().add(p.source_offset as usize) };
        let dst = p.dst_phys as *mut u8;
        // SAFETY: the run [base, base+total_size) was allocated above and each
        // destination was validated by `plan`; the source range was checked.
        unsafe {
            core::ptr::copy_nonoverlapping(src, dst, p.source_len as usize);
            if p.mem_size > p.source_len {
                core::ptr::write_bytes(
                    dst.add(p.source_len as usize),
                    0,
                    (p.mem_size - p.source_len) as usize,
                );
            }
        }
    }
    console.puts("pearboot: segments copied\n");

    // Write the final device tree at its planned physical address.
    let dt = devtree::build(
        // SAFETY: the page was allocated as part of the image run.
        unsafe { core::slice::from_raw_parts_mut(layout.devtree as *mut u8, devtree_len) },
        vendor,
        firmware_revision,
        FSB_FREQUENCY,
        &tables[..ntables],
        runtime_services,
    )
    .map_err(|_| efi::Status::LOAD_ERROR)?;
    if dt != devtree_len {
        console.puts("pearboot: device tree size changed\n");
        return Err(efi::Status::LOAD_ERROR);
    }

    let map_ptr = layout.memory_map as *mut u8;
    let map_capacity = MAP_BUFFER_BYTES as usize;
    let (mut map_size, mut map_key, desc_size, desc_version) =
        get_memory_map(bs, map_ptr, map_capacity).map_err(|_| efi::Status::LOAD_ERROR)?;
    let total_ram = memory_total(bs, map_ptr, map_size, desc_size);

    // Copy the self-contained hand-off stub into its low code page before
    // leaving UEFI, so it stays reachable once paging is disabled.
    let (stub_src, stub_len) = arch::stub_blob();
    let stub_dst = layout.stub as *mut u8;
    // SAFETY: `stub` is a page inside the reserved run; the blob fits in one
    // page (GDT included) and the source is a valid static slice.
    unsafe {
        if stub_len > pearboot_core::PAGE_SIZE as usize {
            console.puts("pearboot: hand-off stub too large\n");
            return Err(efi::Status::LOAD_ERROR);
        }
        core::ptr::copy_nonoverlapping(stub_src, stub_dst, stub_len);
    }
    let stub_phys = layout.stub + (stub_src as u64 - arch::stub as *const () as u64);

    let mut args = BootArgs::new();
    args.command_line(CMDLINE)
        .map_err(|_| efi::Status::LOAD_ERROR)?;
    args.set_kernel_range(layout.base as u32, layout.total_size as u32);
    args.set_device_tree(layout.devtree as u32, devtree_len as u32);
    args.set_memory_map(
        map_ptr as u32,
        map_size as u32,
        desc_size as u32,
        desc_version,
    );
    args.set_fsb_frequency(FSB_FREQUENCY);
    args.set_physical_memory_size(total_ram);

    // Runtime-services virtual mapping, as GRUB does: normal descriptors stay
    // identity mapped; runtime code/data move just past pearBoot's image.
    let st_phys = st as u64;
    let mut sys_table_virt = st_phys;
    patch_runtime_map(
        map_ptr,
        map_size,
        desc_size,
        st_phys,
        &mut sys_table_virt,
        layout.base + layout.total_size,
        &mut args,
    );

    // The boot_args block itself.
    let args_dst = layout.bootargs as *mut u8;
    // SAFETY: bootargs is inside the allocated image run and page aligned.
    unsafe {
        core::ptr::copy_nonoverlapping(
            args.as_bytes().as_ptr(),
            args_dst,
            bootargs::BOOT_ARGS_SIZE,
        );
    }
    console.puts("pearboot: boot_args ready\n");

    // ExitBootServices, retrying once if the firmware asks for a newer map.
    let mut exited = false;
    for attempt in 0..2 {
        // SAFETY: `bs` and the image handle are valid; `map_key` is from the
        // most recent GetMemoryMap.
        let status = (bs.exit_boot_services)(image, map_key);
        if !is_error(status) {
            exited = true;
            break;
        }
        if attempt == 1 {
            console.puts("pearboot: ExitBootServices failed\n");
            return Err(status);
        }
        let (new_size, new_key, new_desc, new_ver) =
            get_memory_map(bs, map_ptr, map_capacity).map_err(|_| efi::Status::LOAD_ERROR)?;
        if new_desc != desc_size || new_ver != desc_version {
            console.puts("pearboot: memory-map descriptor format changed\n");
            return Err(efi::Status::LOAD_ERROR);
        }
        map_size = new_size;
        map_key = new_key;
        patch_runtime_map(
            map_ptr,
            map_size,
            desc_size,
            st_phys,
            &mut sys_table_virt,
            layout.base + layout.total_size,
            &mut args,
        );
        args.set_memory_map(
            map_ptr as u32,
            map_size as u32,
            desc_size as u32,
            desc_version,
        );
        // Refresh the copy XNU will read.
        unsafe {
            core::ptr::copy_nonoverlapping(
                args.as_bytes().as_ptr(),
                args_dst,
                bootargs::BOOT_ARGS_SIZE,
            );
        }
    }
    if !exited {
        return Err(efi::Status::LOAD_ERROR);
    }

    // After ExitBootServices the runtime map is ours to publish. A failure here
    // is not fatal for the first console byte, so report and continue.
    let rs = unsafe { (*st).runtime_services };
    // SAFETY: `rs` is the firmware runtime-services table; the map buffer and
    // descriptor format come from GetMemoryMap.
    let status = unsafe {
        ((*rs).set_virtual_address_map)(
            map_size,
            desc_size,
            desc_version,
            map_ptr as *mut efi::MemoryDescriptor,
        )
    };
    if is_error(status) {
        console.puts("pearboot: SetVirtualAddressMap failed\n");
    }

    console.hex("pearboot: entering pstart at ", layout.entry_phys);
    console.puts("pearboot: handoff to XNU\n");

    // SAFETY: all addresses below 4 GiB are validated and the stub copy lives
    // in the reserved low run; the firmware identity maps it.
    unsafe {
        arch::jump_to_stub(
            stub_phys as *const u8,
            layout.entry_phys as u32,
            layout.bootargs as u32,
            layout.stack_top as u32,
        )
    }
}

fn patch_runtime_map(
    map_ptr: *mut u8,
    map_size: usize,
    desc_size: usize,
    st_phys: u64,
    sys_table_virt: &mut u64,
    image_end: u64,
    args: &mut BootArgs,
) {
    let first_runtime_page = image_end.div_ceil(pearboot_core::PAGE_SIZE) + 20;
    let mut cur = first_runtime_page;
    let mut off = 0usize;
    *sys_table_virt = st_phys;
    while off + desc_size <= map_size {
        // SAFETY: GetMemoryMap wrote descriptors of `desc_size` bytes each.
        let desc = unsafe { &mut *(map_ptr.add(off) as *mut efi::MemoryDescriptor) };
        desc.virtual_start = desc.physical_start;
        if desc.r#type == efi::RUNTIME_SERVICES_CODE || desc.r#type == efi::RUNTIME_SERVICES_DATA {
            desc.virtual_start = cur * pearboot_core::PAGE_SIZE;
            let start = desc.physical_start;
            let end = start.saturating_add(
                desc.number_of_pages
                    .saturating_mul(pearboot_core::PAGE_SIZE),
            );
            if start <= st_phys && st_phys < end {
                *sys_table_virt = st_phys - start + desc.virtual_start;
            }
            cur += desc.number_of_pages;
            desc.virtual_start |= 0xffff_ff80_0000_0000;
        }
        off += desc_size;
    }
    let last_runtime_page = cur;
    args.set_efi_runtime_pages(
        first_runtime_page as u32,
        (last_runtime_page - first_runtime_page) as u32,
    );
    args.set_efi_system_table(*sys_table_virt as u32);
}

#[no_mangle]
// The UEFI entry point receives raw pointers by ABI; the firmware guarantees
// they are valid for the lifetime of the application.
#[allow(clippy::not_unsafe_ptr_arg_deref)]
pub extern "efiapi" fn efi_main(image: efi::Handle, st: *mut efi::SystemTable) -> efi::Status {
    let console = Console {
        // SAFETY: `st` is the valid UEFI system table.
        out: unsafe { (*st).con_out },
    };
    console.puts("\npearBoot: starting\n");
    load(&console, image, st)
}

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    serial_write("\npearboot: PANIC\n");
    loop {
        // SAFETY: `hlt` is always valid at CPL0; this never returns.
        unsafe { core::arch::asm!("hlt", options(nomem, nostack)) };
    }
}
