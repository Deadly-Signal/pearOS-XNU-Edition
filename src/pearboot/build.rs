// SPDX-License-Identifier: MIT

//! Copies the built XNU Mach-O and the built stub kext into `OUT_DIR` so the
//! loader can embed them with `include_bytes!`. No filesystem or firmware
//! protocols are needed at boot.
//!
//! `PEARBOOT_KERNEL` overrides the input path; the default is the kernel
//! produced by `scripts/build-xnu.sh`, relative to this crate's manifest
//! directory. `PEARBOOT_STUB_KEXT` does the same for the kext bundle produced
//! by `scripts/build-kexts.sh` (its `Contents/Info.plist` and
//! `Contents/MacOS/PearBootStub` are what the kernel reads).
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

fn main() {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let kernel = env::var_os("PEARBOOT_KERNEL")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            manifest.join("../../build/xnu/obj/DEVELOPMENT_X86_64/kernel.development")
        });
    let kext_bundle = env::var_os("PEARBOOT_STUB_KEXT")
        .map(PathBuf::from)
        .unwrap_or_else(|| manifest.join("../../build/kexts/PearBootStub.kext"));
    let kext_info = kext_bundle.join("Contents/Info.plist");
    let kext_exec = kext_bundle.join("Contents/MacOS/PearBootStub");
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));

    // Cargo exports CARGO_FEATURE_<NAME> for every enabled feature of the
    // package being built, so this tracks "are we building the UEFI binary?".
    let embeds_kernel = env::var_os("CARGO_FEATURE_EFI").is_some();
    let allow_missing = env::var_os("PEARBOOT_ALLOW_MISSING_KERNEL").is_some();

    println!("cargo:rerun-if-env-changed=PEARBOOT_KERNEL");
    println!("cargo:rerun-if-env-changed=PEARBOOT_STUB_KEXT");
    println!("cargo:rerun-if-env-changed=PEARBOOT_ALLOW_MISSING_KERNEL");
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

    for (path, name) in [
        (&kext_info, "xnu_stub_info.bin"),
        (&kext_exec, "xnu_stub_exec.bin"),
    ] {
        println!("cargo:rerun-if-changed={}", path.display());
        let missing = format!(
            "pearboot: cannot read kext payload {}: {}. Build it with \
             scripts/build-kexts.sh or set PEARBOOT_STUB_KEXT.",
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
        // The loader names 32-bit physical ranges; a 4 GiB payload would also
        // be nonsense, but fail loudly rather than truncating.
        assert!(
            payload.len() <= u32::MAX as usize,
            "pearboot: embedded kext payload {name} is larger than 4 GiB"
        );
        fs::write(out.join(name), payload).expect("write embedded kext payload");
    }
}