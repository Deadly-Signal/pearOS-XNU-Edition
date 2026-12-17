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
