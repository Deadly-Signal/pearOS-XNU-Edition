// SPDX-License-Identifier: MIT

//! Copies the built XNU Mach-O into `OUT_DIR` so the loader can embed it with
//! `include_bytes!`. No filesystem or firmware protocols are needed at boot.
//!
//! `PEARBOOT_KERNEL` overrides the input path; the default is the kernel produced
//! by `scripts/build-xnu.sh`, relative to this crate's manifest directory.
//!
//! Only the UEFI binary (`--features efi`) embeds the image, so the kernel is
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
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));

    // Cargo exports CARGO_FEATURE_<NAME> for every enabled feature of the
    // package being built, so this tracks "are we building the UEFI binary?".
    let embeds_kernel = env::var_os("CARGO_FEATURE_EFI").is_some();
    let allow_missing = env::var_os("PEARBOOT_ALLOW_MISSING_KERNEL").is_some();

    println!("cargo:rerun-if-env-changed=PEARBOOT_KERNEL");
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
}
