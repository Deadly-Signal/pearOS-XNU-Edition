// SPDX-License-Identifier: MIT
#![no_std]

//! Host-testable core of pearBoot: Mach-O parsing, address planning and the
//! exact XNU `boot_args` and device-tree binary layouts. Firmware-specific
//! access lives in the UEFI binary; AML evaluation is an optional core module.

pub mod bootargs;
pub mod bootcfg;
pub mod acpi;
#[cfg(feature = "aml")]
pub mod aml_resources;
pub mod clock;
pub mod devtree;
pub mod dmar;
pub mod kext;
pub mod vtd;
pub mod macho;
pub mod payload;
pub mod plan;
pub mod plist;
pub mod video;

pub const PAGE_SIZE: u64 = 4096;
