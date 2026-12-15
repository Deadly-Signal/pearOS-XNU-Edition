// SPDX-License-Identifier: MIT
// Generate the three /chosen payloads through pearBoot's production ACPI code.
#[allow(dead_code)]
#[path = "../../src/pearboot/src/acpi.rs"]
mod acpi;
use acpi::*;

fn window(kind: u8, start: u64, len: u64, translation: u64) -> Vec<u8> {
    let mut bytes = vec![0x8a, 43, 0, kind, 0x0c, 0];
    for field in [0, start, start + len - 1, translation, len] {
        bytes.extend(field.to_le_bytes());
    }
    bytes
}

fn main() {
    let mut table = vec![0; MCFG_HEADER_SIZE];
    table[..4].copy_from_slice(b"MCFG");
    table[8] = 1;
    let mut roots = Vec::new();
    let mut routes = Vec::new();
    let mut sources = Vec::new();
    // The third root deliberately has no ECAM. Never probe it via CF8.
    for (i, segment) in [0u16, 0x1234, 0x1334].into_iter().enumerate() {
        if i < 2 {
            table.extend((0xe000_0000u64 + (i as u64) * 0x1000_0000).to_le_bytes());
            table.extend(segment.to_le_bytes());
            table.extend([64, 65, 0, 0, 0, 0]);
        }
        let mut template = window(2, 64, 2, 0);
        template.extend(window(0, 0x8000_0000, 0x100000, (i as u64) << 32));
        template.extend([0x79, 0]);
        let mut root = [PciRootResource {
            segment: 0, root_start_bus: 0, root_end_bus: 0, kind: 0,
            general_flags: 0, type_flags: 0, granularity: 0, minimum: 0,
            maximum: 0, translation: 0, length: 0,
        }; 2];
        assert_eq!(parse_pci_root_resources(&template, &mut root), Ok(2));
        assign_root(&mut root, segment, Some(64)).unwrap();
        roots.extend(root);
        let route = PciIntxRoute {
            segment, bus: 64, device: 1, function: 0xff, pin: 4,
            flags: 7, gsi: 20 + i as u32,
            source: PciIntxSource::link(&format!("\\_SB_.LNK{i}"), i as u32).unwrap(),
        };
        routes.extend(route.encode());
        sources.extend(route.source.encode());
    }
    validate_root_topology(&roots).unwrap();
    let length = table.len() as u32;
    table[4..8].copy_from_slice(&length.to_le_bytes());
    table[9] = table.iter().fold(0u8, |sum, b| sum.wrapping_sub(*b));
    let mut allocations = [McfgAllocation { base: 0, segment: 0, start_bus: 0, end_bus: 0 }; 2];
    assert_eq!(parse_mcfg(&table, &mut allocations), Ok(2));
    let mut bytes = vec![0; 32 + roots.len() * PCI_ROOT_RESOURCE_RECORD_SIZE];
    assert_eq!(encode_mcfg(&allocations, &mut bytes), Ok(32));
    assert_eq!(encode_pci_root_resources(&roots, &mut bytes[32..]), Ok(288));
    bytes.extend(routes);
    bytes.extend(sources);
    std::fs::write(std::env::args_os().nth(1).unwrap(), bytes).unwrap();
}
