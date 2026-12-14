// SPDX-License-Identifier: MIT

//! Copies the built XNU Mach-O, the built booter kexts and the root image into
//! `OUT_DIR` so the loader can embed them with `include_bytes!`. No filesystem
//! or firmware protocols are needed at boot.
//!
//! `PEARBOOT_KERNEL` overrides the kernel input path; the default is the kernel
//! produced by `scripts/build-xnu.sh`, relative to this crate's manifest
//! directory.
//!
//! The booter kexts come from `scripts/build-kexts.sh`; their input roots can
//! be overridden with `PEARBOOT_KEXT_DIR` (default `build/kexts`). Each bundle
//! contributes its `Contents/Info.plist` and `Contents/MacOS/<Executable>`,
//! which are exactly the two blobs the kernel's booter-kext path reads.
//!
//! Only the UEFI binary (`--features efi`) embeds the images, so the kernel is
//! required exactly then. Host builds of the core library — `cargo test`, docs,
//! clippy on a checkout without a kernel — get an empty placeholder and never
//! need XNU to have been built first.
//!
//! `PEARBOOT_ALLOW_MISSING_KERNEL` relaxes the requirement even for `efi`
//! builds, for compile-only toolchain checks. Such an image is not bootable.

use std::env;
use std::fs;
use std::path::PathBuf;

/// One embedded booter kext: the bundle name and the name of the Mach-O inside
/// `Contents/MacOS`. `CFBundleExecutable` must match the latter.
struct KextSpec {
    /// Bundle directory name without the `.kext` suffix, e.g. `ext4`.
    bundle: &'static str,
    /// `CFBundleExecutable`, which is also the Mach-O file name.
    executable: &'static str,
    /// Output file names for the two embedded blobs.
    info_out: &'static str,
    exec_out: &'static str,
}

/// The booter kext bundles to embed. Order here is irrelevant (only the output
/// file names matter); `src/main.rs`'s `BOOTER_KEXTS` is the list the loader
/// actually publishes.
const KEXTS: &[KextSpec] = &[
    KextSpec {
        bundle: "PearBootStub",
        executable: "PearBootStub",
        info_out: "xnu_stub_info.bin",
        exec_out: "xnu_stub_exec.bin",
    },
    KextSpec {
        bundle: "PearPCIScan",
        executable: "PearPCIScan",
        info_out: "xnu_pci_scan_info.bin",
        exec_out: "xnu_pci_scan_exec.bin",
    },
    #[cfg(feature = "pci-irq-test")]
    KextSpec {
        bundle: "PearPCIIRQTest",
        executable: "PearPCIIRQTest",
        info_out: "xnu_pci_irq_test_info.bin",
        exec_out: "xnu_pci_irq_test_exec.bin",
    },
    KextSpec {
        bundle: "PearVirtIO",
        executable: "PearVirtIO",
        info_out: "xnu_virtio_info.bin",
        exec_out: "xnu_virtio_exec.bin",
    },
    KextSpec {
        bundle: "PearVirtIOGpu",
        executable: "PearVirtIOGpu",
        info_out: "xnu_virtio_gpu_info.bin",
        exec_out: "xnu_virtio_gpu_exec.bin",
    },
    KextSpec {
        bundle: "PearVGA",
        executable: "PearVGA",
        info_out: "xnu_vga_info.bin",
        exec_out: "xnu_vga_exec.bin",
    },
    KextSpec {
        bundle: "PearRamfb",
        executable: "PearRamfb",
        info_out: "xnu_ramfb_info.bin",
        exec_out: "xnu_ramfb_exec.bin",
    },
    KextSpec {
        bundle: "IOStorageFamily",
        executable: "IOStorageFamily",
        info_out: "xnu_iostoragefamily_info.bin",
        exec_out: "xnu_iostoragefamily_exec.bin",
    },
    KextSpec {
        bundle: "ext4",
        executable: "ext4",
        info_out: "xnu_ext4_info.bin",
        exec_out: "xnu_ext4_exec.bin",
    },
];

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

    println!("cargo:rerun-if-env-changed=PEARBOOT_KERNEL");
    println!("cargo:rerun-if-env-changed=PEARBOOT_KEXT_DIR");
    println!("cargo:rerun-if-env-changed=PEARBOOT_ALLOW_MISSING_KERNEL");
    println!("cargo:rerun-if-env-changed=PEARBOOT_ROOTFS");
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

    // The booter kexts. A missing bundle is a build-ordering mistake when the
    // EFI image is built, and an absent optional image for a host build.
    for spec in KEXTS {
        let bundle = kext_dir.join(format!("{}.kext", spec.bundle));
        let info = bundle.join("Contents/Info.plist");
        let exec = bundle.join("Contents/MacOS").join(spec.executable);
        for (path, name) in [(&info, spec.info_out), (&exec, spec.exec_out)] {
            println!("cargo:rerun-if-changed={}", path.display());
            let missing = format!(
                "pearboot: cannot read kext payload {}: {}. Build it with \
                 scripts/build-kexts.sh or set PEARBOOT_KEXT_DIR.",
                path.display(),
                fs::metadata(path)
                    .err()
                    .map(|e| e.to_string())
                    .unwrap_or_else(|| "not a file".to_owned())
            );
            let payload = match fs::read(path) {
                Ok(payload) => payload,
                Err(_) => {
                    if embeds_kernel && !allow_missing {
                        panic!("{missing}");
                    }
                    Vec::new()
                }
            };
            // The loader names 32-bit physical ranges; a 4 GiB payload would
            // also be nonsense, but fail loudly rather than truncating.
            assert!(
                payload.len() <= u32::MAX as usize,
                "pearboot: embedded kext payload {name} is larger than 4 GiB"
            );
            fs::write(out.join(name), payload).expect("write embedded kext payload");
        }
    }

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

/// Page size the loader's reservation math assumes. Keeping it out of the
/// embedded image means the placeholder stays deterministic.
fn pearboot_page_size() -> usize {
    4096
}
