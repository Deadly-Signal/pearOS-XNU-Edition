// SPDX-License-Identifier: MIT

//! Copies the built XNU Mach-O into `OUT_DIR` so the loader can embed it with
//! `include_bytes!`. No filesystem or firmware protocols are needed at boot.
//!
//! `PEARBOOT_KERNEL` overrides the input path; the default is the kernel produced
//! by `scripts/build-xnu.sh`, relative to this crate's manifest directory.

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

    println!("cargo:rerun-if-env-changed=PEARBOOT_KERNEL");
    println!("cargo:rerun-if-changed={}", kernel.display());

    let bytes = match fs::read(&kernel) {
        Ok(bytes) => bytes,
        Err(e) => {
            if env::var_os("PEARBOOT_ALLOW_MISSING_KERNEL").is_some() {
                // Compile-only checks (CI, toolchain verification) can build
                // the loader without a kernel; it is not a bootable image.
                Vec::new()
            } else {
                panic!(
                    "pearboot: cannot read kernel image {}: {e}. \
                     Build it with scripts/build-xnu.sh or set PEARBOOT_KERNEL.",
                    kernel.display()
                );
            }
        }
    };

    if bytes.len() > u32::MAX as usize {
        panic!("pearboot: embedded kernel is larger than 4 GiB");
    }
    fs::write(out.join("xnu_kernel.bin"), bytes).expect("write embedded kernel");
}
