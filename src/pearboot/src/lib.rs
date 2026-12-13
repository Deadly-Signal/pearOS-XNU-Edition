// SPDX-License-Identifier: MIT
#![no_std]

//! Host-testable core of pearBoot: Mach-O parsing, address planning and the
//! exact XNU `boot_args` and device-tree binary layouts. No UEFI or `unsafe`
//! state lives here.

pub mod bootargs;
pub mod acpi;
pub mod clock;
pub mod devtree;
pub mod macho;
pub mod payload;
pub mod plan;
pub mod video;

pub const PAGE_SIZE: u64 = 4096;
