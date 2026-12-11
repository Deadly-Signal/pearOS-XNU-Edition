// SPDX-License-Identifier: MIT

//! Validates the parser and address plan against the real xnu-12377 kernel.
//! Skips (passes) when the kernel artifact is absent so the core tests remain
//! useful in a bare checkout.

use pearboot_core::macho::MachO;
use pearboot_core::plan;

fn kernel_path() -> std::path::PathBuf {
    if let Some(p) = std::env::var_os("PEARBOOT_KERNEL") {
        return p.into();
    }
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../build/xnu/obj/DEVELOPMENT_X86_64/kernel.development")
}

#[test]
fn real_kernel_parses_and_plans() {
    let path = kernel_path();
    let Ok(raw) = std::fs::read(&path) else {
        eprintln!("skipping: {} not built", path.display());
        return;
    };

    let macho = MachO::parse(&raw).expect("parse real kernel");
    assert_eq!(macho.entry, 0xffff_ff80_0010_1000);
    assert!(macho.nsegments >= 5);

    let names: Vec<_> = macho.segments().map(|s| s.name_str().to_string()).collect();
    for required in ["__HIB", "__TEXT", "__DATA", "__DATA_CONST", "__KLDDATA"] {
        assert!(names.iter().any(|n| n == required), "missing {required}");
    }

    let layout = plan::plan(&macho, 16 * 1024, plan::BOOT_STRUCT_PAGES * 4096).expect("plan");
    assert_eq!(layout.base, 0x0010_0000);
    assert_eq!(layout.kernel_end, 0x018d_c000);
    assert_eq!(layout.entry_phys, 0x0010_1000);
    assert_eq!(layout.kernel_end % 4096, 0);
    assert_eq!(layout.total_size % 4096, 0);
    assert!(layout.total_size < 32 * 1024 * 1024);

    // Every file range must be inside the image and every destination inside
    // the reserved run.
    for p in layout.placements() {
        assert!(p.source_offset + p.source_len <= raw.len() as u64);
        assert!(p.dst_phys >= layout.base);
        assert!(p.dst_phys + p.mem_size <= layout.kernel_end);
    }

    eprintln!(
        "kernel: {} bytes, {} segments, entry {:#x}, base {:#x}, end {:#x}, run {:#x}",
        raw.len(),
        macho.nsegments,
        layout.entry_phys,
        layout.base,
        layout.kernel_end,
        layout.total_size
    );
}
