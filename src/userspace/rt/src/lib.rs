// SPDX-License-Identifier: MIT

//! Minimal runtime for pearOS bootstrap programs.
//!
//! pearOS userland currently starts before there is a libSystem to link
//! against. These programs are static Mach-O executables that talk to the XNU
//! kernel directly: each wrapper here issues the x86_64 `syscall` instruction
//! with the BSD syscall class in the high bits of `RAX` and interprets the
//! kernel's carry-flag error return (`unix_syscall64()` in
//! `bsd/dev/i386/systemcalls.c`). On error the wrapper returns `-errno`.
//!
//! The crate is `no_std`. `printf`-style formatting is deliberately left out;
//! the bootstrap shell is small and writes its own strings.

#![no_std]

use core::arch::asm;

pub mod mem;

/// Darwin splits the syscall number space into classes in the top byte of
/// `RAX`; BSD calls live in class 2 (`SYSCALL_CLASS_UNIX` in
/// `osfmk/mach/i386/syscall_sw.h`).
const UNIX_CLASS: i64 = 0x0200_0000;

// Syscall numbers from xnu/bsd/kern/syscalls.master for this kernel.
pub const SYS_EXIT: i64 = 1;
pub const SYS_FORK: i64 = 2;
pub const SYS_READ: i64 = 3;
pub const SYS_WRITE: i64 = 4;
pub const SYS_OPEN: i64 = 5;
pub const SYS_CLOSE: i64 = 6;
pub const SYS_WAIT4: i64 = 7;
pub const SYS_CHDIR: i64 = 12;
pub const SYS_GETPID: i64 = 20;
pub const SYS_GETPPID: i64 = 39;
pub const SYS_EXECVE: i64 = 59;
pub const SYS_DUP2: i64 = 90;
pub const SYS_SLEEP: i64 = 240;

// Open flags (bsd/sys/fcntl.h).
pub const O_RDONLY: i64 = 0x0000;
pub const O_WRONLY: i64 = 0x0001;
pub const O_RDWR: i64 = 0x0002;

// errno values used by the bootstrap programs (bsd/sys/errno.h).
pub const ENOENT: i64 = 2;
pub const ESRCH: i64 = 3;
pub const ECHILD: i64 = 10;
pub const EINVAL: i64 = 22;
pub const ENOTTY: i64 = 25;
pub const EAGAIN: i64 = 35;

/// `syscall` with two arguments.
#[inline(always)]
pub unsafe fn syscall2(num: i64, a0: i64, a1: i64) -> i64 {
    let mut ret: i64;
    let mut err: u8;
    asm!(
        "syscall",
        "setc {err}",
        inlateout("rax") num + UNIX_CLASS => ret,
        in("rdi") a0,
        in("rsi") a1,
        // XNU writes the second syscall return value to RDX, even when this
        // wrapper only exposes RAX. Do not let Rust keep a live value there
        // across the syscall.
        lateout("rdx") _,
        out("rcx") _,
        out("r11") _,
        err = out(reg_byte) err,
        options(nostack),
    );
    if err != 0 { -ret } else { ret }
}

/// `syscall` with three arguments.
#[inline(always)]
pub unsafe fn syscall3(num: i64, a0: i64, a1: i64, a2: i64) -> i64 {
    let mut ret: i64;
    let mut err: u8;
    asm!(
        "syscall",
        "setc {err}",
        inlateout("rax") num + UNIX_CLASS => ret,
        in("rdi") a0,
        in("rsi") a1,
        // RDX is both argument 3 and XNU's second return register.
        inlateout("rdx") a2 => _,
        out("rcx") _,
        out("r11") _,
        err = out(reg_byte) err,
        options(nostack),
    );
    if err != 0 { -ret } else { ret }
}

/// `syscall` with four arguments: the 4th goes in `r10` on x86_64 Darwin.
#[inline(always)]
pub unsafe fn syscall4(num: i64, a0: i64, a1: i64, a2: i64, a3: i64) -> i64 {
    let mut ret: i64;
    let mut err: u8;
    asm!(
        "syscall",
        "setc {err}",
        inlateout("rax") num + UNIX_CLASS => ret,
        in("rdi") a0,
        in("rsi") a1,
        // RDX is both argument 3 and XNU's second return register.
        inlateout("rdx") a2 => _,
        in("r10") a3,
        out("rcx") _,
        out("r11") _,
        err = out(reg_byte) err,
        options(nostack),
    );
    if err != 0 { -ret } else { ret }
}

pub fn exit(status: i32) -> ! {
    unsafe {
        syscall2(SYS_EXIT, status as i64, 0);
    }
    loop {
        core::hint::spin_loop();
    }
}

pub fn fork() -> i64 {
    // Darwin's fork returns the child pid in RAX like any syscall (carry flag
    // on error), but additionally reports "this is the child" in RDX. The
    // kernel's thread_set_child() sets RDX=1, and libSystem's __fork stub
    // turns that into RAX=0. Without the check the child resumes as if it
    // were the parent and forks again.
    let mut pid: i64;
    let mut child_flag: i64;
    let mut err: u8;
    unsafe {
        asm!(
            "syscall",
            "setc {err}",
            inlateout("rax") SYS_FORK + UNIX_CLASS => pid,
            out("rdx") child_flag,
            out("rcx") _,
            out("r11") _,
            err = out(reg_byte) err,
            options(nostack),
        );
    }
    if err != 0 {
        -pid
    } else if child_flag != 0 {
        0
    } else {
        pid
    }
}

pub fn read(fd: i32, buf: &mut [u8]) -> i64 {
    unsafe { syscall3(SYS_READ, fd as i64, buf.as_mut_ptr() as i64, buf.len() as i64) }
}

pub fn write(fd: i32, buf: &[u8]) -> i64 {
    unsafe { syscall3(SYS_WRITE, fd as i64, buf.as_ptr() as i64, buf.len() as i64) }
}

pub fn open(path: &[u8], flags: i64, mode: i64) -> i64 {
    unsafe { syscall3(SYS_OPEN, path.as_ptr() as i64, flags, mode) }
}

pub fn close(fd: i32) -> i64 {
    unsafe { syscall2(SYS_CLOSE, fd as i64, 0) }
}

pub fn wait4(pid: i64, status: &mut i32, options: i32) -> i64 {
    unsafe {
        syscall4(
            SYS_WAIT4,
            pid,
            status as *mut i32 as i64,
            options as i64,
            0,
        )
    }
}

pub fn getpid() -> i64 {
    unsafe { syscall2(SYS_GETPID, 0, 0) }
}

pub fn getppid() -> i64 {
    unsafe { syscall2(SYS_GETPPID, 0, 0) }
}

pub fn dup2(from: i32, to: i32) -> i64 {
    unsafe { syscall2(SYS_DUP2, from as i64, to as i64) }
}

pub fn execve(path: &[u8], argv: &[*const u8], envp: &[*const u8]) -> i64 {
    unsafe {
        syscall3(
            SYS_EXECVE,
            path.as_ptr() as i64,
            argv.as_ptr() as i64,
            envp.as_ptr() as i64,
        )
    }
}

pub fn chdir(path: &[u8]) -> i64 {
    unsafe { syscall2(SYS_CHDIR, path.as_ptr() as i64, 0) }
}

/// Write a string to stdout.
pub fn puts(text: &str) {
    write(1, text.as_bytes());
}

/// Write a slice to stdout.
pub fn put_bytes(bytes: &[u8]) {
    write(1, bytes);
}

/// Write a signed integer to stdout.
pub fn put_number(value: i64) {
    let mut buf = [0u8; 24];
    let mut i = buf.len();
    let negative = value < 0;
    // i64::MIN cannot be negated, so work from the magnitude in u64 space.
    let mut magnitude = if negative {
        (value as u64).wrapping_neg()
    } else {
        value as u64
    };
    loop {
        i -= 1;
        buf[i] = b'0' + (magnitude % 10) as u8;
        magnitude /= 10;
        if magnitude == 0 {
            break;
        }
    }
    if negative {
        i -= 1;
        buf[i] = b'-';
    }
    put_bytes(&buf[i..]);
}

/// Let the CPU idle for a moment (used while a job is running).
pub fn sleep(seconds: i64) {
    // nanosleep takes (timespec *, timespec *); only the first is used here.
    let request = [seconds as i64, 0i64];
    unsafe {
        syscall2(SYS_SLEEP, request.as_ptr() as i64, 0);
    }
}
