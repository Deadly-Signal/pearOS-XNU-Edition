// SPDX-License-Identifier: MIT

//! Host tests for pearBoot's pure core. These exercise Mach-O parsing against a
//! synthetic kernel and the exact `boot_args`/device-tree offsets.

use pearboot_core::acpi::{
    McfgAllocation, PciRootResource, MCFG_ALLOCATION_SIZE, PCI_ROOT_RESOURCE_RECORD_SIZE,
};
use pearboot_core::bootargs::{BootArgs, BOOT_ARGS_SIZE, BOOT_LINE_LENGTH};
use pearboot_core::clock::Clocks;
use pearboot_core::devtree::{
    self, ConfigTable, MemoryMapEntry, SmbiosVersion, ACPI_10_GUID, ACPI_20_GUID,
};
use pearboot_core::macho::{
    MachO, CPU_TYPE_X86_64, LC_SEGMENT_64, LC_UNIXTHREAD, MH_EXECUTE, MH_MAGIC_64,
    X86_THREAD_STATE64,
};
use pearboot_core::plan;
use pearboot_core::video::{Framebuffer, PIXEL_BGRX8};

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
    let fb = Framebuffer {
        base: 0xe000_0000,
        size: 16 * 1024 * 1024,
        width: 1024,
        height: 768,
        stride: 1024,
        pixel_format: PIXEL_BGRX8,
    };
    a.set_video_v1(fb);
    assert_eq!(a.video_v1(), [0xe000_0000, 1, 4096, 1024, 768, 32]);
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
        None,
        &[],
        &[],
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
        None,
        &[],
        &[],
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
fn devtree_publishes_smbios_platform_identity() {
    let system_id = [
        0x72, 0x64, 0x3a, 0x12, 0x44, 0x16, 0x4c, 0x97, 0x80, 0x1f, 0x55, 0x12, 0x20, 0xab, 0x7c,
        0x03,
    ];
    let mut buf = [0u8; 16384];
    let len = devtree::build_with_platform_id(
        &mut buf,
        b"OVMF\0",
        0,
        Clocks::default(),
        &[],
        &[],
        0,
        None,
        &[],
        &[],
        &[],
        &[],
        &[],
        Some(&system_id),
    )
    .expect("build");
    let tree = &buf[..len];
    let efi = find_child(tree, 0, "efi").expect("/efi");
    let platform = find_child(tree, efi, "platform").expect("/efi/platform");
    assert_eq!(
        property_value(tree, platform, "system-id").unwrap(),
        &system_id
    );
}

#[test]
fn smbios_entry_points_are_bounded_and_checksum_validated() {
    let mut v3 = [0u8; 24];
    v3[..5].copy_from_slice(b"_SM3_");
    v3[6] = 24;
    v3[7] = 3;
    v3[8] = 5;
    v3[12..16].copy_from_slice(&128u32.to_le_bytes());
    v3[16..24].copy_from_slice(&0x1234_5000u64.to_le_bytes());
    set_checksum(&mut v3, 5);
    assert_eq!(
        devtree::smbios_entrypoint_length(&v3[..8], SmbiosVersion::V3),
        Some(24)
    );
    assert_eq!(
        devtree::smbios_table_location(&v3, SmbiosVersion::V3),
        Some((0x1234_5000, 128))
    );

    let mut v2 = [0u8; 31];
    v2[..4].copy_from_slice(b"_SM_");
    v2[5] = 31;
    v2[6] = 2;
    v2[7] = 8;
    v2[16..21].copy_from_slice(b"_DMI_");
    v2[22..24].copy_from_slice(&64u16.to_le_bytes());
    v2[24..28].copy_from_slice(&0x000f_0000u32.to_le_bytes());
    set_checksum(&mut v2[16..31], 5);
    set_checksum(&mut v2, 4);
    assert_eq!(
        devtree::smbios_table_location(&v2, SmbiosVersion::V2),
        Some((0x000f_0000, 64))
    );

    v3[5] = v3[5].wrapping_add(1);
    assert_eq!(
        devtree::smbios_table_location(&v3, SmbiosVersion::V3),
        None
    );
    assert_eq!(
        devtree::smbios_table_location(&[0; 32], SmbiosVersion::V2),
        None
    );
}

#[test]
fn smbios_configuration_table_guids_match_uefi_specification() {
    assert_eq!(
        pearboot_core::devtree::SMBIOS_2_GUID,
        [
            0x31, 0x2d, 0x9d, 0xeb, 0x88, 0x2d, 0xd3, 0x11, 0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f,
            0xc1, 0x4d,
        ]
    );
    assert_eq!(
        pearboot_core::devtree::SMBIOS_3_GUID,
        [
            0x44, 0x15, 0xfd, 0xf2, 0x94, 0x97, 0x2c, 0x4a, 0x99, 0x2e, 0xe5, 0xbb, 0xcf, 0x20,
            0xe3, 0x94,
        ]
    );
}

#[test]
fn smbios_system_uuid_skips_unavailable_and_malformed_records() {
    let uuid = [
        0x72, 0x64, 0x3a, 0x12, 0x44, 0x16, 0x4c, 0x97, 0x80, 0x1f, 0x55, 0x12, 0x20, 0xab, 0x7c,
        0x03,
    ];
    let mut table = Vec::new();
    table.extend_from_slice(&[1, 24, 1, 0, 0, 0, 0, 0]);
    table.extend_from_slice(&[0; 16]);
    table.extend_from_slice(&[0, 0]);
    table.extend_from_slice(&[1, 24, 2, 0, 0, 0, 0, 0]);
    table.extend_from_slice(&uuid);
    table.extend_from_slice(&[0, 0]);
    table.extend_from_slice(&[127, 4, 0, 0, 0, 0]);
    assert_eq!(devtree::smbios_system_uuid(&table), Some(uuid));

    assert_eq!(devtree::smbios_system_uuid(&[1, 24, 0, 0]), None);
    assert_eq!(
        devtree::smbios_system_uuid(&[
            1, 24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        ]),
        None
    );
}

fn set_checksum(bytes: &mut [u8], checksum_index: usize) {
    bytes[checksum_index] = 0;
    let sum = bytes.iter().fold(0u8, |sum, byte| sum.wrapping_add(*byte));
    bytes[checksum_index] = 0u8.wrapping_sub(sum);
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
        None,
        &[],
        &[],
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
        None,
        &[],
        &[],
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
        None,
        &[],
        &[],
    )
    .expect("build");
    let tree = &buf[..len];
    let chosen = find_child(tree, 0, "chosen").expect("/chosen");
    assert!(find_child(tree, chosen, "memory-map").is_none());
}

#[test]
fn devtree_publishes_gop_framebuffer() {
    let fb = Framebuffer {
        base: 0xe000_0000,
        size: 16 * 1024 * 1024,
        width: 1024,
        height: 768,
        stride: 1024,
        pixel_format: PIXEL_BGRX8,
    };
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"OVMF\0",
        0x10000,
        Clocks::default(),
        &[],
        &[],
        0,
        Some(fb),
        &[],
        &[],
    )
    .expect("build");
    let tree = &buf[..len];
    let chosen = find_child(tree, 0, "chosen").expect("/chosen");
    assert_eq!(
        property_value(tree, chosen, "pearOS,framebuffer").unwrap(),
        &fb.to_device_tree_bytes()
    );
}

#[test]
fn devtree_preserves_large_unaligned_aml_property() {
    let tables = vec![0x5a; 16385];
    let mut buf = vec![0; 32768];
    let len = devtree::build_with_routes(&mut buf, b"OVMF\0", 0, Clocks::default(),
        &[], &[], 0, None, &[], &[], &[], &tables).unwrap();
    let tree = &buf[..len];
    let chosen = find_child(tree, 0, "chosen").unwrap();
    assert_eq!(property_value(tree, chosen, "pearOS,aml-tables"), Some(tables.as_slice()));
    assert!(find_child(tree, 0, "efi").is_some());
}

#[test]
fn devtree_preserves_parallel_interrupt_link_sources() {
    use pearboot_core::acpi::{PciIntxRoute, PciIntxSource};
    let direct = PciIntxRoute { segment: 0, bus: 0, device: 2, function: 0xff,
        pin: 1, flags: 7, gsi: 18, source: PciIntxSource::DIRECT };
    let linked = PciIntxRoute { device: 3, source: PciIntxSource::link("\\_SB_.PCI0.LNKA", 2).unwrap(), ..direct };
    let routes = [direct, linked];
    let mut buf = [0u8; 16384];
    let len = devtree::build_with_routes(&mut buf, b"OVMF\0", 0, Clocks::default(),
        &[], &[], 0, None, &[], &[], &routes, &[]).unwrap();
    let chosen = find_child(&buf[..len], 0, "chosen").unwrap();
    assert_eq!(property_value(&buf[..len], chosen, "pearOS,pci-intx-routes").unwrap(),
        [direct.encode(), linked.encode()].concat());
    assert_eq!(property_value(&buf[..len], chosen, "pearOS,pci-intx-source").unwrap(),
        [direct.source.encode(), linked.source.encode()].concat());
    assert!(PciIntxSource::link("LNKA", 0).is_none());
    assert!(PciIntxSource::link("\\_SB_.0NKA", 0).is_none());
    assert!(PciIntxSource::link("\\_SB_.LNKa", 0).is_none());
}

#[test]
fn devtree_publishes_mcfg_allocations() {
    let allocation = McfgAllocation {
        base: 0xe000_0000,
        segment: 0,
        start_bus: 0,
        end_bus: 255,
    };
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"OVMF\0",
        0x10000,
        Clocks::default(),
        &[],
        &[],
        0,
        None,
        &[allocation],
        &[],
    )
    .expect("build");
    let tree = &buf[..len];
    let chosen = find_child(tree, 0, "chosen").expect("/chosen");
    assert!(property_value(tree, chosen, "pearOS,aml-tables").is_none());
    let property = property_value(tree, chosen, "pearOS,pci-mcfg").unwrap();
    assert_eq!(property.len(), MCFG_ALLOCATION_SIZE);
    assert_eq!(
        u64::from_le_bytes(property[0..8].try_into().unwrap()),
        allocation.base
    );
    assert_eq!(&property[10..12], &[allocation.start_bus, allocation.end_bus]);
}

#[test]
fn devtree_publishes_pci_root_windows_without_losing_translation() {
    let resource = PciRootResource {
        segment: 3,
        root_start_bus: 32,
        root_end_bus: 63,
        kind: 0,
        general_flags: 1,
        type_flags: 0x0C,
        granularity: 0xFFFF_FFFF,
        minimum: 0x8000_0000,
        maximum: 0x8FFF_FFFF,
        translation: 0x1000_0000,
        length: 0x1000_0000,
    };
    let mut buf = [0u8; 16384];
    let len = devtree::build(
        &mut buf,
        b"OVMF\0",
        0x10000,
        Clocks::default(),
        &[],
        &[],
        0,
        None,
        &[],
        &[resource],
    )
    .expect("build");
    let tree = &buf[..len];
    let chosen = find_child(tree, 0, "chosen").expect("/chosen");
    let records = property_value(tree, chosen, "pearOS,pci-root-resources").unwrap();
    assert_eq!(records.len(), PCI_ROOT_RESOURCE_RECORD_SIZE);
    assert_eq!(u16::from_le_bytes(records[0..2].try_into().unwrap()), 3);
    assert_eq!(records[2], 0);
    assert_eq!(&records[5..8], &[32, 63, 1]);
    assert_eq!(
        u64::from_le_bytes(records[32..40].try_into().unwrap()),
        resource.translation
    );
    assert_eq!(
        u64::from_le_bytes(records[40..48].try_into().unwrap()),
        resource.length
    );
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
    assert!(devtree::build(&mut buf, b"x\0", 0, Clocks::default(), &[], &[], 0, None, &[], &[]).is_err());
}

// ---------------------------------------------------------------------------
// Booter payload layout
// ---------------------------------------------------------------------------

use pearboot_core::payload;

fn stub_blobs() -> ([u8; 300], [u8; 4096], &'static [u8]) {
    ([0u8; 300], [1u8; 4096], b"/pearboot/stub.kext\0")
}

#[test]
fn payload_places_blobs_back_to_back() {
    let (info, exec, path) = stub_blobs();
    let plan =
        payload::plan(0x20_0000, u64::MAX, &[(&info[..], &exec[..], path)], &[]).expect("plan");

    let kext = plan.kexts[0].expect("the one kext is placed");
    assert_eq!(plan.kext_count(), 1);
    assert_eq!(plan.entry_count(), 1, "no RAM disk means one entry");

    // Blobs follow each other exactly; the descriptor page is page aligned.
    assert_eq!(kext.info.paddr, 0x20_0000);
    assert_eq!(kext.info.length, 300);
    assert_eq!(kext.exec.paddr, 0x20_0000 + 300);
    assert_eq!(kext.exec.length, 4096);
    assert_eq!(kext.bundle_path.paddr, 0x20_0000 + 300 + 4096);
    assert_eq!(kext.bundle_path.length as usize, path.len());
    assert!(kext.file_info_page.is_multiple_of(payload::PAGE_SIZE));
    assert!(kext.file_info_page >= 0x20_0000 + 300 + 4096 + path.len() as u64);
    assert!(
        kext.end.is_multiple_of(payload::PAGE_SIZE),
        "the cursor moves past the page"
    );
}

#[test]
fn payload_reservation_matches_the_plan() {
    let (info, exec, path) = stub_blobs();
    let kexts = [(&info[..], &exec[..], path)];

    for ramdisk in [0usize, 1, 4095, 4096, 64 * 1024 * 1024] {
        let image = vec![0u8; ramdisk];
        let reserved = payload::reservation_bytes(&kexts, &image);
        // The plan starts at its own base, so the span it occupies must equal
        // what was reserved for it — that is the whole point of computing both.
        let plan = payload::plan(0, u64::MAX, &kexts, &image).expect("plan");
        assert_eq!(plan.reserved_bytes(), reserved, "ramdisk of {ramdisk} bytes");
    }
}

#[test]
fn payload_ram_disk_is_page_aligned_end_to_end() {
    let (info, exec, path) = stub_blobs();
    let kexts = [(&info[..], &exec[..], path)];

    // `mdevadd()` shifts both the base and the size right by 12, so an
    // unaligned image has to be rounded up, not rejected.
    let plan = payload::plan(0x20_0000, u64::MAX, &kexts, &[0u8; 5000]).expect("plan");
    let ramdisk = plan.ramdisk.expect("RAM disk is published");
    assert!(u64::from(ramdisk.paddr).is_multiple_of(payload::PAGE_SIZE));
    assert_eq!(u64::from(ramdisk.length), payload::page_align_up(5000));
    assert_eq!(plan.entry_count(), 2);

    // An empty image publishes no entry at all.
    let plan = payload::plan(0x20_0000, u64::MAX, &kexts, &[]).expect("plan");
    assert!(plan.ramdisk.is_none());
    assert_eq!(plan.entry_count(), 1);
}

#[test]
fn payload_rejects_what_does_not_fit() {
    let (info, exec, path) = stub_blobs();
    let kexts = [(&info[..], &exec[..], path)];

    // A base above the 32-bit physical range the kext descriptor can name.
    assert!(payload::plan(u32::MAX as u64 + 1, u64::MAX, &kexts, &[]).is_none());
    // A limit that cuts the payload short.
    assert!(payload::plan(0x20_0000, 0x20_1000, &kexts, &[]).is_none());
    // A base above the limit.
    assert!(payload::plan(0x20_0000, 0x20_0000, &kexts, &[]).is_none());
    // More kexts than the fixed table holds.
    let one = (&info[..], &exec[..], path);
    let many: [(&[u8], &[u8], &[u8]); payload::MAX_BOOTER_KEXTS + 1] =
        [one; payload::MAX_BOOTER_KEXTS + 1];
    assert!(payload::plan(0x20_0000, u64::MAX, &many, &[]).is_none());
}

#[test]
fn payload_spreads_several_kexts_without_overlap() {
    let (a_info, a_exec, _) = stub_blobs();
    let (b_info, b_exec, _) = stub_blobs();
    let image = [0u8; 8192];
    let plan = payload::plan(
        0x30_0000,
        u64::MAX,
        &[
            (&a_info[..], &a_exec[..], b"/a.kext\0"),
            (&b_info[..], &b_exec[..], b"/b.kext\0"),
        ],
        &image,
    )
    .expect("plan");

    assert_eq!(plan.kext_count(), 2);
    assert_eq!(plan.entry_count(), 3);
    let first = plan.kexts[0].expect("first");
    let second = plan.kexts[1].expect("second");
    assert!(first.end <= second.info.paddr as u64);
    assert!(second.end <= plan.ramdisk.expect("RAM disk").paddr as u64);
}

#[test]
fn payload_holds_the_real_booter_kext_set() {
    // The loader publishes eight kexts plus the root image; keep a check that
    // this set fits the planning table and stays inside the 32-bit range the
    // kernel's `_BooterKextFileInfo` can name.
    let (info, exec, path) = stub_blobs();
    let one = (&info[..], &exec[..], path);
    let kexts: [(&[u8], &[u8], &[u8]); 8] = [one, one, one, one, one, one, one, one];
    assert!(kexts.len() <= payload::MAX_BOOTER_KEXTS);

    let image = [0x11u8; 4096];
    let plan = payload::plan(0x20_0000, u64::MAX, &kexts, &image).expect("plan");
    assert_eq!(plan.kext_count(), 8);
    assert_eq!(plan.entry_count(), 9);

    let mut previous_end = 0x20_0000;
    for kext in plan.kexts.iter().flatten() {
        assert!(kext.info.paddr as u64 >= previous_end);
        previous_end = kext.end;
    }
    assert!(previous_end <= plan.ramdisk.expect("RAM disk").paddr as u64);
}

// ---------------------------------------------------------------------------
// XML plist parser
// ---------------------------------------------------------------------------

use pearboot_core::bootcfg;
use pearboot_core::kext;
use pearboot_core::plist;

#[test]
fn plist_parses_xml_with_entities_comments_and_arrays() {
    let xml = br#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- a comment before a key -->
    <key>CFBundleIdentifier</key>
    <string>com.example.kext &amp; more</string>
    <key>Flag</key>
    <true/>
    <key>Disabled</key>
    <false/>
    <key>Count</key>
    <integer>42</integer>
    <key>Nested</key>
    <dict>
        <key>List</key>
        <array>
            <string>one</string>
            <string>two</string>
        </array>
    </dict>
</dict>
</plist>"#;
    let doc = plist::Document::parse(xml).expect("parse");
    let root = doc.root().as_dict().expect("root dict");
    let mut buf = [0u8; 128];
    let len = root
        .get_str("CFBundleIdentifier", &mut buf)
        .expect("string")
        .expect("present");
    assert_eq!(&buf[..len], b"com.example.kext & more");
    assert_eq!(root.get("Flag").and_then(|n| n.as_bool()), Some(true));
    assert_eq!(root.get("Disabled").and_then(|n| n.as_bool()), Some(false));
    assert_eq!(root.get("Count").and_then(|n| n.as_integer()), Some(42));
    let nested = root.get("Nested").and_then(|n| n.as_dict()).expect("nested");
    let list = nested.get("List").and_then(|n| n.as_array()).expect("array");
    let values: Vec<String> = list
        .iter()
        .map(|item| {
            let mut value = [0u8; 32];
            let len = item.unwrap().decode_str(&mut value).unwrap().unwrap();
            String::from_utf8(value[..len].to_vec()).unwrap()
        })
        .collect();
    assert_eq!(values, ["one", "two"]);
}

#[test]
fn plist_rejects_binary_malformed_and_trailing_data() {
    assert_eq!(
        plist::Document::parse(b"bplist00....").err(),
        Some(plist::Error::Unsupported)
    );
    assert!(plist::Document::parse(b"<plist><dict><key>x</key></dict></plist>").is_err());
    assert_eq!(
        plist::Document::parse(b"<string>a</string><string>b</string>").err(),
        Some(plist::Error::TrailingData)
    );
    // UTF-8 BOM and self-closing empty string are accepted.
    let doc = plist::Document::parse(b"\xef\xbb\xbf<plist><dict><key>k</key><string/></dict></plist>")
        .expect("bom parse");
    let root = doc.root().as_dict().unwrap();
    let mut buf = [0u8; 8];
    assert_eq!(root.get_str("k", &mut buf).unwrap(), Some(0));
}

// ---------------------------------------------------------------------------
// Kext metadata, Mach-O selection and dependency ordering
// ---------------------------------------------------------------------------

fn kext_dict(fields: &str) -> Vec<u8> {
    format!("<plist><dict>{fields}</dict></plist>").into_bytes()
}

fn minimal_kext_macho() -> Vec<u8> {
    let mut raw = Vec::new();
    put_u32(&mut raw, MH_MAGIC_64);
    put_u32(&mut raw, CPU_TYPE_X86_64 as u32);
    put_u32(&mut raw, 3);
    raw.extend_from_slice(&0xb_u32.to_le_bytes()); // MH_KEXT_BUNDLE
    put_u32(&mut raw, 0); // ncmds
    put_u32(&mut raw, 0); // sizeofcmds
    put_u32(&mut raw, 0); // flags
    put_u32(&mut raw, 0); // reserved
    raw
}

fn fat_with_x86_64_slice(slice: &[u8]) -> Vec<u8> {
    let mut raw = Vec::new();
    raw.extend_from_slice(&0xcafe_babe_u32.to_be_bytes());
    raw.extend_from_slice(&2_u32.to_be_bytes());
    let i386_offset = 8 + 2 * 20;
    let x86_offset = i386_offset + 16;
    // i386 entry (not a valid kext slice, just occupies space).
    raw.extend_from_slice(&7_i32.to_be_bytes());
    raw.extend_from_slice(&3_i32.to_be_bytes());
    raw.extend_from_slice(&(i386_offset as u32).to_be_bytes());
    raw.extend_from_slice(&16_u32.to_be_bytes());
    raw.extend_from_slice(&4_u32.to_be_bytes());
    // x86_64 entry.
    raw.extend_from_slice(&CPU_TYPE_X86_64.to_be_bytes());
    raw.extend_from_slice(&3_i32.to_be_bytes());
    raw.extend_from_slice(&(x86_offset as u32).to_be_bytes());
    raw.extend_from_slice(&(slice.len() as u32).to_be_bytes());
    raw.extend_from_slice(&12_u32.to_be_bytes());
    raw.extend_from_slice(&[0u8; 16]);
    raw.extend_from_slice(slice);
    raw
}

#[test]
fn kext_info_plist_validation_rules() {
    let ok = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.driver</string>\
         <key>CFBundlePackageType</key><string>KEXT</string>\
         <key>CFBundleVersion</key><string>1.2.3</string>\
         <key>OSBundleCompatibleVersion</key><string>1.0</string>\
         <key>CFBundleExecutable</key><string>Driver</string>\
         <key>OSBundleLibraries</key><dict>\
           <key>com.apple.kpi.libkern</key><string>8.0.0</string>\
           <key>com.example.lib</key><string>1.0</string>\
         </dict>",
    );
    let info = kext::parse_info_plist(&ok).expect("valid");
    assert_eq!(info.identifier.as_str(), "com.example.driver");
    assert_eq!(info.version.as_str(), "1.2.3");
    assert!(info.declares_executable());
    assert!(info.has_library("com.example.lib"));
    assert_eq!(info.library_count, 2);

    // An executable needs at least one com.apple.kpi dependency.
    let no_kpi = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.driver</string>\
         <key>CFBundleVersion</key><string>1.0</string>\
         <key>CFBundleExecutable</key><string>Driver</string>\
         <key>OSBundleLibraries</key><dict>\
           <key>com.example.lib</key><string>1.0</string>\
         </dict>",
    );
    assert!(matches!(
        kext::parse_info_plist(&no_kpi),
        Err(kext::Error::MissingKpiDependency)
    ));

    // Codeless personality kexts are valid without libraries.
    let codeless = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.injector</string>\
         <key>CFBundleVersion</key><string>1.0</string>",
    );
    let info = kext::parse_info_plist(&codeless).expect("codeless");
    assert!(!info.declares_executable());

    let bad_compatible = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.driver</string>\
         <key>CFBundleVersion</key><string>1.0</string>\
         <key>OSBundleCompatibleVersion</key><string>2.0</string>",
    );
    assert!(matches!(
        kext::parse_info_plist(&bad_compatible),
        Err(kext::Error::CompatibleVersionTooHigh)
    ));
    let bad_type = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.driver</string>\
         <key>CFBundleVersion</key><string>1.0</string>\
         <key>CFBundlePackageType</key><string>KEXT</string>",
    );
    assert!(kext::parse_info_plist(&bad_type).is_ok());
    let not_kext = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.driver</string>\
         <key>CFBundleVersion</key><string>1.0</string>\
         <key>CFBundlePackageType</key><string>APPL</string>",
    );
    assert!(matches!(
        kext::parse_info_plist(&not_kext),
        Err(kext::Error::InvalidPackageType)
    ));
}

#[test]
fn kext_macho_validation_selects_thin_x86_64_slice() {
    let thin = minimal_kext_macho();
    let info = kext::parse_info_plist(&kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.driver</string>\
         <key>CFBundleVersion</key><string>1.0</string>\
         <key>CFBundleExecutable</key><string>Driver</string>\
         <key>OSBundleLibraries</key><dict>\
           <key>com.apple.kpi.libkern</key><string>8.0.0</string>\
         </dict>",
    ))
    .unwrap();
    let selected = kext::validate_executable(&info, &thin)
        .expect("valid")
        .expect("executable");
    assert_eq!(selected, thin.as_slice());
    let fat = fat_with_x86_64_slice(&thin);
    let selected = kext::validate_executable(&info, &fat)
        .expect("fat valid")
        .expect("executable");
    assert_eq!(selected, thin.as_slice());

    let mut wrong_arch = thin.clone();
    wrong_arch[4..8].copy_from_slice(&(7_i32.to_le_bytes()));
    assert!(matches!(
        kext::validate_kext_macho(&wrong_arch),
        Err(kext::Error::NotX86_64)
    ));
    let bad_magic = vec![0u8; 64];
    assert!(matches!(
        kext::validate_kext_macho(&bad_magic),
        Err(kext::Error::NotKextBundle)
    ));
    assert!(matches!(
        kext::validate_executable(&info, &[]),
        Err(kext::Error::MissingExecutable)
    ));
    // A fat container without any x86_64 slice is rejected.
    let mut only_i386 = Vec::new();
    only_i386.extend_from_slice(&0xcafe_babe_u32.to_be_bytes());
    only_i386.extend_from_slice(&1_u32.to_be_bytes());
    only_i386.extend_from_slice(&7_i32.to_be_bytes());
    only_i386.extend_from_slice(&3_i32.to_be_bytes());
    only_i386.extend_from_slice(&28_u32.to_be_bytes());
    only_i386.extend_from_slice(&32_u32.to_be_bytes());
    only_i386.extend_from_slice(&4_u32.to_be_bytes());
    only_i386.extend_from_slice(&[0u8; 32]);
    assert!(matches!(
        kext::select_x86_64_slice(&only_i386),
        Err(kext::Error::NoX86_64Slice)
    ));
}

#[test]
fn kext_dependency_ordering_reports_missing_incompatible_and_cycles() {
    let lib_info = |id: &str, version: &str, libs: &str| {
        kext_dict(&format!(
            "<key>CFBundleIdentifier</key><string>{id}</string>\
             <key>CFBundleVersion</key><string>{version}</string>\
             <key>OSBundleCompatibleVersion</key><string>1.0</string>\
             <key>CFBundleExecutable</key><string>Driver</string>\
             <key>OSBundleLibraries</key><dict>{libs}</dict>"
        ))
    };
    let a = lib_info(
        "com.example.A",
        "2.0",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>\
         <key>com.example.B</key><string>1.0</string>",
    );
    let b = lib_info(
        "com.example.B",
        "1.5",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>",
    );
    let infos: Vec<&[u8]> = vec![a.as_slice(), b.as_slice()];
    let mut order = [0usize; 8];
    let count = kext::order_kexts(&infos, &mut order).expect("order");
    assert_eq!(count, 2);
    assert_eq!(&order[..count], &[1, 0]);
    assert!(kext::first_dependency_problem(&infos).unwrap().is_none());

    // A missing library is reported as absent (not incompatible).
    let missing = lib_info(
        "com.example.Missing",
        "1.0",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>\
         <key>com.example.Absent</key><string>1.0</string>",
    );
    let problem = kext::first_dependency_problem(&[missing.as_slice()])
        .unwrap()
        .expect("problem");
    assert_eq!(problem.library.as_str(), "com.example.Absent");
    assert!(!problem.incompatible);

    // Requesting a version above the provider's CFBundleVersion is incompatible.
    let needs_newer = lib_info(
        "com.example.Newer",
        "1.0",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>\
         <key>com.example.B</key><string>9.0</string>",
    );
    let problem = kext::first_dependency_problem(&[needs_newer.as_slice(), b.as_slice()])
        .unwrap()
        .expect("problem");
    assert_eq!(problem.library.as_str(), "com.example.B");
    assert!(problem.incompatible);

    // A provider without OSBundleCompatibleVersion cannot satisfy XNU.
    let no_compatible = kext_dict(
        "<key>CFBundleIdentifier</key><string>com.example.B</string>\
         <key>CFBundleVersion</key><string>1.5</string>\
         <key>CFBundleExecutable</key><string>Driver</string>\
         <key>OSBundleLibraries</key><dict>\
           <key>com.apple.kpi.libkern</key><string>8.0</string>\
         </dict>",
    );
    let consumer = lib_info(
        "com.example.C",
        "1.0",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>\
         <key>com.example.B</key><string>1.0</string>",
    );
    let problem = kext::first_dependency_problem(&[consumer.as_slice(), no_compatible.as_slice()])
        .unwrap()
        .expect("problem");
    assert!(problem.incompatible);

    // Cycles are rejected by the ordering pass.
    let cyc_a = lib_info(
        "com.example.CycA",
        "1.0",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>\
         <key>com.example.CycB</key><string>1.0</string>",
    );
    let cyc_b = lib_info(
        "com.example.CycB",
        "1.0",
        "<key>com.apple.kpi.libkern</key><string>8.0</string>\
         <key>com.example.CycA</key><string>1.0</string>",
    );
    assert!(matches!(
        kext::order_kexts(&[cyc_a.as_slice(), cyc_b.as_slice()], &mut order),
        Err(kext::OrderError::Cycle)
    ));
}

#[test]
fn xnu_version_parsing_and_memory_map_names() {
    assert_eq!(
        kext::parse_version("1.9.8"),
        Some((1, 9, 8, 9, 0))
    );
    assert_eq!(
        kext::parse_version("1.0.0b1"),
        Some((1, 0, 0, 5, 1))
    );
    assert_eq!(
        kext::parse_version("10.0.0d1"),
        Some((10, 0, 0, 1, 1))
    );
    assert!(kext::parse_version("12345").is_none());
    assert!(kext::parse_version("1.2.3.4").is_none());
    assert!(kext::parse_version("1.2x").is_none());
    assert!(kext::parse_version("").is_none());

    let short = "com.example.a";
    let mut name = [0u8; 32];
    let len = kext::memory_map_kext_name(short, 0, &mut name);
    assert_eq!(&name[..len], b"Driver-com.example.a");
    let long_ids = [
        "com.apple.iokit.IOStorageFamily",
        "as.vit9696.WhateverGreen",
        "as.acidanthera.BlueToolFixup",
        "com.example.a.very.long.bundle.identifier.that.does.not.fit",
    ];
    let mut seen: Vec<Vec<u8>> = Vec::new();
    for (index, id) in long_ids.iter().enumerate() {
        let len = kext::memory_map_kext_name(id, index, &mut name);
        assert!(len <= 31, "property name exceeds 31 bytes: {len}");
        let value = name[..len].to_vec();
        assert!(value.starts_with(b"Driver-"));
        assert!(!seen.contains(&value));
        seen.push(value);
    }
    let mut hashed_a = [0u8; 32];
    let mut hashed_b = [0u8; 32];
    let len_a = kext::memory_map_kext_name_hashed("as.vit9696.WhateverGreen", 3, &mut hashed_a);
    let len_b = kext::memory_map_kext_name_hashed("as.vit9696.WhateverGreen", 4, &mut hashed_b);
    assert_ne!(hashed_a[..len_a], hashed_b[..len_b]);
    assert!(len_a <= 31 && len_b <= 31);
}

// ---------------------------------------------------------------------------
// OpenCore-style config and boot-args composition
// ---------------------------------------------------------------------------

#[test]
fn bootcfg_parses_nvram_boot_args_and_kernel_add() {
    let config = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>NVRAM</key><dict>
    <key>Add</key><dict>
      <key>{}</key><dict>
        <key>boot-args</key><string>-v custom=1</string>
      </dict>
    </dict>
  </dict>
  <key>Kernel</key><dict>
    <key>Add</key><array>
      <dict>
        <key>BundlePath</key><string>Lilu.kext</string>
        <key>Enabled</key><true/>
        <key>Arch</key><string>x86_64</string>
      </dict>
      <dict>
        <key>BundlePath</key><string>Disabled.kext</string>
        <key>Enabled</key><false/>
        <key>PlistPath</key><string>Contents/Info.plist</string>
        <key>ExecutablePath</key><string>Contents/MacOS/Disabled</string>
      </dict>
    </array>
  </dict>
</dict></plist>"#,
        bootcfg::APPLE_BOOT_VARS_GUID
    );
    let mut buf = [0u8; 256];
    let parsed = bootcfg::parse_config_boot_args(config.as_bytes(), &mut buf).expect("boot args");
    assert_eq!(parsed.value_len, Some(11));
    assert!(!parsed.delete);
    assert_eq!(&buf[..11], b"-v custom=1");

    let mut entries = 0usize;
    let mut first_bundle = String::new();
    let report = bootcfg::for_each_kernel_add(config.as_bytes(), |entry| {
        if entries == 0 {
            first_bundle = entry.bundle_path.as_str().to_string();
            assert!(entry.enabled);
            assert_eq!(entry.arch.as_ref().map(|a| a.as_str()), Some("x86_64"));
        } else {
            assert!(!entry.enabled);
            assert_eq!(
                entry.executable_path.as_ref().map(|p| p.as_str()),
                Some("Contents/MacOS/Disabled")
            );
        }
        entries += 1;
    })
    .expect("kernel add");
    assert!(report.present);
    assert_eq!(report.total, 2);
    assert_eq!(entries, 2);
    assert_eq!(first_bundle, "Lilu.kext");
    assert!(bootcfg::arch_matches(Some("x86_64")));
    assert!(bootcfg::arch_matches(Some("Any")));
    assert!(!bootcfg::arch_matches(Some("arm64")));

    // NVRAM/Delete/<GUID>/boot-args marks the variable deleted.
    let delete_config = format!(
        "<plist><dict><key>NVRAM</key><dict><key>Delete</key><dict>\
         <key>{}</key><array><string>boot-args</string></array>\
         </dict></dict></dict></plist>",
        bootcfg::APPLE_BOOT_VARS_GUID
    );
    let parsed =
        bootcfg::parse_config_boot_args(delete_config.as_bytes(), &mut buf).expect("delete");
    assert!(parsed.delete);
    assert_eq!(parsed.value_len, None);
}

#[test]
fn bootcfg_defaults_compose_and_override_without_losing_required_args() {
    let mut defaults = [0u8; 512];
    let len = bootcfg::default_boot_args(false, &mut defaults).expect("defaults");
    let defaults = std::str::from_utf8(&defaults[..len]).unwrap();
    for required in [
        "-v",
        "keepsyms=1",
        "serial=3",
        "startup_debug=1",
        "pear_gop_console=1",
        "pear_ps2_keyboard=1",
    ] {
        assert!(defaults.split(' ').any(|token| token == required), "{required} missing");
    }
    assert!(!defaults.contains("rd=md0"));
    let mut ramdisk_defaults = [0u8; 512];
    let len = bootcfg::default_boot_args(true, &mut ramdisk_defaults).expect("ramdisk defaults");
    let with_ramdisk = std::str::from_utf8(&ramdisk_defaults[..len]).unwrap();
    assert!(with_ramdisk.contains("pear_root_ext4=1"));
    assert!(with_ramdisk.contains("rd=md0"));

    let mut out = [0u8; 512];
    let len = bootcfg::compose_boot_args(
        "-v serial=3 rd=md0 pear_gop_console=1",
        "serial=0 foo=1 foo=2 -v",
        &mut out,
    )
    .expect("compose");
    let composed = std::str::from_utf8(&out[..len]).unwrap();
    assert_eq!(
        composed.split(' ').collect::<Vec<_>>(),
        ["rd=md0", "pear_gop_console=1", "serial=0", "foo=2", "-v"]
    );

    // User tokens that do not override anything are appended once.
    let len = bootcfg::compose_boot_args("serial=3", "custom=1 custom=1", &mut out)
        .expect("compose");
    assert_eq!(std::str::from_utf8(&out[..len]).unwrap(), "serial=3 custom=1");

    // Overflow is an explicit error rather than silent truncation.
    let mut small = [0u8; 8];
    assert_eq!(
        bootcfg::compose_boot_args("-v serial=3", "", &mut small).unwrap_err(),
        bootcfg::Error::OutputTooSmall
    );
    assert_eq!(
        bootcfg::default_boot_args(false, &mut small).unwrap_err(),
        bootcfg::Error::OutputTooSmall
    );
}
