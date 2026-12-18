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
mod aml;
mod esp;
#[cfg(feature = "vtd-remap")]
mod vtd_firmware;

use core::panic::PanicInfo;
use r_efi::efi;
use r_efi::protocols::graphics_output;
use r_efi::protocols::simple_text_output;

use pearboot_core::bootargs::{self, BootArgs};
use pearboot_core::bootcfg;
use pearboot_core::clock::Clocks;
use pearboot_core::kext;
use pearboot_core::acpi::{
    self, McfgAllocation, PciRootResource, MAX_PCI_ROOT_RESOURCES,
};
use pearboot_core::devtree::{self, BooterKextFileInfo, ConfigTable, MemoryMapEntry};
use pearboot_core::macho::MachO;
use pearboot_core::plan;
use pearboot_core::video::Framebuffer;

/// The kernel artifact copied into `OUT_DIR` by `build.rs`.
static KERNEL: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/xnu_kernel.bin"));

const FSB_FREQUENCY: u64 = 100_000_000;
/// Boot arguments are composed at run time from the enabled Cargo features
/// ([`bootcfg::default_boot_args`]), the Apple `boot-args` NVRAM variable and
/// an OpenCore-style `config.plist`. In particular `serial=3` enables both
/// serial output (1) and serial input (2): without the input bit the kernel
/// never starts the serial keyboard poll thread (`serial_keyboard_init()`
/// checks `SERIALMODE_INPUT`), so `/dev/console` would never deliver typed
/// characters to userspace. `pear_gop_console=1` mirrors the same console to a
/// validated linear GOP framebuffer; with no such framebuffer, serial and the
/// VirtIO GPU remain. `pear_ps2_keyboard=1` enables the independent PC console
/// keyboard when firmware ACPI advertises an i8042 controller.
const DEVICE_TREE_MAX: usize = 16 * 1024;
const MAX_CONFIG_TABLES: usize = 16;
const MAX_MCFG_ALLOCATIONS: usize = 256;
const MAX_PCI_ROOT_BRIDGES: usize = 8;
const MAX_ALL_PCI_ROOT_RESOURCES: usize = MAX_PCI_ROOT_RESOURCES;

const PCI_ROOT_BRIDGE_IO_GUID: efi::Guid = efi::Guid::from_fields(
    0x2F70_7EBB,
    0x4A1A,
    0x11D4,
    0x9A,
    0x38,
    &[0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D],
);

/// UEFI PCI Root Bridge I/O protocol prefix through Configuration().
///
/// The preceding EFI function pointers are opaque: only the final protocol
/// method is called, and this layout is pinned to UEFI 2.11.
#[repr(C)]
struct EfiPciRootBridgeIo {
    _methods_before_configuration: [usize; 17],
    configuration:
        Option<unsafe extern "efiapi" fn(*mut Self, *mut *mut u8) -> efi::Status>,
    segment_number: u32,
}
const MAP_BUFFER_BYTES: u64 = plan::MAP_MAX_BYTES;
const KERNEL_BASE: u64 = 0xffff_ff80_0000_0000;
/// Ceiling on `/chosen/memory-map` properties: every booter kext plus the
/// optional RAM-disk entry. The node is tiny; this only bounds the stack
/// buffer, and the kext payload planner rejects sets larger than its table.
const MAX_MEMORY_MAP_ENTRIES: usize = pearboot_core::payload::MAX_BOOTER_KEXTS + 1;

/// Offsets inside the pinned EFI-tables page.
const EFI_TABLES_ST_OFFSET: u64 = 0x000;
const EFI_TABLES_RT_OFFSET: u64 = 0x200;
const EFI_TABLES_CFG_OFFSET: u64 = 0x400;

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

/// Detect a 16550 on COM1 via its scratch register. When present, prefer it
/// over ConOut: OVMF's ConOut also targets COM1, which would duplicate every
/// line character-interleaved.
fn serial_present() -> bool {
    unsafe {
        outb(0x3f8 + 7, 0xaa);
        if inb(0x3f8 + 7) != 0xaa {
            return false;
        }
        outb(0x3f8 + 7, 0x55);
        inb(0x3f8 + 7) == 0x55
    }
}

struct Console {
    out: *mut simple_text_output::Protocol,
    serial: bool,
}

impl Console {
    fn puts(&self, s: &str) {
        if self.serial {
            serial_write(s);
            return;
        }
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

    fn hex_inline(&self, label: &str, value: u64) {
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
    }

    fn hex(&self, label: &str, value: u64) {
        self.hex_inline(label, value);
        self.puts("\n");
    }
}

// ---------------------------------------------------------------------------
// UEFI helpers
// ---------------------------------------------------------------------------

fn is_error(status: efi::Status) -> bool {
    status.is_error()
}

/// Read the time-stamp counter.
fn rdtsc() -> u64 {
    let lo: u32;
    let hi: u32;
    // SAFETY: `rdtsc` is available on every x86_64 CPU.
    unsafe {
        core::arch::asm!("rdtsc", out("eax") lo, out("edx") hi, options(nomem, nostack));
    }
    ((hi as u64) << 32) | lo as u64
}

/// Read VMware's generic timing CPUID leaf only after confirming that the
/// hypervisor advertises it. This avoids touching the LAPIC timer on platforms
/// that already provide authoritative virtual TSC and bus frequencies.
fn read_hypervisor_timing() -> Option<(u64, u64)> {
    let maximum = core::arch::x86_64::__cpuid(0x4000_0000).eax;
    if maximum < pearboot_core::clock::HYPERVISOR_TIMING_LEAF {
        return None;
    }

    let timing = core::arch::x86_64::__cpuid(pearboot_core::clock::HYPERVISOR_TIMING_LEAF);
    pearboot_core::clock::hypervisor_frequencies(maximum, timing.eax, timing.ebx)
}

/// How the boot loader can reach the local APIC timer registers.
#[derive(Clone, Copy)]
enum ApicAccess {
    /// Legacy xAPIC MMIO page.
    Mmio(u64),
    /// xAPIC already transitioned to x2APIC MSRs.
    X2Apic,
}

/// Read the local APIC timer current count.
///
/// QEMU (and most hypervisors) run the APIC timer off the local APIC bus clock,
/// which for QEMU counts nanoseconds, not the 100 MHz `FSBFrequency` the
/// firmware reports. Measuring LAPIC ticks the same way the TSC is measured
/// keeps XNU's `rtc_lapic_set_timer()` deadlines honest when no time-stamp
/// deadline timer is available.
fn apic_timer_count(access: ApicAccess) -> u32 {
    match access {
        // LAPIC timer current count lives at offset 0x390 and counts down.
        ApicAccess::Mmio(base) => {
            let ptr = (base & !0xfff) as *const u32;
            // SAFETY: the caller mapped the APIC page read/write before calling.
            unsafe { core::ptr::read_volatile(ptr.byte_add(0x390)) }
        }
        // x2APIC timer current count is MSR 0x839.
        ApicAccess::X2Apic => rdmsr(0x800 + 0x39) as u32,
    }
}

fn rdmsr(msr: u32) -> u64 {
    let lo: u32;
    let hi: u32;
    // SAFETY: reading an MSR at CPL0 is always permitted; `rdmsr` traps only
    // for a nonexistent MSR, and callers only use architectural/permitted MSRs.
    unsafe {
        core::arch::asm!("rdmsr", in("ecx") msr, out("eax") lo, out("edx") hi,
            options(nomem, nostack));
    }
    ((hi as u64) << 32) | lo as u64
}

fn wrmsr(msr: u32, value: u64) {
    // SAFETY: writing an MSR at CPL0 is always permitted; callers only write
    // architectural/permitted MSRs.
    unsafe {
        core::arch::asm!("wrmsr", in("ecx") msr, in("eax") value as u32,
            in("edx") (value >> 32) as u32, options(nomem, nostack));
    }
}

/// Enable the local APIC MMIO page (in case the firmware left it remapped or
/// disabled) and return how its timer can be reached. Preserve an x2APIC mode
/// already selected by firmware instead of rejecting the platform; the kernel
/// uses its MSR path for every subsequent APIC access in that mode.
fn enable_apic() -> Option<ApicAccess> {
    const IA32_APIC_BASE: u32 = 0x1b;
    let mut base = rdmsr(IA32_APIC_BASE);
    // Bit 11 = global enable, bit 10 = x2APIC.
    base |= 1 << 11;
    wrmsr(IA32_APIC_BASE, base);
    if base & (1 << 10) != 0 {
        return Some(ApicAccess::X2Apic);
    }
    Some(ApicAccess::Mmio(base & 0x0000_0000_ffff_f000))
}

/// Measure the elevated APIC bus clock in Hz over `stall_us`.
///
/// The APIC timer is a down-counter. Starting it with the largest count and
/// sampling it against a firmware stall gives its wall-clock rate without
/// needing an interrupt. Returns `None` if the timer does not move, which is
/// the case when the firmware already programmed and masked it.
fn measure_apic_stall(bs: &mut efi::BootServices, access: ApicAccess, stall_us: usize) -> Option<u64> {
    match access {
        ApicAccess::Mmio(base) => {
            let ptr = (base & !0xfff) as *mut u32;
            // SAFETY: the APIC page is mapped and writable; offsets are the
            // architectural LAPIC timer register addresses.
            unsafe {
                // Divide configuration = divide by 1 (0xb) so counts are bus counts.
                core::ptr::write_volatile(ptr.byte_add(0x3e0), 0xb);
                // One-shot, masked: no interrupt, we only poll the count.
                core::ptr::write_volatile(ptr.byte_add(0x320), (1 << 16) | (1 << 17));
                // Largest possible start count (0 means "no timer").
                core::ptr::write_volatile(ptr.byte_add(0x380), 0xffff_ffff);
            }
        }
        ApicAccess::X2Apic => {
            // MSR 0x83e divide configuration, 0x832 LVT timer, 0x838 initial.
            wrmsr(0x800 + 0x3e, 0xb);
            wrmsr(0x800 + 0x32, (1 << 16) | (1 << 17));
            wrmsr(0x800 + 0x38, 0xffff_ffff);
        }
    }
    let first = apic_timer_count(access);
    if is_error((bs.stall)(stall_us)) {
        return None;
    }
    let last = apic_timer_count(access);
    // Stop the timer so it does not expire later.
    match access {
        // SAFETY: as above.
        ApicAccess::Mmio(base) => unsafe {
            core::ptr::write_volatile(((base & !0xfff) as *mut u32).byte_add(0x380), 0);
        },
        ApicAccess::X2Apic => wrmsr(0x800 + 0x38, 0),
    }
    let ticks = first.wrapping_sub(last) as u64;
    if ticks == 0 {
        return None;
    }
    // Exclude a wrap: a wrapped count looks like a huge tick count.
    if ticks > 0xffff_ff00 {
        return None;
    }
    let hz = (ticks as u128)
        .checked_mul(1_000_000)?
        .checked_div(stall_us as u128)?;
    if hz == 0 || hz > u32::MAX as u128 {
        return None;
    }
    Some(hz as u64)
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

/// Snapshot the active UEFI GOP mode before ExitBootServices. Unsupported or
/// malformed modes simply leave XNU on the already-working serial console.
fn locate_framebuffer(bs: &mut efi::BootServices) -> Option<Framebuffer> {
    let mut guid = graphics_output::PROTOCOL_GUID;
    let mut interface = core::ptr::null_mut();
    // SAFETY: `bs` is the live firmware boot-services table, `guid` is valid,
    // and `interface` is a writable out-parameter.
    let status = (bs.locate_protocol)(
        &mut guid,
        core::ptr::null_mut(),
        &mut interface,
    );
    if is_error(status) || interface.is_null() {
        return None;
    }

    // SAFETY: LocateProtocol returned the UEFI GOP interface and its mode
    // pointers remain valid until ExitBootServices.
    let framebuffer = unsafe {
        let protocol = &*(interface as *const graphics_output::Protocol);
        if protocol.mode.is_null() {
            return None;
        }
        let mode = &*protocol.mode;
        if mode.info.is_null() {
            return None;
        }
        let info = &*mode.info;
        Framebuffer {
            base: mode.frame_buffer_base,
            size: mode.frame_buffer_size as u64,
            width: info.horizontal_resolution,
            height: info.vertical_resolution,
            stride: info.pixels_per_scan_line,
            pixel_format: info.pixel_format,
        }
    };
    framebuffer.validate().ok()
}

// ---------------------------------------------------------------------------
// Booter kext payloads
// ---------------------------------------------------------------------------

/// The build script generates this manifest from each embedded bundle's real
/// `Info.plist` and narrows universal executables to their x86_64 slice. The
/// order is already dependency-sorted at build time; the loader sorts the
/// merged embedded + ESP set again at run time.
struct EmbeddedKext {
    identifier: &'static str,
    path: &'static [u8],
    info: &'static [u8],
    exec: &'static [u8],
}

include!(concat!(env!("OUT_DIR"), "/kext_manifest.rs"));

/// One booter kext ready to be described to the payload planner.
#[derive(Clone, Copy)]
struct KextEntry<'a> {
    identifier: &'a str,
    info: &'a [u8],
    exec: &'a [u8],
    path: &'a [u8],
}

impl<'a> KextEntry<'a> {
    const EMPTY: Self = Self {
        identifier: "",
        info: &[],
        exec: &[],
        path: &[],
    };
}

const MAX_EXTERNAL_KEXTS: usize = 48;
const MAX_CONFIG_SIZE: usize = 1024 * 1024;
const MAX_KEXT_INFO_SIZE: usize = 512 * 1024;
const MAX_KEXT_EXEC_SIZE: usize = 64 * 1024 * 1024;
const MAX_BUNDLE_PATH: usize = 192;
const MAX_PATH: usize = 320;
const MAX_SCAN_DIRS: usize = 2;
const MAX_SCAN_NAMES: usize = 32;
const MAX_SCAN_NAME: usize = 96;

/// The root filesystem image the loader hands to the kernel as a memory device.
///
/// `scripts/build-rootfs.sh` builds it with `mkfs.ext2` and `build.rs` copies it
/// into `OUT_DIR` page-aligned; an empty image simply means no RAM disk is
/// published and the kernel keeps waiting for an `IOMedia`.
static PEARBOOT_RAMDISK: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/xnu_ramdisk.bin"));

/// Small bounded path builder for ESP file names. Paths are converted to UTF-16
/// by the ESP helpers; here they stay as printable ASCII/UTF-8 bytes.
#[derive(Clone, Copy)]
struct PathBuf {
    bytes: [u8; MAX_PATH],
    len: usize,
}

impl PathBuf {
    const fn new() -> Self {
        Self {
            bytes: [0; MAX_PATH],
            len: 0,
        }
    }

    fn push_str(&mut self, value: &str) -> bool {
        let bytes = value.as_bytes();
        if self.len + bytes.len() > self.bytes.len() {
            return false;
        }
        self.bytes[self.len..self.len + bytes.len()].copy_from_slice(bytes);
        self.len += bytes.len();
        true
    }

    fn push_component(&mut self, value: &str) -> bool {
        if value.is_empty() {
            return true;
        }
        if self.len != 0 && self.bytes[self.len - 1] != b'/' && !value.starts_with('/') {
            if !self.push_str("/") {
                return false;
            }
        }
        self.push_str(value)
    }

    fn as_str(&self) -> &str {
        core::str::from_utf8(&self.bytes[..self.len]).unwrap_or("")
    }
}

fn kext_error_name(error: kext::Error) -> &'static str {
    match error {
        kext::Error::Plist(_) => "plist parse error",
        kext::Error::MissingBundleIdentifier => "missing CFBundleIdentifier",
        kext::Error::InvalidBundleIdentifier => "invalid CFBundleIdentifier",
        kext::Error::MissingBundleVersion => "missing CFBundleVersion",
        kext::Error::InvalidBundleVersion => "invalid CFBundleVersion",
        kext::Error::InvalidCompatibleVersion => "invalid OSBundleCompatibleVersion",
        kext::Error::CompatibleVersionTooHigh => "OSBundleCompatibleVersion above version",
        kext::Error::InvalidPackageType => "CFBundlePackageType is not KEXT",
        kext::Error::InvalidExecutableName => "invalid CFBundleExecutable",
        kext::Error::MissingLibraries => "no OSBundleLibraries for executable kext",
        kext::Error::InvalidLibrary => "invalid OSBundleLibraries entry",
        kext::Error::InvalidLibraryVersion => "invalid library version",
        kext::Error::TooManyLibraries => "too many OSBundleLibraries entries",
        kext::Error::MissingKpiDependency => "executable kext has no com.apple.kpi dependency",
        kext::Error::MissingExecutable => "missing kext executable",
        kext::Error::NotKextBundle => "Mach-O is not a kext bundle",
        kext::Error::NotX86_64 => "Mach-O is not x86_64",
        kext::Error::BadMachO => "malformed Mach-O",
        kext::Error::DebugSymbols => "Mach-O contains debug symbol entries",
        kext::Error::TruncatedFat => "truncated universal Mach-O",
        kext::Error::NoX86_64Slice => "universal Mach-O has no x86_64 slice",
        kext::Error::StringTooLong(_) => "Info.plist string is too long",
    }
}

/// A kext loaded from the ESP. Its file buffers stay in UEFI pool memory only
/// until the payload is copied into the reserved structures tail, then they
/// are returned to firmware before `ExitBootServices`.
struct ExternalKext {
    info: Option<esp::PoolBuffer>,
    exec: Option<esp::PoolBuffer>,
    exec_offset: usize,
    exec_len: usize,
    path: [u8; MAX_BUNDLE_PATH],
    path_len: usize,
    identifier: [u8; kext::MAX_IDENTIFIER_LEN],
    identifier_len: usize,
}

impl ExternalKext {
    fn identifier(&self) -> &str {
        core::str::from_utf8(&self.identifier[..self.identifier_len]).unwrap_or("")
    }

    fn info_slice(&self) -> &[u8] {
        self.info.as_ref().map(|buffer| buffer.as_slice()).unwrap_or(&[])
    }

    fn exec_slice(&self) -> &[u8] {
        match self.exec.as_ref() {
            Some(buffer) if self.exec_len != 0 => {
                let raw = buffer.as_slice();
                &raw[self.exec_offset..self.exec_offset + self.exec_len]
            }
            _ => &[],
        }
    }

    fn path_slice(&self) -> &[u8] {
        &self.path[..self.path_len]
    }

    fn free(&mut self, bs: &mut efi::BootServices) {
        if let Some(buffer) = self.info.take() {
            buffer.free(bs);
        }
        if let Some(buffer) = self.exec.take() {
            buffer.free(bs);
        }
    }
}

fn relative_path(path: &str) -> &str {
    path.trim_start_matches(|ch| ch == '/' || ch == '\\')
}

/// Read, validate and record one ESP kext bundle.
///
/// `bundle` is either an absolute ESP path or a path relative to one of
/// `search_roots` (OpenCore's `Kernel/Add` `BundlePath`). The Info.plist is
/// validated with the same core parser used by `build.rs`; universal
/// executables are narrowed to their x86_64 slice before they ever reach the
/// kernel. Any failure only skips that bundle and is logged in detail.
#[allow(clippy::too_many_arguments)]
fn load_esp_kext(
    console: &Console,
    bs: &mut efi::BootServices,
    root: *mut r_efi::protocols::file::Protocol,
    search_roots: &[&str],
    bundle: &str,
    plist_path: &str,
    executable_path: Option<&str>,
    arch: Option<&str>,
    external: &mut [Option<ExternalKext>],
    count: &mut usize,
) {
    if !bootcfg::arch_matches(arch) {
        console.puts("pearboot: skipping ESP kext with unsupported Arch: ");
        console.puts(bundle);
        console.puts("\n");
        return;
    }
    if EMBEDDED_KEXTS.len() + *count >= pearboot_core::payload::MAX_BOOTER_KEXTS
        || *count >= external.len()
    {
        console.puts("pearboot: too many booter kexts; skipping ");
        console.puts(bundle);
        console.puts("\n");
        return;
    }

    let mut candidates = [PathBuf::new(); MAX_SCAN_DIRS + 1];
    let mut candidate_count = 0usize;
    if bundle.starts_with('/') || bundle.starts_with('\\') {
        let mut candidate = PathBuf::new();
        if candidate.push_str(bundle) {
            candidates[0] = candidate;
            candidate_count = 1;
        }
    } else {
        for root_dir in search_roots {
            let mut candidate = PathBuf::new();
            if candidate.push_component(root_dir) && candidate.push_component(bundle) {
                candidates[candidate_count] = candidate;
                candidate_count += 1;
            }
        }
    }
    if candidate_count == 0 {
        console.puts("pearboot: invalid ESP kext path: ");
        console.puts(bundle);
        console.puts("\n");
        return;
    }

    let mut plist_relative = relative_path(plist_path);
    if plist_relative.is_empty() {
        plist_relative = "Contents/Info.plist";
    }
    let mut info_buf: Option<esp::PoolBuffer> = None;
    let mut selected_bundle = PathBuf::new();
    let mut selected_plist_path = PathBuf::new();
    for candidate in &candidates[..candidate_count] {
        let mut info_path = *candidate;
        if !info_path.push_component(plist_relative) {
            continue;
        }
        match esp::read_file(bs, root, info_path.as_str(), MAX_KEXT_INFO_SIZE) {
            Ok(Some(buffer)) => {
                selected_bundle = *candidate;
                selected_plist_path = info_path;
                info_buf = Some(buffer);
                break;
            }
            Ok(None) => continue,
            Err(status) => {
                console.puts("pearboot: ESP read error for ");
                console.puts(info_path.as_str());
                console.puts(" status ");
                console.hex_inline("", status.as_usize() as u64);
                console.puts("\n");
            }
        }
    }
    let Some(info_buffer) = info_buf.as_ref() else {
        console.puts("pearboot: ESP kext Info.plist not found: ");
        console.puts(bundle);
        console.puts("\n");
        return;
    };
    let info_len = info_buffer.len();

    let parsed = match kext::parse_info_plist(info_buffer.as_slice()) {
        Ok(parsed) => parsed,
        Err(error) => {
            console.puts("pearboot: invalid ESP kext Info.plist ");
            console.puts(selected_plist_path.as_str());
            console.puts(": ");
            console.puts(kext_error_name(error));
            console.puts("\n");
            if let Some(buffer) = info_buf.take() {
                buffer.free(bs);
            }
            return;
        }
    };
    let identifier = parsed.identifier.as_str();
    if EMBEDDED_KEXTS
        .iter()
        .any(|embedded| embedded.identifier == identifier)
        || external
            .iter()
            .flatten()
            .any(|existing| existing.identifier() == identifier)
    {
        console.puts("pearboot: skipping duplicate ESP kext ");
        console.puts(identifier);
        console.puts("\n");
        if let Some(buffer) = info_buf.take() {
            buffer.free(bs);
        }
        return;
    }

    let mut exec_buf: Option<esp::PoolBuffer> = None;
    let mut exec_offset = 0usize;
    let mut exec_len = 0usize;
    if let Some(executable) = parsed.executable.as_ref() {
        let mut executable_relative = PathBuf::new();
        let mut path_ok = if let Some(configured) =
            executable_path.filter(|configured| !configured.is_empty())
        {
            executable_relative.push_str(relative_path(configured))
        } else {
            executable_relative.push_str("Contents/MacOS/")
                && executable_relative.push_str(executable.as_str())
        };
        if !path_ok {
            console.puts("pearboot: ESP kext executable path too long for ");
            console.puts(identifier);
            console.puts("\n");
            if let Some(buffer) = info_buf.take() {
                buffer.free(bs);
            }
            return;
        }
        let mut exec_path = selected_bundle;
        path_ok = exec_path.push_component(executable_relative.as_str());
        if !path_ok {
            console.puts("pearboot: ESP kext executable path too long for ");
            console.puts(identifier);
            console.puts("\n");
            if let Some(buffer) = info_buf.take() {
                buffer.free(bs);
            }
            return;
        }
        let raw_exec = match esp::read_file(bs, root, exec_path.as_str(), MAX_KEXT_EXEC_SIZE) {
            Ok(Some(buffer)) => buffer,
            Ok(None) => {
                console.puts("pearboot: ESP kext executable not found: ");
                console.puts(exec_path.as_str());
                console.puts("\n");
                if let Some(buffer) = info_buf.take() {
                    buffer.free(bs);
                }
                return;
            }
            Err(status) => {
                console.puts("pearboot: ESP read error for ");
                console.puts(exec_path.as_str());
                console.puts(" status ");
                console.hex_inline("", status.as_usize() as u64);
                console.puts("\n");
                if let Some(buffer) = info_buf.take() {
                    buffer.free(bs);
                }
                return;
            }
        };
        let slice = match kext::validate_executable(&parsed, raw_exec.as_slice()) {
            Ok(Some(slice)) => slice,
            Ok(None) => {
                console.puts("pearboot: ESP kext declared no executable unexpectedly: ");
                console.puts(identifier);
                console.puts("\n");
                if let Some(buffer) = info_buf.take() {
                    buffer.free(bs);
                }
                raw_exec.free(bs);
                return;
            }
            Err(error) => {
                console.puts("pearboot: invalid ESP kext executable ");
                console.puts(exec_path.as_str());
                console.puts(": ");
                console.puts(kext_error_name(error));
                console.puts("\n");
                if let Some(buffer) = info_buf.take() {
                    buffer.free(bs);
                }
                raw_exec.free(bs);
                return;
            }
        };
        exec_offset = slice.as_ptr() as usize - raw_exec.as_slice().as_ptr() as usize;
        exec_len = slice.len();
        exec_buf = Some(raw_exec);
    }

    let bundle_bytes = selected_bundle.as_str().as_bytes();
    if bundle_bytes.len() + 1 > MAX_BUNDLE_PATH {
        console.puts("pearboot: ESP kext bundle path too long: ");
        console.puts(selected_bundle.as_str());
        console.puts("\n");
        if let Some(buffer) = info_buf.take() {
            buffer.free(bs);
        }
        if let Some(buffer) = exec_buf.take() {
            buffer.free(bs);
        }
        return;
    }
    let mut path = [0u8; MAX_BUNDLE_PATH];
    path[..bundle_bytes.len()].copy_from_slice(bundle_bytes);
    path[bundle_bytes.len()] = 0;
    let path_len = bundle_bytes.len() + 1;

    let mut identifier_bytes = [0u8; kext::MAX_IDENTIFIER_LEN];
    let id_bytes = identifier.as_bytes();
    identifier_bytes[..id_bytes.len()].copy_from_slice(id_bytes);
    let identifier_len = id_bytes.len();

    console.puts("pearboot: ESP kext ");
    console.puts(identifier);
    console.puts(" <- ");
    console.puts(selected_bundle.as_str());
    console.puts("\n");
    console.hex("pearboot: ESP kext Info.plist bytes ", info_len as u64);
    if exec_len != 0 {
        console.hex("pearboot: ESP kext executable bytes ", exec_len as u64);
    }

    external[*count] = Some(ExternalKext {
        info: info_buf,
        exec: exec_buf,
        exec_offset,
        exec_len,
        path,
        path_len,
        identifier: identifier_bytes,
        identifier_len,
    });
    *count += 1;
}

/// Scan a conventional ESP kext directory for `*.kext` bundles. Names are
/// collected before loading so the directory handle is closed before any file
/// I/O.
fn scan_esp_kext_dir(
    console: &Console,
    bs: &mut efi::BootServices,
    root: *mut r_efi::protocols::file::Protocol,
    dir_path: &str,
    external: &mut [Option<ExternalKext>],
    count: &mut usize,
) {
    let mut names = [[0u8; MAX_SCAN_NAME]; MAX_SCAN_NAMES];
    let mut lengths = [0u8; MAX_SCAN_NAMES];
    let mut name_count = 0usize;
    let mut truncated = false;
    let result = esp::list_dir(bs, root, dir_path, |name, is_dir| {
        if !is_dir
            || name.len() < 5
            || !name.as_bytes()[name.len() - 5..].eq_ignore_ascii_case(b".kext")
        {
            return;
        }
        if name.len() > MAX_SCAN_NAME || name_count >= MAX_SCAN_NAMES {
            truncated = true;
            return;
        }
        names[name_count][..name.len()].copy_from_slice(name.as_bytes());
        lengths[name_count] = name.len() as u8;
        name_count += 1;
    });
    match result {
        Ok(Some(total)) => {
            console.puts("pearboot: scanning ");
            console.puts(dir_path);
            console.puts("\n");
            console.hex("pearboot: ESP directory entries ", total as u64);
            console.hex("pearboot: ESP kext bundles found ", name_count as u64);
            if truncated {
                console.puts("pearboot: ESP kext directory scan truncated\n");
            }
        }
        Ok(None) => return,
        Err(status) => {
            console.puts("pearboot: ESP directory read error for ");
            console.puts(dir_path);
            console.puts(" status ");
            console.hex_inline("", status.as_usize() as u64);
            console.puts("\n");
            return;
        }
    }
    for index in 0..name_count {
        let name = match core::str::from_utf8(&names[index][..lengths[index] as usize]) {
            Ok(name) => name,
            Err(_) => continue,
        };
        let mut bundle = PathBuf::new();
        if !bundle.push_str(dir_path) || !bundle.push_component(name) {
            console.puts("pearboot: ESP kext path too long\n");
            continue;
        }
        load_esp_kext(
            console,
            bs,
            root,
            &[],
            bundle.as_str(),
            "Contents/Info.plist",
            None,
            None,
            external,
            count,
        );
    }
}

/// Merge embedded and ESP kexts, order them by `OSBundleLibraries` and log
/// dependency problems. The embedded system kexts are always kept: they are
/// the storage/filesystem/PCI base pearOS needs, while ESP bundles add
/// optional drivers such as Lilu/WhateverGreen/AppleALC.
fn assemble_kexts<'a>(
    console: &Console,
    external: &'a [Option<ExternalKext>],
    entries: &mut [KextEntry<'a>; pearboot_core::payload::MAX_BOOTER_KEXTS],
) -> usize {
    let mut count = 0usize;
    for embedded in EMBEDDED_KEXTS {
        if count == entries.len() {
            break;
        }
        entries[count] = KextEntry {
            identifier: embedded.identifier,
            info: embedded.info,
            exec: embedded.exec,
            path: embedded.path,
        };
        count += 1;
    }
    for slot in external.iter().flatten() {
        if count == entries.len() {
            console.puts("pearboot: too many kexts; ignoring remaining ESP kexts\n");
            break;
        }
        entries[count] = KextEntry {
            identifier: slot.identifier(),
            info: slot.info_slice(),
            exec: slot.exec_slice(),
            path: slot.path_slice(),
        };
        count += 1;
    }

    let mut infos: [&[u8]; pearboot_core::payload::MAX_BOOTER_KEXTS] =
        [&[]; pearboot_core::payload::MAX_BOOTER_KEXTS];
    for index in 0..count {
        infos[index] = entries[index].info;
    }
    let mut order = [0usize; pearboot_core::payload::MAX_BOOTER_KEXTS];
    match kext::order_kexts(&infos[..count], &mut order) {
        Ok(ordered) if ordered == count => {
            let mut reordered =
                [KextEntry::EMPTY; pearboot_core::payload::MAX_BOOTER_KEXTS];
            for index in 0..count {
                reordered[index] = entries[order[index]];
            }
            entries[..count].copy_from_slice(&reordered[..count]);
        }
        Ok(_) => console.puts("pearboot: kext ordering returned a short result; keeping original order\n"),
        Err(kext::OrderError::Cycle) => {
            console.puts("pearboot: kext dependency cycle; keeping original order\n");
        }
        Err(error) => {
            console.puts("pearboot: kext ordering failed: ");
            console.puts(match error {
                kext::OrderError::Plist(kext::Error::Plist(_)) => "plist parse error",
                kext::OrderError::Plist(_) => "invalid kext metadata",
                kext::OrderError::TooMany => "too many kexts",
                kext::OrderError::OutputTooSmall => "order buffer too small",
                kext::OrderError::Cycle => "dependency cycle",
            });
            console.puts("\n");
        }
    }

    for index in 0..count {
        infos[index] = entries[index].info;
    }
    match kext::first_dependency_problem(&infos[..count]) {
        Ok(Some(problem)) => {
            console.puts("pearboot: warning: kext ");
            console.puts(entries[problem.kext_index].identifier);
            console.puts(" has missing/incompatible dependency ");
            console.puts(problem.library.as_str());
            console.puts("\n");
        }
        Ok(None) => {}
        Err(error) => {
            console.puts("pearboot: dependency check failed: ");
            console.puts(kext_error_name(error));
            console.puts("\n");
        }
    }

    console.puts("pearboot: kext load order:");
    for entry in &entries[..count] {
        console.puts(" ");
        console.puts(entry.identifier);
    }
    console.puts("\n");
    count
}

/// Build the `(info, executable, bundle path)` slices the payload planner
/// places. Keeping this as a separate array avoids borrowing `entries` while
/// the plan is computed.
fn booter_payload_blobs<'a>(
    entries: &[KextEntry<'a>],
    blobs: &mut [(&'a [u8], &'a [u8], &'a [u8]); pearboot_core::payload::MAX_BOOTER_KEXTS],
) -> usize {
    let count = entries.len().min(blobs.len());
    for (index, entry) in entries[..count].iter().enumerate() {
        blobs[index] = (entry.info, entry.exec, entry.path);
    }
    count
}

fn payload_plan(
    layout: &plan::Layout,
    blobs: &[(&[u8], &[u8], &[u8])],
    ramdisk: &[u8],
) -> Option<pearboot_core::payload::PayloadPlan> {
    // `_BooterKextFileInfo` and the memory-device property both store 32-bit
    // physical addresses.
    if layout.booter_payload >= u32::MAX as u64 {
        return None;
    }
    pearboot_core::payload::plan(
        layout.booter_payload,
        // The payloads live in the structures tail pearBoot reserved, so they
        // are identity mapped below `physfree` like the boot args: the window
        // the kernel keeps identity mapped ends at `stack_top`, and the device
        // tree starts at `devtree`.
        layout.devtree.min(layout.stack_top).min(u32::MAX as u64),
        blobs,
        ramdisk,
    )
}

/// Copy the booter kext payloads into the reserved tail, describe each
/// `_BooterKextFileInfo` and add the `/chosen/memory-map` entries: one
/// `Driver-<identifier>` per kext plus `RAMDisk` when a root image is embedded.
fn place_payloads(
    console: &Console,
    entries: &[KextEntry],
    plan: &pearboot_core::payload::PayloadPlan,
    ramdisk_image: &[u8],
    out: &mut [MemoryMapEntry],
) -> Result<usize, efi::Status> {
    let mut used = 0;

    for (index, (kext, placed)) in entries
        .iter()
        .zip(plan.kexts.iter().flatten())
        .enumerate()
    {
        // Device-tree property names are capped at 31 bytes. Short bundle ids
        // keep `Driver-<id>`; long ids get a deterministic hashed name. The
        // kernel only uses this key for the memory-map dictionary, while the
        // actual bundle identifier comes from the Info.plist.
        let mut name = [0u8; 32];
        let mut name_len = kext::memory_map_kext_name(kext.identifier, index, &mut name);
        if out[..used]
            .iter()
            .any(|existing| existing.name_str().as_bytes() == &name[..name_len])
        {
            name_len = kext::memory_map_kext_name_hashed(kext.identifier, index, &mut name);
        }
        let entry = MemoryMapEntry::new(
            &name[..name_len],
            placed.file_info_page as u32,
            BooterKextFileInfo::SIZE as u32,
        );

        let info = BooterKextFileInfo {
            info_dict_paddr: placed.info.paddr,
            info_dict_length: placed.info.length,
            executable_paddr: placed.exec.paddr,
            executable_length: placed.exec.length,
            bundle_path_paddr: placed.bundle_path.paddr,
            bundle_path_length: placed.bundle_path.length,
        };

        // SAFETY: every destination is inside the reserved structures tail, below
        // stack_top, and each source slice was validated by the planner.
        unsafe {
            if placed.info.length != 0 {
                core::ptr::copy_nonoverlapping(
                    kext.info.as_ptr(),
                    placed.info.paddr as *mut u8,
                    placed.info.length as usize,
                );
            }
            if placed.exec.length != 0 {
                core::ptr::copy_nonoverlapping(
                    kext.exec.as_ptr(),
                    placed.exec.paddr as *mut u8,
                    placed.exec.length as usize,
                );
            }
            if placed.bundle_path.length != 0 {
                core::ptr::copy_nonoverlapping(
                    kext.path.as_ptr(),
                    placed.bundle_path.paddr as *mut u8,
                    placed.bundle_path.length as usize,
                );
            }
            core::ptr::copy_nonoverlapping(
                info.to_bytes().as_ptr(),
                placed.file_info_page as *mut u8,
                BooterKextFileInfo::SIZE,
            );
        }

        if used >= out.len() {
            console.puts("pearboot: no room for booter kext entries\n");
            return Err(efi::Status::OUT_OF_RESOURCES);
        }
        out[used] = entry;
        used += 1;
        console.puts("pearboot: booter kext ");
        console.puts(kext.identifier);
        console.puts("\n");
        console.hex("pearboot: booter kext info ", placed.file_info_page);
    }

    if let Some(ramdisk) = plan.ramdisk {
        // SAFETY: the range was reserved as part of the structures tail and is
        // page aligned at both ends.
        unsafe {
            if !ramdisk_image.is_empty() {
                core::ptr::copy_nonoverlapping(
                    ramdisk_image.as_ptr(),
                    ramdisk.paddr as *mut u8,
                    ramdisk_image.len(),
                );
            }
        }
        if used >= out.len() {
            console.puts("pearboot: no room for the RAMDisk entry\n");
            return Err(efi::Status::OUT_OF_RESOURCES);
        }
        out[used] =
            MemoryMapEntry::new_wide(b"RAMDisk\0", ramdisk.paddr as u64, ramdisk.length as u64);
        used += 1;
        console.hex("pearboot: RAM disk at ", ramdisk.paddr as u64);
        console.hex("pearboot: RAM disk size ", ramdisk.length as u64);
    }

    Ok(used)
}

fn collect_memory_map(
    console: &Console,
    entries: &[KextEntry],
    blobs: &[(&[u8], &[u8], &[u8])],
    ramdisk: &[u8],
    layout: &plan::Layout,
    out: &mut [MemoryMapEntry],
) -> Result<usize, efi::Status> {
    if out.is_empty() {
        return Ok(0);
    }
    let Some(plan) = payload_plan(layout, blobs, ramdisk) else {
        console.puts("pearboot: no room for booter payloads\n");
        return Ok(0);
    };
    place_payloads(console, entries, &plan, ramdisk, out)
}

// ---------------------------------------------------------------------------
// Clock measurement (UEFI boot services present)
// ---------------------------------------------------------------------------

/// Us per sample; long enough to average out firmware stall granularity.
const CLOCK_SAMPLES: usize = 8;

/// Measure the TSC frequency against the firmware stall service.
///
/// Several samples are taken and only a pair that agrees is accepted, so a
/// single perturbed interval (a firmware SMI, a forwarded interrupt) cannot
/// reach XNU.
fn measure_tsc(console: &Console, bs: &mut efi::BootServices) -> Option<u64> {
    use pearboot_core::clock::{consensus, tsc_frequency, CLOCK_SAMPLE_US};
    let mut samples = [None; CLOCK_SAMPLES];
    // Retry using longer intervals if the firmware stall is noisy under
    // host scheduling. Keep the same agreement requirement; never replace
    // a measured TSC with a guessed nominal frequency here.
    let mut estimate = None;
    for duration in [CLOCK_SAMPLE_US, 5 * CLOCK_SAMPLE_US, 10 * CLOCK_SAMPLE_US] {
        samples.fill(None);
        for i in 0..samples.len() {
            let before = rdtsc();
            if is_error((bs.stall)(duration)) {
                break;
            }
            let after = rdtsc();
            samples[i] = tsc_frequency(after.wrapping_sub(before), duration as u64);
            if i >= 2 {
                if let Some(hz) = consensus(&samples[..=i]) {
                    estimate = Some(hz);
                    break;
                }
            }
        }
        if estimate.is_some() { break; }
    }
    if estimate.is_none() {
        console.puts("pearboot: no stable TSC measurement\n");
    }
    estimate
}

/// Measure the local APIC timer bus frequency, if its MMIO page is reachable.
///
/// XNU uses `FSBFrequency` for LAPIC count deadlines; virtual firmware does not
/// necessarily report a value that matches the emulated APIC clock.
fn measure_bus(console: &Console, bs: &mut efi::BootServices) -> Option<u64> {
    use pearboot_core::clock::{consensus, CLOCK_SAMPLE_US};
    let apic = enable_apic()?;
    let mut samples = [None; CLOCK_SAMPLES];
    for sample in samples.iter_mut() {
        *sample = measure_apic_stall(bs, apic, CLOCK_SAMPLE_US);
    }
    let estimate = consensus(&samples);
    if estimate.is_none() {
        console.puts("pearboot: APIC timer not measurable\n");
    }
    estimate
}

fn mem_type_name(t: efi::MemoryType) -> &'static str {
    match t {
        efi::RESERVED_MEMORY_TYPE => "reserved",
        efi::LOADER_CODE => "loader-code",
        efi::LOADER_DATA => "loader-data",
        efi::BOOT_SERVICES_CODE => "bs-code",
        efi::BOOT_SERVICES_DATA => "bs-data",
        efi::RUNTIME_SERVICES_CODE => "rt-code",
        efi::RUNTIME_SERVICES_DATA => "rt-data",
        efi::CONVENTIONAL_MEMORY => "conventional",
        efi::UNUSABLE_MEMORY => "unusable",
        efi::ACPI_RECLAIM_MEMORY => "acpi-reclaim",
        efi::ACPI_MEMORY_NVS => "acpi-nvs",
        efi::MEMORY_MAPPED_IO => "mmio",
        efi::MEMORY_MAPPED_IO_PORT_SPACE => "mmio-port",
        efi::PAL_CODE => "pal-code",
        efi::PERSISTENT_MEMORY => "persistent",
        _ => "other",
    }
}

/// Print every memory descriptor overlapping `[base, base+len)`.
fn dump_conflicts(console: &Console, bs: &mut efi::BootServices, base: u64, len: u64) {
    let mut buf = [0u8; 16 * 1024];
    let mut size = buf.len();
    let mut key = 0usize;
    let mut desc_size = 0usize;
    let mut desc_version = 0u32;
    // SAFETY: `buf` is writable for `size` bytes and the rest are out-params.
    let status = (bs.get_memory_map)(
        &mut size,
        buf.as_mut_ptr() as *mut efi::MemoryDescriptor,
        &mut key,
        &mut desc_size,
        &mut desc_version,
    );
    if is_error(status) || desc_size == 0 {
        console.hex("pearboot: memory map query failed, size ", size as u64);
        return;
    }
    let end = base.saturating_add(len);
    let mut off = 0usize;
    while off + desc_size <= size {
        // SAFETY: descriptors of `desc_size` bytes were written by firmware.
        let desc = unsafe { &*(buf.as_ptr().add(off) as *const efi::MemoryDescriptor) };
        let start = desc.physical_start;
        let top = start + desc.number_of_pages * pearboot_core::PAGE_SIZE;
        if start < end && top > base {
            console.puts("pearboot:   ");
            console.hex("    start ", start);
            console.hex("    end ", top);
            console.puts("    type ");
            console.puts(mem_type_name(desc.r#type));
            console.puts("\n");
        }
        off += desc_size;
    }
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

/// Read the SMBIOS Type 1 UUID while UEFI firmware owns and maps its tables.
/// XNU's platform expert uses `/efi/platform/system-id` to publish its host
/// UUID; without it, CoreFoundation's by-host preferences can wait forever for
/// `gethostuuid()` on platforms that do not synthesize an identity themselves.
fn firmware_system_uuid(tables: &[ConfigTable]) -> Option<[u8; 16]> {
    for version in [devtree::SmbiosVersion::V3, devtree::SmbiosVersion::V2] {
        let Some(table) = tables.iter().find(|table| table.guid == *version.guid()) else {
            continue;
        };
        let Ok(entrypoint_address) = usize::try_from(table.table) else {
            continue;
        };
        if entrypoint_address == 0 {
            continue;
        }
        let entrypoint_ptr = entrypoint_address as *const u8;

        // UEFI configuration-table pointers remain firmware-owned and mapped
        // until ExitBootServices. Read the short prefix first so the complete
        // entry point is only accessed after its advertised length is bounded.
        let prefix = unsafe { core::slice::from_raw_parts(entrypoint_ptr, 8) };
        let Some(entrypoint_len) = devtree::smbios_entrypoint_length(prefix, version) else {
            continue;
        };
        let entrypoint = unsafe { core::slice::from_raw_parts(entrypoint_ptr, entrypoint_len) };
        let Some((table_address, table_len)) = devtree::smbios_table_location(entrypoint, version)
        else {
            continue;
        };
        let Ok(table_address) = usize::try_from(table_address) else {
            continue;
        };
        if table_address == 0 {
            continue;
        }

        let smbios = unsafe { core::slice::from_raw_parts(table_address as *const u8, table_len) };
        if let Some(uuid) = devtree::smbios_system_uuid(smbios) {
            return Some(uuid);
        }
    }
    None
}

/// Copy the UEFI root bridge's bounded ACPI resource template into owned
/// storage. `Configuration()` returns a pool allocation terminated by EndTag;
/// this reads no more than the fixed descriptor limit before requiring it.
unsafe fn copy_root_resource_template(
    template: *const u8,
    segment: u16,
    output: &mut [PciRootResource],
) -> Result<usize, acpi::Error> {
    if template.is_null() {
        return Err(acpi::Error::InvalidResourceTemplate);
    }
    let mut bytes = [0u8; 46 * MAX_PCI_ROOT_RESOURCES + 2];
    let mut offset = 0usize;
    loop {
        if offset + 1 > bytes.len() {
            return Err(acpi::Error::InvalidResourceTemplate);
        }
        // SAFETY: UEFI Configuration() guarantees a descriptor list ending in
        // EndTag; the parser bounds the maximum number and each descriptor.
        let tag = unsafe { *template.add(offset) };
        if tag & 0x80 == 0 {
            let descriptor_len = 1 + (tag as usize & 7);
            if offset + descriptor_len > bytes.len() {
                return Err(acpi::Error::InvalidResourceTemplate);
            }
            for index in 0..descriptor_len {
                bytes[offset + index] = unsafe { *template.add(offset + index) };
            }
            offset += descriptor_len;
            if (tag >> 3) & 0x0F == 0x0F {
                break;
            }
        } else {
            if offset + 3 > bytes.len() {
                return Err(acpi::Error::InvalidResourceTemplate);
            }
            let low = unsafe { *template.add(offset + 1) };
            let high = unsafe { *template.add(offset + 2) };
            let descriptor_len = 3 + u16::from_le_bytes([low, high]) as usize;
            if tag != 0x8A || descriptor_len != 46 || offset + descriptor_len > bytes.len() {
                return Err(acpi::Error::InvalidResourceTemplate);
            }
            for index in 0..descriptor_len {
                bytes[offset + index] = unsafe { *template.add(offset + index) };
            }
            offset += descriptor_len;
        }
    }

    let count = acpi::parse_pci_root_resources(&bytes[..offset], output)?;
    acpi::assign_root(&mut output[..count], segment, None)?;
    Ok(count)
}

/// Snapshot active PCI root-bridge windows from firmware before boot services
/// are exited. Prefer this active resource list; an incomplete snapshot
/// is discarded in its entirety before attempting direct AML evaluation.
fn collect_pci_root_resources(
    st: *mut efi::SystemTable,
    output: &mut [PciRootResource],
) -> usize {
    let mut handles: *mut efi::Handle = core::ptr::null_mut();
    let mut handle_count = 0usize;
    let bs = unsafe { (*st).boot_services };
    // SAFETY: `st` and its boot services are valid before ExitBootServices.
    let status = unsafe {
        ((*bs).locate_handle_buffer)(
            efi::BY_PROTOCOL,
            &PCI_ROOT_BRIDGE_IO_GUID as *const _ as *mut _,
            core::ptr::null_mut(),
            &mut handle_count,
            &mut handles,
        )
    };
    if status != efi::Status::SUCCESS || handles.is_null() {
        return 0;
    }
    if handle_count == 0 || handle_count > MAX_PCI_ROOT_BRIDGES {
        unsafe { ((*bs).free_pool)(handles.cast()); }
        return 0;
    }

    let mut used = 0usize;
    for index in 0..handle_count {
        let mut interface: *mut core::ffi::c_void = core::ptr::null_mut();
        let handle = unsafe { *handles.add(index) };
        let open_status = unsafe {
            ((*bs).handle_protocol)(
                handle,
                &PCI_ROOT_BRIDGE_IO_GUID as *const _ as *mut _,
                &mut interface,
            )
        };
        if open_status != efi::Status::SUCCESS || interface.is_null() {
            used = 0;
            break;
        }
        let protocol = interface as *mut EfiPciRootBridgeIo;
        let Some(configuration) = (unsafe { (*protocol).configuration }) else {
            used = 0;
            break;
        };
        let mut template: *mut u8 = core::ptr::null_mut();
        if unsafe { configuration(protocol, &mut template) } != efi::Status::SUCCESS
            || template.is_null()
        {
            used = 0;
            break;
        }

        let segment = unsafe { (*protocol).segment_number };
        if segment > u16::MAX as u32 {
            unsafe { ((*bs).free_pool)(template.cast()); }
            used = 0;
            break;
        }
        let segment = segment as u16;
        let remaining = &mut output[used..];
        let parsed = unsafe { copy_root_resource_template(template, segment, remaining) };
        let free_status = unsafe { ((*bs).free_pool)(template as *mut core::ffi::c_void) };
        if free_status.is_error() {
            // Do not publish resource data if firmware could not release its
            // temporary allocation cleanly.
            used = 0;
            break;
        }
        match parsed {
            Ok(count) if count != 0 => used += count,
            _ => {
                // A malformed root bridge invalidates the snapshot as a
                // whole; partial resource maps must never authorize BARs.
                used = 0;
                break;
            }
        }
    }

    unsafe {
        ((*bs).free_pool)(handles as *mut core::ffi::c_void);
    }
    if acpi::validate_root_topology(&output[..used]).is_err() { return 0; }
    used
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

/// By-host CFPreferences waits for IOPlatformUUID even on machines whose
/// SMBIOS Type 1 UUID is blank. Keep a per-machine identity in vendor NVRAM;
/// never bake an identity shared by every installation into the ISO.
fn fallback_system_uuid(st: &efi::SystemTable, console: &Console) -> [u8; 16] {
    use r_efi::protocols::rng;
    let mut vendor = efi::Guid::from_fields(
        0x45f1ab61,
        0xf682,
        0x4c90,
        0x83,
        0x98,
        &[0x1d, 0x73, 0x2b, 0xca, 0x07, 0xdf],
    );
    let mut name = (*b"PearOSSystemUUID\0").map(u16::from);
    let mut id = [0u8; 16];
    let mut size = id.len();
    // SAFETY: both firmware tables are live before ExitBootServices.
    let (rt, bs) = unsafe { (&*st.runtime_services, &*st.boot_services) };
    let status = (rt.get_variable)(
        name.as_mut_ptr(),
        &mut vendor,
        core::ptr::null_mut(),
        &mut size,
        id.as_mut_ptr().cast(),
    );
    if status == efi::Status::SUCCESS && size == id.len() && id[6] >> 4 == 4 && id[8] >> 6 == 2 {
        console.puts("pearboot: restored platform UUID from NVRAM\n");
        return id;
    }

    let mut guid = rng::PROTOCOL_GUID;
    let mut interface = core::ptr::null_mut();
    let found = (bs.locate_protocol)(&mut guid, core::ptr::null_mut(), &mut interface);
    let rng = interface.cast::<rng::Protocol>();
    let random = !is_error(found) && !rng.is_null() && {
        // SAFETY: LocateProtocol returned EFI_RNG_PROTOCOL; the output
        // buffer spans exactly the requested number of bytes.
        let get_rng = unsafe { (*rng).get_rng };
        !is_error(get_rng(
            rng,
            core::ptr::null_mut(),
            id.len(),
            id.as_mut_ptr(),
        ))
    };
    if !random {
        // Legacy firmware may lack EFI_RNG. This is a preferences namespace,
        // not a security token. Mix boot timing with the firmware boot count.
        let mut count = 0;
        let start = rdtsc();
        (bs.get_next_monotonic_count)(&mut count);
        id[..8].copy_from_slice(&start.to_le_bytes());
        id[8..].copy_from_slice(&(rdtsc() ^ count.rotate_left(17)).to_le_bytes());
    }
    id[6] = (id[6] & 0x0f) | 0x40;
    id[8] = (id[8] & 0x3f) | 0x80;
    let saved = (rt.set_variable)(
        name.as_mut_ptr(),
        &mut vendor,
        efi::VARIABLE_NON_VOLATILE | efi::VARIABLE_BOOTSERVICE_ACCESS,
        id.len(),
        id.as_mut_ptr().cast(),
    );
    if is_error(saved) {
        console.hex(
            "pearboot: using session platform UUID; NVRAM error ",
            saved.as_usize() as u64,
        );
    } else {
        console.puts("pearboot: saved platform UUID in NVRAM\n");
    }
    id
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

    // The device tree is written in place once the image run is reserved, so
    // its size is not known before planning; reserve its maximum instead.
    let (tables, ntables) = collect_config_tables(st);
    let mut system_id = firmware_system_uuid(&tables[..ntables]);
    if system_id.is_some() {
        console.puts("pearboot: SMBIOS system UUID available\n");
    } else {
        console.puts("pearboot: SMBIOS system UUID unavailable\n");
        // SAFETY: the UEFI entry point supplied the live system table.
        system_id = Some(fallback_system_uuid(unsafe { &*st }, console));
    }
    let mut mcfg_allocations = [McfgAllocation {
        base: 0,
        segment: 0,
        start_bus: 0,
        end_bus: 0,
    }; MAX_MCFG_ALLOCATIONS];
    let n_mcfg = match aml::collect_mcfg(unsafe { (*st).boot_services }, &tables[..ntables], &mut mcfg_allocations) {
        Ok(count) => count,
        Err(_) => {
            console.puts("pearboot: no valid ACPI MCFG; PCI will use config mechanism 1\n");
            0
        }
    };
    for allocation in &mcfg_allocations[..n_mcfg] {
        console.hex("pearboot: MCFG ECAM base ", allocation.base);
        console.hex(
            "pearboot: MCFG segment/bus range ",
            ((allocation.segment as u64) << 32)
                | ((allocation.start_bus as u64) << 8)
                | allocation.end_bus as u64,
        );
    }
    // SAFETY: `st` is valid; runtime services is a firmware pointer.
    let runtime_services = unsafe { (*st).runtime_services as u64 };
    // SAFETY: plain system-table field.
    let firmware_revision = unsafe { (*st).firmware_revision };
    let mut vendor_buf = [0u8; 128];
    let vendor = firmware_vendor(st, &mut vendor_buf);
    console.hex("pearboot: runtime services ", runtime_services);

    // Measure the clocks while firmware timing services still exist. XNU turns
    // these into every timer conversion it uses, so a value from CPUID/MSR
    // guesses that a virtual platform does not implement would make deadlines
    // fire at the wrong time.
    let bs = unsafe { &mut *(*st).boot_services };
    let initial_tsc = rdtsc();
    let hypervisor_clock = read_hypervisor_timing();
    if hypervisor_clock.is_some() {
        console.puts("pearboot: using hypervisor CPUID timing\n");
    }
    let tsc_hz = hypervisor_clock
        .map(|(tsc_hz, _)| tsc_hz)
        .or_else(|| measure_tsc(console, bs))
        .unwrap_or(0);
    let mut pci_root_resources = [PciRootResource {
        segment: 0,
        root_start_bus: 0,
        root_end_bus: 255,
        kind: 0,
        general_flags: 0,
        type_flags: 0,
        granularity: 0,
        minimum: 0,
        maximum: 0,
        translation: 0,
        length: 0,
    }; MAX_ALL_PCI_ROOT_RESOURCES];
    let mut routes = [acpi::PciIntxRoute::EMPTY; acpi::MAX_INTX_ROUTES];
    let mut n_routes = 0;
    let mut n_pci_resources = if cfg!(feature = "force-aml") {
        console.puts("pearboot: forcing AML PCI root discovery\n");
        0
    } else {
        collect_pci_root_resources(st, &mut pci_root_resources)
    };
    if n_pci_resources == 0 {
        console.puts("pearboot: trying ACPI AML PCI root resources\n");
        match aml::collect(bs, &tables[..ntables], &mut pci_root_resources, &mut routes, tsc_hz) {
            Ok((count, route_count, dynamic_count)) => {
                console.hex("pearboot: AML dynamically loaded definition blocks ", dynamic_count as u64);
                n_pci_resources = count;
                n_routes = route_count;
                console.puts("pearboot: PCI root resources from AML _CRS\n");
            }
            Err(reason) => {
                console.puts("pearboot: AML resource discovery unavailable: ");
                console.puts(reason);
                console.puts("\n");
            }
        }
    } else {
        console.puts("pearboot: PCI root resources from UEFI\n");
        if cfg!(feature = "intx-routes") {
            // Optional AML evaluation for INTx on a UEFI-first boot. Keep
            // firmware resource windows; accept routes only for the exact
            // same root bus apertures, never substitute a partial BAR map.
            let mut aml_windows = pci_root_resources;
            match aml::collect(bs, &tables[..ntables], &mut aml_windows, &mut routes, tsc_hz) {
                Ok((count, route_count, dynamic_count)) => {
                    console.hex("pearboot: AML dynamically loaded definition blocks ", dynamic_count as u64);
                    let uefi = &pci_root_resources[..n_pci_resources];
                    let aml = &aml_windows[..count];
                    let root_matches = |r: &PciRootResource, other: &[PciRootResource]| {
                        other.iter().any(|o| o.kind == 2 && r.segment == o.segment &&
                            r.root_start_bus == o.root_start_bus && r.root_end_bus == o.root_end_bus)
                    };
                    if aml.iter().filter(|r| r.kind == 2).all(|r| root_matches(r, uefi)) &&
                        uefi.iter().filter(|r| r.kind == 2).all(|r| root_matches(r, aml)) {
                        n_routes = route_count;
                    } else {
                        console.puts("pearboot: AML and UEFI root topology differ; ignoring INTx routes\n");
                    }
                }
                Err(reason) => {
                    console.puts("pearboot: optional AML routing unavailable: ");
                    console.puts(reason);
                    console.puts("\n");
                }
            }
        }
    }
    if n_pci_resources == 0 {
        console.puts("pearboot: PCI root resource map unavailable; BAR assignment remains read-only\n");
    } else {
        console.hex("pearboot: PCI root resource descriptors ", n_pci_resources as u64);
        for resource in &pci_root_resources[..n_pci_resources] {
            console.hex(
                "pearboot: PCI root resource kind/segment ",
                ((resource.kind as u64) << 32) | resource.segment as u64,
            );
            console.hex("pearboot: PCI root resource bus minimum ", resource.minimum);
            console.hex("pearboot: PCI root resource bus maximum ", resource.maximum);
            console.hex("pearboot: PCI root resource translation ", resource.translation);
            console.hex("pearboot: PCI root resource length ", resource.length);
        }
    }
    console.hex("pearboot: AML INTx routes ", n_routes as u64);
    let framebuffer = locate_framebuffer(bs);
    if let Some(fb) = framebuffer {
        console.hex("pearboot: GOP framebuffer ", fb.base);
        console.hex("pearboot: GOP size ", fb.size);
        console.hex("pearboot: GOP width ", fb.width as u64);
        console.hex("pearboot: GOP height ", fb.height as u64);
        console.hex("pearboot: GOP stride ", fb.stride as u64);
        console.hex("pearboot: GOP format ", fb.pixel_format as u64);
    } else {
        console.puts("pearboot: no supported GOP framebuffer; using serial\n");
    }
    let bus_hz = hypervisor_clock
        .map(|(_, bus_hz)| bus_hz)
        .or_else(|| measure_bus(console, bs))
        .unwrap_or(0);
    if tsc_hz != 0 {
        console.hex("pearboot: TSC frequency ", tsc_hz);
    }
    if bus_hz != 0 {
        console.hex("pearboot: APIC bus frequency ", bus_hz);
    }
    let clocks = Clocks {
        fsb_hz: FSB_FREQUENCY,
        bus_hz,
        tsc_hz,
        initial_tsc,
    };

    // -----------------------------------------------------------------
    // ESP configuration, OpenCore-style kext additions and boot-args.
    // All firmware file/NVRAM access happens here, while boot services are
    // still active. Kext buffers stay in pool memory until their payloads are
    // copied into the reserved structures tail below.
    // -----------------------------------------------------------------
    let mut nvram_boot_args = [0u8; bootargs::BOOT_LINE_LENGTH];
    let mut config_boot_args_buf = [0u8; bootcfg::MAX_BOOT_ARGS_LEN + 1];
    let mut config_boot = bootcfg::ConfigBootArgs::default();
    let mut config_source = "";
    let mut external: [Option<ExternalKext>; MAX_EXTERNAL_KEXTS] =
        core::array::from_fn(|_| None);
    let mut external_count = 0usize;

    let rt_ptr = unsafe { (*st).runtime_services };
    let nvram_len = if rt_ptr.is_null() {
        None
    } else {
        // SAFETY: the runtime-services table is valid before ExitBootServices.
        esp::read_boot_args_nvram(unsafe { &*rt_ptr }, &mut nvram_boot_args)
    };
    if let Some(len) = nvram_len {
        console.hex("pearboot: NVRAM boot-args bytes ", len as u64);
    } else {
        console.puts("pearboot: no NVRAM boot-args\n");
    }

    if let Some(root) = esp::locate_root(bs, image) {
        console.puts("pearboot: ESP filesystem available\n");
        let mut config_buffer: Option<esp::PoolBuffer> = None;
        for path in ["/EFI/pearboot/config.plist", "/EFI/OC/config.plist"] {
            match esp::read_file(bs, root, path, MAX_CONFIG_SIZE) {
                Ok(Some(buffer)) => {
                    config_source = path;
                    config_buffer = Some(buffer);
                    break;
                }
                Ok(None) => {}
                Err(status) => {
                    console.puts("pearboot: ESP config read error for ");
                    console.puts(path);
                    console.puts(" status ");
                    console.hex_inline("", status.as_usize() as u64);
                    console.puts("\n");
                }
            }
        }

        let mut kernel_add_present = false;
        if let Some(buffer) = config_buffer.as_ref() {
            console.puts("pearboot: reading config ");
            console.puts(config_source);
            console.puts("\n");
            match bootcfg::parse_config_boot_args(
                buffer.as_slice(),
                &mut config_boot_args_buf,
            ) {
                Ok(parsed) => {
                    config_boot = parsed;
                    console.puts("pearboot: config boot-args ");
                    if let Some(len) = parsed.value_len {
                        console.puts("set: ");
                        console.puts(
                            core::str::from_utf8(&config_boot_args_buf[..len]).unwrap_or("<invalid>"),
                        );
                    } else if parsed.delete {
                        console.puts("deleted");
                    } else {
                        console.puts("not present");
                    }
                    console.puts("\n");
                }
                Err(error) => {
                    console.puts("pearboot: config boot-args parse failed: ");
                    console.puts(match error {
                        bootcfg::Error::Plist(_) => "plist parse error",
                        bootcfg::Error::MissingRootDict => "root is not a dictionary",
                        bootcfg::Error::InvalidConfigShape => "invalid config shape",
                        bootcfg::Error::OutputTooSmall => "boot-args too long",
                        bootcfg::Error::InvalidEntry => "invalid entry",
                    });
                    console.puts("\n");
                }
            }
            let roots: &[&str] = if config_source.starts_with("/EFI/pearboot") {
                &["/EFI/pearboot/Kexts", "/EFI/OC/Kexts"]
            } else {
                &["/EFI/OC/Kexts", "/EFI/pearboot/Kexts"]
            };
            let config_slice = buffer.as_slice();
            match bootcfg::for_each_kernel_add(config_slice, |entry| {
                let bundle = entry.bundle_path.as_str();
                if !entry.enabled {
                    console.puts("pearboot: Kernel/Add disabled: ");
                    console.puts(bundle);
                    console.puts("\n");
                    return;
                }
                let plist = entry
                    .plist_path
                    .as_ref()
                    .map(|path| path.as_str())
                    .unwrap_or("Contents/Info.plist");
                let executable = entry.executable_path.as_ref().map(|path| path.as_str());
                let arch = entry.arch.as_ref().map(|value| value.as_str());
                load_esp_kext(
                    console,
                    bs,
                    root,
                    roots,
                    bundle,
                    plist,
                    executable,
                    arch,
                    &mut external,
                    &mut external_count,
                );
            }) {
                Ok(report) => {
                    kernel_add_present = report.present;
                    console.hex("pearboot: Kernel/Add entries ", report.total as u64);
                    console.puts(if report.present {
                        "pearboot: Kernel/Add present; directory scan skipped\n"
                    } else {
                        "pearboot: Kernel/Add absent; scanning kext directories\n"
                    });
                }
                Err(error) => {
                    console.puts("pearboot: Kernel/Add parse failed: ");
                    console.puts(match error {
                        bootcfg::Error::Plist(pearboot_core::plist::Error::Unsupported) => {
                            "binary plists are unsupported"
                        }
                        bootcfg::Error::Plist(_) => "plist parse error",
                        bootcfg::Error::MissingRootDict => "root is not a dictionary",
                        bootcfg::Error::InvalidConfigShape => "Kernel/Add is not an array",
                        bootcfg::Error::OutputTooSmall => "output too small",
                        bootcfg::Error::InvalidEntry => "invalid Kernel/Add entry",
                    });
                    console.puts("\n");
                }
            }
        } else {
            console.puts("pearboot: no ESP config.plist; scanning kext directories\n");
        }

        if !kernel_add_present {
            for directory in ["/EFI/OC/Kexts", "/EFI/pearboot/Kexts"] {
                scan_esp_kext_dir(
                    console,
                    bs,
                    root,
                    directory,
                    &mut external,
                    &mut external_count,
                );
            }
        }
        if let Some(buffer) = config_buffer.take() {
            buffer.free(bs);
        }
        esp::close_root(bs, root);
    } else {
        console.puts("pearboot: no ESP filesystem; using embedded kexts\n");
    }
    console.hex("pearboot: ESP kexts loaded ", external_count as u64);

    let mut kext_entries =
        [KextEntry::EMPTY; pearboot_core::payload::MAX_BOOTER_KEXTS];
    let kext_count = assemble_kexts(console, &external, &mut kext_entries);
    let mut payload_blobs =
        [(&[][..], &[][..], &[][..]); pearboot_core::payload::MAX_BOOTER_KEXTS];
    let payload_count = booter_payload_blobs(&kext_entries[..kext_count], &mut payload_blobs);
    let payload_reservation = pearboot_core::PAGE_SIZE
        + pearboot_core::payload::reservation_bytes(
            &payload_blobs[..payload_count],
            PEARBOOT_RAMDISK,
        );

    // Snapshot independently of the PCI discovery path, including on OVMF
    // systems that supply all PCI windows through EFI Configuration().
    let snapshot = if cfg!(feature = "aml-runtime") {
        Some(aml::snapshot(bs, &tables[..ntables]).map_err(|reason| {
            console.puts("pearboot: AML snapshot failed: ");
            console.puts(reason);
            console.puts("\n");
            efi::Status::LOAD_ERROR
        })?)
    } else { None };
    let aml_tables = snapshot.as_ref().map_or(&[][..], |s| s.bytes.as_slice());
    // Add the property name, length and aligned data to the base tree budget.
    let devtree_capacity = DEVICE_TREE_MAX as u64 + if n_routes != 0 { (36 + n_routes * acpi::INTX_SOURCE_RECORD_SIZE) as u64 } else { 0 } + if cfg!(feature = "vtd-remap") { pearboot_core::dmar::Topology::IR_HANDOFF_MAX as u64 + 64 } else { 0 } + if snapshot.is_some() {
        36 + aml_tables.len().next_multiple_of(4) as u64
    } else { 0 };

    let layout = plan::plan(
        &macho,
        payload_reservation,
        devtree_capacity,
        MAP_BUFFER_BYTES,
    )
    .map_err(|_| {
        console.puts("pearboot: cannot plan image\n");
        efi::Status::LOAD_ERROR
    })?;

    if !arch::fits_u32(layout.entry_phys)
        || !arch::fits_u32(layout.bootargs)
        || !arch::fits_u32(layout.stack_top)
        || !arch::fits_u32(layout.devtree)
        || !arch::fits_u32(layout.memory_map)
        || !arch::fits_u32(layout.efi_tables)
        || !arch::fits_u32(layout.stub)
    {
        console.puts("pearboot: image does not fit in 32-bit physical space\n");
        return Err(efi::Status::LOAD_ERROR);
    }
    let pages = layout.total_size / pearboot_core::PAGE_SIZE;
    let run_end = layout.base + layout.total_size;
    // The run holds the kernel's `__TEXT` and the hand-off stub, both executed
    // before XNU installs its own page tables, so request executable pages.
    //
    // Firmware often keeps boot-services data and ACPI NVS inside the low
    // physical range XNU is linked against (`AllocateAddress` only accepts
    // EfiConventionalMemory). Those pages are dead after ExitBootServices, so
    // fall back to reserving just the structures tail now and copy the
    // segments once boot services are gone.
    let mut tail_only = false;
    match alloc_pages_at(bs, layout.base, pages, efi::LOADER_CODE) {
        Ok(addr) if addr == layout.base => {}
        _ => {
            let tail_pages = (run_end - layout.kernel_end) / pearboot_core::PAGE_SIZE;
            match alloc_pages_at(bs, layout.kernel_end, tail_pages, efi::LOADER_CODE) {
                Ok(addr) if addr == layout.kernel_end => {
                    tail_only = true;
                    console.hex("pearboot: reserving structures tail at ", layout.kernel_end);
                }
                Ok(addr) => {
                    console.hex("pearboot: firmware moved image to ", addr);
                    return Err(efi::Status::LOAD_ERROR);
                }
                Err(_) => {
                    console.hex("pearboot: cannot reserve physical image at ", layout.base);
                    console.hex("pearboot: pages ", pages);
                    dump_conflicts(console, bs, layout.base, layout.total_size);
                    return Err(efi::Status::OUT_OF_RESOURCES);
                }
            }
        }
    }
    console.hex("pearboot: image base ", layout.base);
    console.hex("pearboot: image size ", layout.total_size);

    if !tail_only {
        copy_segments(console, &layout)?;
    }

    // Pin the EFI tables in low conventional memory before the final device
    // tree records the runtime-services table address.
    prepare_efi_tables(console, bs, st, &layout)?;
    let pinned_runtime_services = layout.efi_tables + EFI_TABLES_RT_OFFSET;

    // Place the booter kext payloads and build the memory-map entries they
    // describe. This has to happen before the device tree is written, because
    // the entries carry the physical addresses.
    let mut mmap_buf = [devtree::MemoryMapEntry::EMPTY; MAX_MEMORY_MAP_ENTRIES];
    let mmap_len = collect_memory_map(
        console,
        &kext_entries[..kext_count],
        &payload_blobs[..payload_count],
        PEARBOOT_RAMDISK,
        &layout,
        &mut mmap_buf,
    )?;
    // The payloads now live in the reserved tail; return the ESP file buffers
    // to firmware before ExitBootServices.
    for slot in external.iter_mut().flatten() {
        slot.free(bs);
    }
    if mmap_len != 0 {
        console.hex("pearboot: memory-map entries ", mmap_len as u64);
    }

    // Write the final device tree at its planned physical address. The plan
    // reserved `devtree_capacity` bytes for it.
    #[cfg(feature = "vtd-remap")]
    let mut vtd = [0u8; pearboot_core::dmar::Topology::IR_HANDOFF_MAX];
    #[cfg(not(feature = "vtd-remap"))]
    let vtd = [];
    #[cfg(feature = "vtd-remap")]
    let vtd_size = {
        let ptr = layout.memory_map as *mut u8;
        let (size, _, stride, _) = get_memory_map(bs, ptr, MAP_BUFFER_BYTES as usize)?;
        if size > MAP_BUFFER_BYTES as usize { return Err(efi::Status::LOAD_ERROR); }
        // The AML snapshot owns the active EFI pool allocator for the
        // bounded Topology parser. Only the fixed record survives this call.
        let map = unsafe { core::slice::from_raw_parts(ptr, size) };
        vtd_firmware::FirmwareMap::new(map, stride)
            .and_then(|map| map.collect(&tables[..ntables], &pci_root_resources[..n_pci_resources], &mcfg_allocations[..n_mcfg], &mut vtd))
            .map_err(|reason| {
                console.puts("pearboot: VT-d topology rejected: ");
                console.puts(reason);
                console.puts("\n");
                efi::Status::LOAD_ERROR
            })?
    };
    #[cfg(not(feature = "vtd-remap"))]
    let vtd_size = 0;
    if vtd_size != 0 {
        console.hex("pearboot: validated VT-d interrupt-remapping handoff bytes ",
            vtd_size as u64);
    }
    let dt = devtree::build_with_platform_id(
        // SAFETY: the page range was allocated as part of the image run and is
        // `devtree_capacity` bytes long.
        unsafe {
            core::slice::from_raw_parts_mut(layout.devtree as *mut u8, devtree_capacity as usize)
        },
        vendor,
        firmware_revision,
        clocks,
        &mmap_buf[..mmap_len],
        &tables[..ntables],
        pinned_runtime_services,
        framebuffer,
        &mcfg_allocations[..n_mcfg],
        &pci_root_resources[..n_pci_resources],
        &routes[..n_routes],
        aml_tables,
        &vtd[..vtd_size],
        system_id.as_ref(),
    )
    .map_err(|_| efi::Status::LOAD_ERROR)?;
    drop(snapshot);
    if dt as u64 > devtree_capacity {
        console.puts("pearboot: device tree overflowed its reservation\n");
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

    // Compose the XNU command line: feature-derived pearBoot defaults first,
    // then the user's OpenCore-style arguments (config.plist NVRAM/Add or the
    // Apple NVRAM boot-args variable). A user key replaces the default token
    // with the same key, so serial=0 or rd=disk0s2 still override defaults.
    let effective_user_args: &[u8] = if let Some(len) = config_boot.value_len {
        &config_boot_args_buf[..len]
    } else if config_boot.delete {
        &[]
    } else if let Some(len) = nvram_len {
        &nvram_boot_args[..len]
    } else {
        &[]
    };
    let user_args = match core::str::from_utf8(effective_user_args) {
        Ok(text) => text,
        Err(_) => {
            console.puts("pearboot: ignoring invalid UTF-8 boot-args\n");
            ""
        }
    };
    let mut default_args_buf = [0u8; bootargs::BOOT_LINE_LENGTH];
    let default_args_len = bootcfg::default_boot_args(
        !PEARBOOT_RAMDISK.is_empty(),
        &mut default_args_buf,
    )
    .map_err(|_| efi::Status::LOAD_ERROR)?;
    let default_args =
        core::str::from_utf8(&default_args_buf[..default_args_len]).unwrap_or("");
    let mut final_args_buf = [0u8; bootargs::BOOT_LINE_LENGTH];
    let final_args_len = bootcfg::compose_boot_args(default_args, user_args, &mut final_args_buf)
        .map_err(|_| {
            console.puts("pearboot: composed boot-args exceed the XNU command-line limit\n");
            efi::Status::LOAD_ERROR
        })?;
    let final_args =
        core::str::from_utf8(&final_args_buf[..final_args_len]).unwrap_or("");
    console.puts("pearboot: boot-args source ");
    console.puts(if config_boot.value_len.is_some() {
        config_source
    } else if config_boot.delete {
        "config.plist (deleted)"
    } else if nvram_len.is_some() {
        "NVRAM"
    } else {
        "defaults only"
    });
    console.puts("\n");
    console.puts("pearboot: boot-args default: ");
    console.puts(default_args);
    console.puts("\n");
    if !user_args.is_empty() {
        console.puts("pearboot: boot-args user: ");
        console.puts(user_args);
        console.puts("\n");
    }
    console.puts("pearboot: boot-args final: ");
    console.puts(final_args);
    console.puts("\n");

    // Mirror OpenCore's NVRAM Delete/Add processing for boot-args. The merged
    // command line above is still what XNU receives, so the built-in serial
    // and console arguments cannot be lost even if config.plist deletes the
    // variable.
    if !rt_ptr.is_null() {
        // SAFETY: runtime services remain valid before ExitBootServices.
        let rt = unsafe { &*rt_ptr };
        if let Some(len) = config_boot.value_len {
            let result = if len == 0 {
                esp::write_boot_args_nvram(rt, None, true)
            } else {
                esp::write_boot_args_nvram(rt, Some(&config_boot_args_buf[..len]), false)
            };
            match result {
                Ok(()) => console.puts("pearboot: updated NVRAM boot-args from config.plist\n"),
                Err(status) => {
                    console.puts("pearboot: NVRAM boot-args update failed status ");
                    console.hex_inline("", status.as_usize() as u64);
                    console.puts("\n");
                }
            }
        } else if config_boot.delete {
            match esp::write_boot_args_nvram(rt, None, true) {
                Ok(()) => console.puts("pearboot: deleted NVRAM boot-args\n"),
                Err(status) => {
                    console.puts("pearboot: NVRAM boot-args delete failed status ");
                    console.hex_inline("", status.as_usize() as u64);
                    console.puts("\n");
                }
            }
        }
    }

    let mut args = BootArgs::new();
    args.command_line(&final_args_buf[..final_args_len])
        .map_err(|_| efi::Status::LOAD_ERROR)?;
    args.set_device_tree(layout.devtree as u32, dt as u32);
    args.set_memory_map(
        map_ptr as u32,
        map_size as u32,
        desc_size as u32,
        desc_version,
    );
    args.set_fsb_frequency(FSB_FREQUENCY);
    args.set_physical_memory_size(total_ram);
    if let Some(framebuffer) = framebuffer {
        args.set_video_v1(framebuffer);
    }

    // Runtime services are packed just above pearBoot's reserved run. XNU only
    // keeps identity mappings below physfree, so extend `ksize` to cover this
    // window; the pages hold nothing of ours because efi_init remaps them to
    // the real firmware runtime pages.
    let rt_va_base = align_up(layout.stack_top, 0x0020_0000);
    let rmap = apply_runtime_map(map_ptr, map_size, desc_size, rt_va_base);
    let mut ksize = plan::page_align_up(rmap.va_end - layout.base);
    args.set_kernel_range(layout.base as u32, ksize as u32);
    args.set_efi_system_table(layout.efi_tables as u32);
    args.set_efi_runtime_pages(rmap.phys_start_pg, rmap.phys_count);
    args.set_efi_runtime_virtual_page(rmap.virt_pg);
    console.hex("pearboot: runtime VA base ", rmap.va_base);
    console.hex("pearboot: runtime VA end ", rmap.va_end);
    console.hex("pearboot: kernel size ", ksize);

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
        let rmap = apply_runtime_map(map_ptr, map_size, desc_size, rt_va_base);
        ksize = ksize.max(plan::page_align_up(rmap.va_end - layout.base));
        args.set_kernel_range(layout.base as u32, ksize as u32);
        args.set_efi_runtime_pages(rmap.phys_start_pg, rmap.phys_count);
        args.set_efi_runtime_virtual_page(rmap.virt_pg);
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

    // Firmware converted its runtime entry points to the packed virtual window.
    // Our pinned copy still holds the physical pointers, so refresh it before
    // XNU maps and calls the runtime services.
    let rt_copy = (layout.efi_tables + EFI_TABLES_RT_OFFSET) as *mut efi::RuntimeServices;
    // SAFETY: `rs` is the firmware runtime table (still identity mapped) and
    // the destination is the pinned page inside our reserved run.
    unsafe {
        core::ptr::copy_nonoverlapping(
            rs as *const u8,
            rt_copy as *mut u8,
            core::mem::size_of::<efi::RuntimeServices>(),
        );
    }
    console.puts("pearboot: runtime table refreshed\n");

    // Deferred copy: the segment range overlapped firmware boot-services
    // memory, which is no longer in use at this point.
    if tail_only {
        copy_segments(console, &layout)?;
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

/// Copy every Mach-O segment to its masked physical destination.
///
/// The kernel is *not* copied contiguously from file offset 0: each segment
/// lands at its own masked physical address. Safe to call after
/// ExitBootServices as long as the source image (this UEFI application) does
/// not overlap the destination run.
fn copy_segments(console: &Console, layout: &plan::Layout) -> Result<(), efi::Status> {
    for p in layout.placements() {
        if p.source_offset.saturating_add(p.source_len) > KERNEL.len() as u64 {
            console.puts("pearboot: segment exceeds kernel file\n");
            return Err(efi::Status::LOAD_ERROR);
        }
        let src = unsafe { KERNEL.as_ptr().add(p.source_offset as usize) };
        let dst = p.dst_phys as *mut u8;
        // SAFETY: each destination was validated by `plan` and the source
        // range was checked above. In the deferred path the destination is
        // firmware boot-services memory that is dead after ExitBootServices.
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
    Ok(())
}

/// Copy the EFI system table, runtime services and configuration table array
/// into the pinned low page. OVMF keeps the originals above 1 GiB inside
/// runtime-services pages that XNU's physmap and its `& 0x3fffffff` efiboot
/// conversion cannot reach.
fn prepare_efi_tables(
    console: &Console,
    bs: &mut efi::BootServices,
    st: *mut efi::SystemTable,
    layout: &plan::Layout,
) -> Result<(), efi::Status> {
    let page = layout.efi_tables as *mut u8;
    let st_copy = page as *mut efi::SystemTable;
    // SAFETY: the sources are firmware tables valid until ExitBootServices;
    // the destination is the reserved structure page.
    unsafe {
        let st_size = core::mem::size_of::<efi::SystemTable>();
        let rt_size = core::mem::size_of::<efi::RuntimeServices>();
        if st_size > EFI_TABLES_RT_OFFSET as usize
            || rt_size > (EFI_TABLES_CFG_OFFSET - EFI_TABLES_RT_OFFSET) as usize
            || MAX_CONFIG_TABLES * core::mem::size_of::<efi::ConfigurationTable>()
                > (pearboot_core::PAGE_SIZE - EFI_TABLES_CFG_OFFSET) as usize
        {
            console.puts("pearboot: EFI table copy does not fit one page\n");
            return Err(efi::Status::LOAD_ERROR);
        }
        core::ptr::copy_nonoverlapping(
            st as *const u8,
            page.add(EFI_TABLES_ST_OFFSET as usize),
            st_size,
        );
        let rt = (*st).runtime_services;
        if rt.is_null() {
            console.puts("pearboot: no EFI runtime services table\n");
            return Err(efi::Status::LOAD_ERROR);
        }
        core::ptr::copy_nonoverlapping(
            rt as *const u8,
            page.add(EFI_TABLES_RT_OFFSET as usize),
            rt_size,
        );

        let count = (*st).number_of_table_entries.min(MAX_CONFIG_TABLES);
        if count > 0 {
            let cfg = (*st).configuration_table;
            if cfg.is_null() {
                console.puts("pearboot: EFI configuration table is null\n");
                return Err(efi::Status::LOAD_ERROR);
            }
            core::ptr::copy_nonoverlapping(
                cfg as *const u8,
                page.add(EFI_TABLES_CFG_OFFSET as usize),
                count * core::mem::size_of::<efi::ConfigurationTable>(),
            );
        }

        // XNU dereferences SystemTable->RuntimeServices directly, so it must be
        // a kernel VA. The pinned page is below physfree, hence identity-mapped.
        let rt_phys = layout.efi_tables + EFI_TABLES_RT_OFFSET;
        (*st_copy).runtime_services = (KERNEL_BASE | rt_phys) as *mut efi::RuntimeServices;
        (*st_copy).configuration_table =
            (layout.efi_tables + EFI_TABLES_CFG_OFFSET) as *mut efi::ConfigurationTable;
        (*st_copy).number_of_table_entries = count;

        // XNU verifies the system-table checksum; editing the pointers
        // invalidated the firmware's value.
        (*st_copy).hdr.crc32 = 0;
        let mut crc = 0u32;
        let status = (bs.calculate_crc32)(
            st_copy as *mut core::ffi::c_void,
            (*st_copy).hdr.header_size as usize,
            &mut crc,
        );
        if is_error(status) {
            console.puts("pearboot: CalculateCrc32 failed\n");
            return Err(status);
        }
        (*st_copy).hdr.crc32 = crc;
        console.hex("pearboot: EFI tables at ", layout.efi_tables);
        console.hex("pearboot: EFI config entries ", count as u64);
    }
    Ok(())
}

#[derive(Clone, Copy)]
struct RuntimeMap {
    va_base: u64,
    va_end: u64,
    virt_pg: u64,
    phys_start_pg: u32,
    phys_count: u32,
}

/// Give every runtime descriptor a packed kernel VA just above pearBoot's run
/// and report the physical range XNU needs for `bootloader_valid_page`.
fn apply_runtime_map(
    map_ptr: *mut u8,
    map_size: usize,
    desc_size: usize,
    va_base: u64,
) -> RuntimeMap {
    let mut cursor = va_base;
    let mut min_phys = u32::MAX;
    let mut max_phys = 0u32;
    let mut off = 0usize;
    while off + desc_size <= map_size {
        // SAFETY: GetMemoryMap wrote descriptors of `desc_size` bytes each.
        let desc = unsafe { &mut *(map_ptr.add(off) as *mut efi::MemoryDescriptor) };
        desc.virtual_start = desc.physical_start;
        if (desc.attribute & efi::MEMORY_RUNTIME) != 0 {
            desc.virtual_start = KERNEL_BASE | cursor;
            cursor = cursor.saturating_add(
                desc.number_of_pages
                    .saturating_mul(pearboot_core::PAGE_SIZE),
            );
            let start_pg = (desc.physical_start / pearboot_core::PAGE_SIZE) as u32;
            let end_pg = start_pg.saturating_add(desc.number_of_pages as u32);
            min_phys = min_phys.min(start_pg);
            max_phys = max_phys.max(end_pg);
        }
        off += desc_size;
    }
    let (virt_pg, phys_start_pg, phys_count) = if min_phys == u32::MAX {
        (0, 0, 0)
    } else {
        (
            (va_base | KERNEL_BASE) / pearboot_core::PAGE_SIZE,
            min_phys,
            max_phys - min_phys,
        )
    };
    RuntimeMap {
        va_base,
        va_end: cursor,
        virt_pg,
        phys_start_pg,
        phys_count,
    }
}

fn align_up(v: u64, align: u64) -> u64 {
    (v + align - 1) & !(align - 1)
}

#[no_mangle]
// The UEFI entry point receives raw pointers by ABI; the firmware guarantees
// they are valid for the lifetime of the application.
#[allow(clippy::not_unsafe_ptr_arg_deref)]
pub extern "efiapi" fn efi_main(image: efi::Handle, st: *mut efi::SystemTable) -> efi::Status {
    let console = Console {
        // SAFETY: `st` is the valid UEFI system table.
        out: unsafe { (*st).con_out },
        serial: serial_present(),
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
