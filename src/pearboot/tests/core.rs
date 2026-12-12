// SPDX-License-Identifier: MIT

//! Host tests for pearBoot's pure core. These exercise Mach-O parsing against a
//! synthetic kernel and the exact `boot_args`/device-tree offsets.

use pearboot_core::bootargs::{BootArgs, BOOT_ARGS_SIZE, BOOT_LINE_LENGTH};
use pearboot_core::clock::Clocks;
use pearboot_core::devtree::{
    self, ConfigTable, MemoryMapEntry, ACPI_10_GUID, ACPI_20_GUID,
};
use pearboot_core::macho::{
    MachO, CPU_TYPE_X86_64, LC_SEGMENT_64, LC_UNIXTHREAD, MH_EXECUTE, MH_MAGIC_64,
    X86_THREAD_STATE64,
};
use pearboot_core::plan;

fn put_u32(v: &mut Vec<u8>, x: u32) {
    v.extend_from_slice(&x.to_le_bytes());
}
fn put_u64(v: &mut Vec<u8>, x: u64) {
    v.extend_from_slice(&x.to_le_bytes());
}

fn push_segment(
    out: &mut Vec<u8>,
    name: &[u8],
    vmaddr: u64,
    vmsize: u64,
    fileoff: u64,
    filesize: u64,
) {
    put_u32(out, LC_SEGMENT_64);
    put_u32(out, 72);
    let mut segname = [0u8; 16];
    segname[..name.len()].copy_from_slice(name);
    out.extend_from_slice(&segname);
    put_u64(out, vmaddr);
    put_u64(out, vmsize);
    put_u64(out, fileoff);
    put_u64(out, filesize);
    put_u32(out, 7);
    put_u32(out, 5);
    put_u32(out, 0);
    put_u32(out, 0);
}

fn synthetic_kernel() -> Vec<u8> {
    let mut cmds = Vec::new();
    // __HIB at 0xffffff8000100000, pstart-like entry inside it.
    push_segment(
        &mut cmds,
        b"__HIB",
        0xffff_ff80_0010_0000,
        0xc4000,
        0,
        0xc4000,
    );
    push_segment(
        &mut cmds,
        b"__TEXT",
        0xffff_ff80_0020_0000,
        0xc00000,
        0xc4000,
        0xc00000,
    );
    push_segment(
        &mut cmds,
        b"__DATA",
        0xffff_ff80_00e0_0000,
        0x310000,
        0xcc4000,
        0x310000,
    );

    let before = cmds.len();
    put_u32(&mut cmds, LC_UNIXTHREAD);
    let count = 42u32;
    let cmdsize = 16 + count * 4;
    put_u32(&mut cmds, cmdsize);
    put_u32(&mut cmds, X86_THREAD_STATE64);
    put_u32(&mut cmds, count);
    for i in 0..21u64 {
        let value = if i == 16 { 0xffff_ff80_0010_1000 } else { 0 };
        put_u64(&mut cmds, value);
    }
    assert_eq!(cmds.len() - before, cmdsize as usize);

    let mut out = Vec::new();
    put_u32(&mut out, MH_MAGIC_64);
    put_u32(&mut out, CPU_TYPE_X86_64 as u32);
    put_u32(&mut out, 3);
    put_u32(&mut out, MH_EXECUTE);
    put_u32(&mut out, 4);
    put_u32(&mut out, cmds.len() as u32);
    put_u32(&mut out, 0);
    put_u32(&mut out, 0);
    out.extend_from_slice(&cmds);
    out
}

#[test]
fn parses_synthetic_kernel() {
    let raw = synthetic_kernel();
    let m = MachO::parse(&raw).expect("parse");
    assert_eq!(m.nsegments, 3);
    assert_eq!(m.entry, 0xffff_ff80_0010_1000);
    let names: Vec<_> = m.segments().map(|s| s.name_str().to_string()).collect();
    assert_eq!(names, ["__HIB", "__TEXT", "__DATA"]);
}

#[test]
fn rejects_bad_magic_and_truncation() {
    let raw = synthetic_kernel();
    assert!(MachO::parse(&raw[..16]).is_err());
    let mut bad = raw.clone();
    bad[0] = 0;
    assert!(MachO::parse(&bad).is_err());
}

#[test]
fn plan_masks_link_addresses() {
    let raw = synthetic_kernel();
    let m = MachO::parse(&raw).expect("parse");
    let layout = plan::plan(&m, 0, 4096, 4096 * 24).expect("plan");
    assert_eq!(layout.base, 0x0010_0000);
    assert_eq!(layout.entry_phys, 0x0010_1000);
    assert_eq!(layout.bootargs, 0x0111_0000);
    assert_eq!(layout.placements().count(), 3);
    let text = layout
        .placements()
        .find(|p| p.name[..5] == *b"__TEX")
        .expect("__TEXT");
    assert_eq!(text.dst_phys, 0x0020_0000);
    assert_eq!(layout.total_size % pearboot_core::PAGE_SIZE, 0);
}

#[test]
fn bootargs_layout_and_defaults() {
    let mut a = BootArgs::new();
    assert_eq!(a.as_bytes().len(), BOOT_ARGS_SIZE);
    assert_eq!(a.revision(), 0);
    assert_eq!(a.version(), 2);
    assert_eq!(a.efi_mode(), 64);
    a.command_line(b"-v").unwrap();
    assert_eq!(&a.command_line_bytes()[..2], b"-v");
    a.set_kernel_range(0x100000, 0x17dc000);
    assert_eq!(a.kernel_range(), (0x100000, 0x17dc000));
    a.set_device_tree(0x18dc000, 1024);
    assert_eq!(a.device_tree(), (0x18dc000, 1024));
    a.set_memory_map(0x1900000, 400, 48, 1);
    assert_eq!(a.memory_map(), (0x1900000, 400, 48, 1));
    a.set_fsb_frequency(100_000_000);
    a.set_physical_memory_size(2 << 30);
    // Offset checks: FSB at 1152, memory size at 1144.
    assert_eq!(&a.as_bytes()[1152..1160], &100_000_000u64.to_le_bytes());
    assert_eq!(&a.as_bytes()[1144..1152], &(2u64 << 30).to_le_bytes());
    assert!(a.command_line(&vec![b'x'; BOOT_LINE_LENGTH]).is_err());
}

#[test]
fn devtree_contains_required_properties() {
    let tables = [
        ConfigTable {
            guid: ACPI_20_GUID,
            table: 0x7f00_0000,
        },
        ConfigTable {
            guid: ACPI_10_GUID,
            table: 0x7f00_1000,
        },
    ];
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"O\0V\0M\0F\0\0\0",
        0x10000,
        Clocks {
            fsb_hz: 100_000_000,
            bus_hz: 1_000_000_000,
            tsc_hz: 3_000_000_000,
            initial_tsc: 0x1234,
        },
        &[],
        &tables,
        0x7f00_2000,
    )
    .expect("build");
    assert!(len > 0);
    // Find "FSBFrequency" and "random-seed" and the aliases.
    let hay = &buf[..len];
    let contains = |needle: &[u8]| hay.windows(needle.len()).any(|w| w == needle);
    assert!(contains(b"FSBFrequency"));
    assert!(contains(b"random-seed"));
    assert!(contains(b"ACPI_20"));
    assert!(contains(b"compatible"));
    assert!(contains(b"runtime-services"));
    assert!(contains(b"TSCFrequency"));
    assert!(contains(b"InitialTSC"));
    // GUID string formatting.
    let mut out = [0u8; 37];
    assert_eq!(
        pearboot_core::devtree::Builder::guid_string(&ACPI_20_GUID, &mut out),
        "8868E871-E4F1-11D3-BC22-0080C73C8881"
    );
}

#[test]
fn devtree_names_are_nul_terminated_and_lookup_works() {
    let tables = [ConfigTable {
        guid: ACPI_20_GUID,
        table: 0x7f00_0000,
    }];
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"O\0V\0M\0F\0\0\0",
        0x10000,
        Clocks {
            fsb_hz: 100_000_000,
            bus_hz: 1_000_000_000,
            tsc_hz: 3_000_000_000,
            initial_tsc: 0x1234,
        },
        &[],
        &tables,
        0x7f00_2000,
    )
    .expect("build");
    let tree = &buf[..len];

    // `FindChild()` in xnu/pexpert/gen/device_tree.c compares the `name`
    // property with strcmp, so every name value must include its terminator.
    let mut nodes = Vec::new();
    walk_names(tree, 0, &mut nodes);
    assert!(nodes.len() >= 5);

    // `/efi/platform`: same traversal order as SecureDTLookupEntry().
    let efi = find_child(tree, 0, "efi").expect("/efi");
    let platform = find_child(tree, efi, "platform").expect("/efi/platform");
    assert_eq!(
        property_value(tree, platform, "FSBFrequency").unwrap(),
        &100_000_000u64.to_le_bytes()
    );
    assert_eq!(
        property_value(tree, platform, "BusFrequency").unwrap(),
        &1_000_000_000u64.to_le_bytes()
    );
    assert_eq!(
        property_value(tree, platform, "TSCFrequency").unwrap(),
        &3_000_000_000u64.to_le_bytes()
    );
    assert_eq!(
        property_value(tree, platform, "InitialTSC").unwrap(),
        &0x1234u64.to_le_bytes()
    );
}

#[test]
fn devtree_omits_unmeasured_clocks() {
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"O\0V\0M\0F\0\0\0",
        0x10000,
        Clocks {
            fsb_hz: 100_000_000,
            ..Clocks::default()
        },
        &[],
        &[],
        0x7f00_2000,
    )
    .expect("build");
    let hay = &buf[..len];
    let contains = |needle: &[u8]| hay.windows(needle.len()).any(|w| w == needle);
    assert!(contains(b"FSBFrequency"));
    assert!(!contains(b"TSCFrequency"));
    assert!(!contains(b"InitialTSC"));
}

#[test]
fn devtree_memory_map_entries() {
    let map = [
        MemoryMapEntry::new_wide(b"RAMDisk", 0x0020_0000, 0x0040_0000),
        MemoryMapEntry::new(b"Driver-com.example.Pear", 0x0060_0000, 0x1000),
    ];
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"O\0V\0M\0F\0\0\0",
        0x10000,
        Clocks {
            fsb_hz: 100_000_000,
            ..Clocks::default()
        },
        &map,
        &[],
        0x7f00_2000,
    )
    .expect("build");
    let tree = &buf[..len];

    let chosen = find_child(tree, 0, "chosen").expect("/chosen");
    let mmap = find_child(tree, chosen, "memory-map").expect("/chosen/memory-map");

    // The RAM-disk path reads two 64-bit fields; Driver-* is _DeviceTreeBuffer
    // with two 32-bit fields (see devtree.rs).
    assert_eq!(
        property_value(tree, mmap, "RAMDisk").unwrap(),
        [
            0x0020_0000u64.to_le_bytes(),
            0x0040_0000u64.to_le_bytes()
        ]
        .concat()
        .as_slice()
    );
    assert_eq!(
        property_value(tree, mmap, "Driver-com.example.Pear").unwrap(),
        [0x0060_0000u32.to_le_bytes(), 0x1000u32.to_le_bytes()]
            .concat()
            .as_slice()
    );

    // Without entries there is no memory-map node at all.
    let len = devtree::build(
        &mut buf,
        b"O\0V\0M\0F\0\0\0",
        0x10000,
        Clocks {
            fsb_hz: 100_000_000,
            ..Clocks::default()
        },
        &[],
        &[],
        0x7f00_2000,
    )
    .expect("build");
    let tree = &buf[..len];
    let chosen = find_child(tree, 0, "chosen").expect("/chosen");
    assert!(find_child(tree, chosen, "memory-map").is_none());
}

fn walk_names(tree: &[u8], node: usize, out: &mut Vec<usize>) {
    let (_, children) = node_header(tree, node);
    out.push(node);
    let value = property_value(tree, node, "name").expect("name property");
    assert_eq!(
        value.last(),
        Some(&0),
        "name at {node:#x} is not NUL terminated"
    );
    let mut child = after_properties(tree, node);
    for _ in 0..children {
        walk_names(tree, child, out);
        child = skip_tree(tree, child);
    }
}

fn node_header(tree: &[u8], node: usize) -> (u32, u32) {
    (
        u32::from_le_bytes(tree[node..node + 4].try_into().unwrap()),
        u32::from_le_bytes(tree[node + 4..node + 8].try_into().unwrap()),
    )
}

fn property_value<'a>(tree: &'a [u8], node: usize, name: &str) -> Option<&'a [u8]> {
    let (props, _) = node_header(tree, node);
    let mut off = node + 8;
    for _ in 0..props {
        let prop_name = &tree[off..off + 32];
        let prop_name = &prop_name[..prop_name.iter().position(|&b| b == 0).unwrap_or(32)];
        let len = u32::from_le_bytes(tree[off + 32..off + 36].try_into().unwrap()) as usize;
        let value = &tree[off + 36..off + 36 + len];
        if prop_name == name.as_bytes() {
            return Some(value);
        }
        off += 36 + len.div_ceil(4) * 4;
    }
    None
}

fn after_properties(tree: &[u8], node: usize) -> usize {
    let (props, _) = node_header(tree, node);
    let mut off = node + 8;
    for _ in 0..props {
        let len = u32::from_le_bytes(tree[off + 32..off + 36].try_into().unwrap()) as usize;
        off += 36 + len.div_ceil(4) * 4;
    }
    off
}

fn skip_tree(tree: &[u8], node: usize) -> usize {
    let (_, children) = node_header(tree, node);
    let mut off = after_properties(tree, node);
    for _ in 0..children {
        off = skip_tree(tree, off);
    }
    off
}

fn find_child(tree: &[u8], node: usize, name: &str) -> Option<usize> {
    let (_, children) = node_header(tree, node);
    let mut child = after_properties(tree, node);
    for _ in 0..children {
        let value = property_value(tree, child, "name")?;
        if value.split(|&b| b == 0).next() == Some(name.as_bytes()) {
            return Some(child);
        }
        child = skip_tree(tree, child);
    }
    None
}

#[test]
fn devtree_buffer_too_small_is_error() {
    let mut buf = [0u8; 16];
    assert!(devtree::build(&mut buf, b"x\0", 0, Clocks::default(), &[], &[], 0).is_err());
}
