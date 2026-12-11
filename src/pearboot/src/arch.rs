// SPDX-License-Identifier: MIT

//! The only non-testable, `unsafe` boundary of pearBoot: leaving UEFI long
//! mode for the 32-bit protected-mode entry contract of `pstart`.
//!
//! `pstart` (`xnu/osfmk/x86_64/start.s`) requires:
//! - 32-bit protected mode, paging off, flat segments;
//! - `%eax` = physical address of `boot_args`;
//! - a valid stack in `%esp` (pstart replaces it immediately).
//!
//! The stub is self-contained: it carries its own GDT and uses only
//! RIP-relative references, so [`copy_stub`] can place it at a low physical
//! page and execute it there after `ExitBootServices`. It clears `CR0.PG`,
//! `EFER.LME` and `CR4.PAE`, then far-jumps to `pstart`.
//!
//! # Safety
//!
//! The stub must run from a page below 4 GiB that the firmware maps
//! identity-wise (true for OVMF boot-services mappings). The caller validates
//! every physical address. No Rust code runs after the jump.

use core::arch::{asm, naked_asm};

/// SysV "C" ABI: `rdi` = entry, `rsi` = boot_args, `rdx` = stack.
#[unsafe(naked)]
pub extern "C" fn stub() -> ! {
    naked_asm!(
        ".code64",
        "cli",
        // GDTR on the current (UEFI) stack; base is computed RIP-relative.
        "subq $16, %rsp",
        "movw $23, (%rsp)",
        "leaq 3f(%rip), %rax",
        "movq %rax, 2(%rsp)",
        "movq %rsp, %rax",
        "lgdt (%rax)",
        "addq $16, %rsp",
        // Preserve the arguments across the mode switch in 32-bit registers.
        "movl %esi, %ebx", // boot_args
        "movl %edx, %ebp", // stack
        "movl %edi, %esi", // entry
        // Far return into the 32-bit code descriptor.
        "pushq $0x08",
        "leaq 1f(%rip), %rax",
        "pushq %rax",
        "lretq",
        ".code32",
        "1:",
        "movl $0x10, %eax",
        "movl %eax, %ds",
        "movl %eax, %es",
        "movl %eax, %fs",
        "movl %eax, %gs",
        "movl %eax, %ss",
        // Leave long mode: paging, then LME, then PAE.
        "movl %cr0, %eax",
        "andl $0x7fffffff, %eax",
        "movl %eax, %cr0",
        "movl $0xc0000080, %ecx",
        "rdmsr",
        "andl $0xfffffeff, %eax",
        "wrmsr",
        "movl %cr4, %eax",
        "andl $0xffffffdf, %eax",
        "movl %eax, %cr4",
        "movl %ebp, %esp",
        // Far jump to pstart: selector 0x08, offset = entry.
        "pushl $0x08",
        "pushl %esi",
        "movl %ebx, %eax",
        "lret",
        "2:",
        "jmp 2b",
        // Self-contained flat GDT: null, 32-bit code, 32-bit data.
        ".balign 8",
        "3:",
        ".quad 0",
        ".quad 0x00cf9a000000ffff",
        ".quad 0x00cf92000000ffff",
        ".globl pearboot_stub_end",
        "pearboot_stub_end:",
        options(att_syntax),
    )
}

extern "C" {
    static pearboot_stub_end: u8;
}

/// Address and length of the stub blob, including its inline GDT.
pub fn stub_blob() -> (*const u8, usize) {
    let start = stub as *const () as *const u8;
    let end = unsafe { &pearboot_stub_end as *const u8 };
    let len = end as usize - start as usize;
    (start, len)
}

/// Jump into a copy of the stub at `stub_phys`.
///
/// # Safety
///
/// - `stub_phys` points at a writable, executable page below 4 GiB holding a
///   byte-for-byte copy of [`stub_blob`].
/// - `entry`, `boot_args` and `stack` are valid 32-bit physical addresses.
/// - The current firmware maps low memory identity-wise.
/// - This never returns.
pub unsafe fn jump_to_stub(stub_phys: *const u8, entry: u32, boot_args: u32, stack: u32) -> ! {
    asm!(
        "jmp rax",
        in("rax") stub_phys,
        in("rdi") entry,
        in("rsi") boot_args,
        in("rdx") stack,
        options(noreturn),
    )
}

/// True when a planned address can be represented on the 32-bit physical side.
pub fn fits_u32(v: u64) -> bool {
    v <= u32::MAX as u64
}
