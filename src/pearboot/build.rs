// SPDX-License-Identifier: MIT

//! Copies the built XNU Mach-O, the booter kexts and the root image into
//! `OUT_DIR` so the loader can embed them with `include_bytes!`, and generates
//! the kext manifest from each bundle's real `Info.plist`.
//!
//! Inputs:
//! - `PEARBOOT_KERNEL`: kernel Mach-O (default `build/xnu/.../kernel.development`)
//! - `PEARBOOT_KEXT_DIR`: directory holding the core `.kext` bundles
//! - `PEARBOOT_EXTRA_KEXTS`: path-list of extra `.kext` bundles or directories
//!   to scan for bundles (plus `PEARBOOT_EXTRA_KEXT_DIR` as a convenience)
//! - `PEARBOOT_ROOTFS`: RAM-disk image (default `<kext dir>/ramdisk.ext4`)
//!
//! Kext metadata is parsed with the same `plist.rs`/`kext.rs` modules the
//! loader uses at run time. Universal Mach-O kexts are narrowed to their
//! x86_64 slice here, because the kernel's KXLD path expects a thin kext.
//!
//! Only the UEFI binary (`--features efi`) embeds the images, so the kernel is
//! required exactly then. `PEARBOOT_ALLOW_MISSING_KERNEL` relaxes that (and
//! missing core kexts) for compile-only CI checks.

// The shared parser/validator modules also have helpers only the runtime
// loader uses; do not warn about them in the build-script compilation unit.
#![allow(dead_code)]

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

#[path = "src/plist.rs"]
mod plist;
#[path = "src/kext.rs"]
mod kext;

/// Core booter kext bundles and the optional Cargo feature that enables each.
const CORE_KEXTS: &[(&str, Option<&str>)] = &[
    ("PearBootStub", None),
    ("PearPCIScan", None),
    ("PearPCIIRQTest", Some("pci-irq-test")),
    ("PearVirtIO", None),
    ("PearVirtIOGpu", None),
    ("PearVGA", None),
    ("PearRamfb", None),
    ("IOStorageFamily", None),
    ("ext4", None),
];

struct PreparedKext {
    bundle_name: String,
    identifier: String,
    info: Vec<u8>,
    exec: Vec<u8>,
    path: Vec<u8>,
}

fn main() {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let kernel = env::var_os("PEARBOOT_KERNEL")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            manifest.join("../../build/xnu/obj/DEVELOPMENT_X86_64/kernel.development")
        });
    let kext_dir = env::var_os("PEARBOOT_KEXT_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| manifest.join("../../build/kexts"));
    // A RAM-disk root image built by scripts/build-rootfs.sh. The loader only
    // publishes it when it is non-empty, so a checkout without one still
    // builds (it simply has no `rd=md0`).
    let rootfs = env::var_os("PEARBOOT_ROOTFS")
        .map(PathBuf::from)
        .unwrap_or_else(|| kext_dir.join("ramdisk.ext4"));
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));

    // Cargo exports CARGO_FEATURE_<NAME> for every enabled feature of the
    // package being built, so this tracks "are we building the UEFI binary?".
    let embeds_kernel = env::var_os("CARGO_FEATURE_EFI").is_some();
    let allow_missing = env::var_os("PEARBOOT_ALLOW_MISSING_KERNEL").is_some();
    // Host builds of the core library embed nothing, so they must not require
    // a built kernel or kext bundle directory to exist.
    let missing_ok = allow_missing || !embeds_kernel;

    for var in [
        "PEARBOOT_KERNEL",
        "PEARBOOT_KEXT_DIR",
        "PEARBOOT_EXTRA_KEXTS",
        "PEARBOOT_EXTRA_KEXT_DIR",
        "PEARBOOT_ALLOW_MISSING_KERNEL",
        "PEARBOOT_ROOTFS",
    ] {
        println!("cargo:rerun-if-env-changed={var}");
    }
    println!("cargo:rerun-if-changed={}", kernel.display());

    let bytes = match fs::read(&kernel) {
        Ok(bytes) => bytes,
        Err(e) => {
            if embeds_kernel && !allow_missing {
                panic!(
                    "pearboot: cannot read kernel image {}: {e}. \
                     Build it with scripts/build-xnu.sh or set PEARBOOT_KERNEL.",
                    kernel.display()
                );
            }
            // Host builds never read the placeholder, and an allow-missing
            // check only cares that the loader compiles.
            Vec::new()
        }
    };

    if bytes.len() > u32::MAX as usize {
        panic!("pearboot: embedded kernel is larger than 4 GiB");
    }
    fs::write(out.join("xnu_kernel.bin"), bytes).expect("write embedded kernel");

    // Collect the core bundles followed by any explicitly requested extras.
    let mut bundles: Vec<PathBuf> = Vec::new();
    for (name, feature) in CORE_KEXTS {
        if let Some(feature) = feature {
            let env_name = format!(
                "CARGO_FEATURE_{}",
                feature.to_uppercase().replace('-', "_")
            );
            if env::var_os(env_name).is_none() {
                continue;
            }
        }
        bundles.push(kext_dir.join(format!("{name}.kext")));
    }
    collect_extra_bundles(&mut bundles);

    let mut prepared: Vec<PreparedKext> = Vec::new();
    for bundle in &bundles {
        if let Some(kext) = load_bundle(bundle, missing_ok) {
            if prepared
                .iter()
                .any(|existing| existing.identifier == kext.identifier)
            {
                println!(
                    "cargo:warning=pearboot: skipping duplicate kext {} ({})",
                    kext.identifier, kext.bundle_name
                );
                continue;
            }
            prepared.push(kext);
        }
    }

    // Order dependencies with the same code the runtime loader uses. Report
    // missing non-KPI libraries as warnings (the kernel will refuse to load
    // just that kext if it is actually needed); cycles are fatal at build time
    // for embedded bundles.
    if !prepared.is_empty() {
        let infos: Vec<&[u8]> = prepared.iter().map(|kext| kext.info.as_slice()).collect();
        if let Ok(Some(problem)) = kext::first_dependency_problem(&infos) {
            let target = prepared[problem.kext_index].identifier.as_str();
            println!(
                "cargo:warning=pearboot: kext {} {} dependency {}",
                target,
                if problem.incompatible {
                    "has missing/incompatible"
                } else {
                    "depends on unavailable"
                },
                problem.library.as_str()
            );
        }
        let mut order = vec![0usize; prepared.len()];
        match kext::order_kexts(&infos, &mut order) {
            Ok(count) => {
                if count != prepared.len() {
                    panic!("pearboot: kext ordering returned a short permutation");
                }
                let mut reordered = Vec::with_capacity(prepared.len());
                for index in order {
                    reordered.push(PreparedKext {
                        bundle_name: prepared[index].bundle_name.clone(),
                        identifier: prepared[index].identifier.clone(),
                        info: prepared[index].info.clone(),
                        exec: prepared[index].exec.clone(),
                        path: prepared[index].path.clone(),
                    });
                }
                prepared = reordered;
            }
            Err(error) => {
                panic!("pearboot: cannot order embedded kexts: {error:?}");
            }
        }
    }

    // Emit the embedded payload blobs and the generated manifest. Each entry
    // carries the identifier parsed from the real Info.plist and the thin
    // x86_64 executable selected above.
    let mut manifest_src = String::new();
    manifest_src.push_str("// Generated by build.rs. Do not edit.\n");
    manifest_src.push_str("static EMBEDDED_KEXTS: &[EmbeddedKext] = &[\n");
    for (index, kext) in prepared.iter().enumerate() {
        let info_name = format!("kext_{index}_info.bin");
        let exec_name = format!("kext_{index}_exec.bin");
        fs::write(out.join(&info_name), &kext.info).expect("write embedded kext info");
        fs::write(out.join(&exec_name), &kext.exec).expect("write embedded kext exec");
        manifest_src.push_str("    EmbeddedKext {\n");
        manifest_src.push_str(&format!(
            "        identifier: {},\n",
            rust_string_literal(&kext.identifier)
        ));
        manifest_src.push_str(&format!(
            "        path: {},\n",
            rust_byte_literal(&kext.path)
        ));
        manifest_src.push_str(&format!(
            "        info: include_bytes!(concat!(env!(\"OUT_DIR\"), \"/{info_name}\")),\n"
        ));
        manifest_src.push_str(&format!(
            "        exec: include_bytes!(concat!(env!(\"OUT_DIR\"), \"/{exec_name}\")),\n"
        ));
        manifest_src.push_str("    },\n");
    }
    manifest_src.push_str("];\n");
    fs::write(out.join("kext_manifest.rs"), manifest_src).expect("write kext manifest");

    // The RAM disk is optional: a missing image produces an empty one and the
    // loader publishes no RAMDisk entry. When it is present, the memory-device
    // path needs it page aligned, so it is rounded up here as well.
    println!("cargo:rerun-if-changed={}", rootfs.display());
    let ramdisk = fs::read(&rootfs).unwrap_or_default();
    let page = pearboot_page_size();
    if !ramdisk.len().is_multiple_of(page) {
        let padded = ramdisk.len().div_ceil(page) * page;
        let mut buffer = ramdisk;
        buffer.resize(padded, 0);
        fs::write(out.join("xnu_ramdisk.bin"), buffer).expect("write embedded ramdisk");
    } else {
        fs::write(out.join("xnu_ramdisk.bin"), &ramdisk).expect("write embedded ramdisk");
    }
}

fn collect_extra_bundles(bundles: &mut Vec<PathBuf>) {
    let mut paths: Vec<PathBuf> = Vec::new();
    if let Some(value) = env::var_os("PEARBOOT_EXTRA_KEXTS") {
        paths.extend(env::split_paths(&value));
    }
    if let Some(value) = env::var_os("PEARBOOT_EXTRA_KEXT_DIR") {
        paths.push(PathBuf::from(value));
    }

    for path in paths {
        if path.as_os_str().is_empty() {
            continue;
        }
        if !path.exists() {
            panic!(
                "pearboot: extra kext path does not exist: {}",
                path.display()
            );
        }
        if is_kext_bundle(&path) {
            println!("cargo:rerun-if-changed={}", path.display());
            bundles.push(path);
            continue;
        }
        if !path.is_dir() {
            panic!(
                "pearboot: extra kext path is neither a .kext bundle nor a directory: {}",
                path.display()
            );
        }
        println!("cargo:rerun-if-changed={}", path.display());
        let mut found: Vec<PathBuf> = fs::read_dir(&path)
            .unwrap_or_else(|e| panic!("pearboot: cannot scan {}: {e}", path.display()))
            .filter_map(|entry| entry.ok().map(|entry| entry.path()))
            .filter(|entry| is_kext_bundle(entry))
            .collect();
        found.sort();
        bundles.extend(found);
    }
}

fn is_kext_bundle(path: &Path) -> bool {
    path.is_dir()
        && path
            .extension()
            .map(|ext| ext.eq_ignore_ascii_case("kext"))
            .unwrap_or(false)
}

fn load_bundle(bundle: &Path, allow_missing: bool) -> Option<PreparedKext> {
    println!("cargo:rerun-if-changed={}", bundle.display());
    let info_path = bundle.join("Contents/Info.plist");
    let exec_path_for_rerun = bundle.join("Contents/MacOS");
    println!("cargo:rerun-if-changed={}", exec_path_for_rerun.display());

    let info = match fs::read(&info_path) {
        Ok(info) => info,
        Err(e) => {
            if allow_missing {
                return None;
            }
            panic!(
                "pearboot: cannot read kext Info.plist {}: {e}. \
                 Build the kexts with scripts/build-kexts.sh or set PEARBOOT_KEXT_DIR.",
                info_path.display()
            );
        }
    };

    let parsed = kext::parse_info_plist(&info).unwrap_or_else(|e| {
        panic!(
            "pearboot: invalid kext Info.plist {}: {e:?}",
            info_path.display()
        )
    });
    let identifier = parsed.identifier.as_str().to_string();

    let exec = if parsed.declares_executable() {
        let exe_name = parsed
            .executable
            .as_ref()
            .map(|value| value.as_str())
            .unwrap_or_default();
        let exec_path = bundle.join("Contents/MacOS").join(exe_name);
        println!("cargo:rerun-if-changed={}", exec_path.display());
        let raw = match fs::read(&exec_path) {
            Ok(raw) => raw,
            Err(e) => {
                if allow_missing {
                    return None;
                }
                panic!(
                    "pearboot: cannot read kext executable {}: {e}",
                    exec_path.display()
                );
            }
        };
        let slice = kext::validate_executable(&parsed, &raw).unwrap_or_else(|e| {
            panic!(
                "pearboot: invalid kext executable {}: {e:?}",
                exec_path.display()
            )
        });
        slice.unwrap_or_default().to_vec()
    } else {
        Vec::new()
    };

    let bundle_name = bundle
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "unknown.kext".to_owned());
    let mut path = format!("/pearboot/{bundle_name}").into_bytes();
    path.push(0);

    Some(PreparedKext {
        bundle_name,
        identifier,
        info,
        exec,
        path,
    })
}

fn rust_string_literal(value: &str) -> String {
    format!("{value:?}")
}

fn rust_byte_literal(bytes: &[u8]) -> String {
    let mut out = String::from("b\"");
    for &byte in bytes {
        match byte {
            b'\\' => out.push_str("\\\\"),
            b'"' => out.push_str("\\\""),
            0 => out.push_str("\\0"),
            0x20..=0x7e => out.push(byte as char),
            _ => out.push_str(&format!("\\x{byte:02x}")),
        }
    }
    out.push('"');
    out
}

/// Page size the loader's reservation math assumes. Keeping it out of the
/// embedded image means the placeholder stays deterministic.
fn pearboot_page_size() -> usize {
    4096
}
