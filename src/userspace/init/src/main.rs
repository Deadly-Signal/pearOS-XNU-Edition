// SPDX-License-Identifier: MIT

//! pearOS bootstrap `init`: the first user task on the XNU kernel.
//!
//! The kernel execs `/sbin/launchd` (see `load_init_program()` in
//! `bsd/kern/kern_exec.c`) and panics if that exec fails, so until the real
//! PureDarwin `launchd` can be built and linked (it needs `libSystem`, `dyld`,
//! `libxpc` and `libdispatch`), this static, dependency-free program is
//! installed there. It is a real Darwin executable, not a script: a static
//! x86_64 `MH_EXECUTE` with a `LC_UNIXTHREAD` entry point, which this kernel's
//! mach loader accepts for development builds without a dynamic loader.
//!
//! What it does today:
//!
//! - opens `/dev/console` (PID 1 inherits no file descriptors) and makes it
//!   stdin/stdout/stderr;
//! - prints a boot banner;
//! - execs `/bin/sh` and re-execs it when it exits;
//! - reaps every child (the shell and reparented orphans), so the process
//!   table never fills with zombies.
//!
//! It deliberately has no libc: `pearos-rt` issues the `syscall` instruction
//! directly. That keeps the bootstrap independent of the userland that comes
//! next, and makes it a precise test of the kernel's user/kernel ABI.

#![no_std]
#![no_main]

use core::panic::PanicInfo;

use pearos_rt as rt;

/// `/dev/console` is created by devfs (`devfs_vfsops.c`): major 0, minor 0.
const CONSOLE: &[u8] = b"/dev/console\0";
const SHELL: &[u8] = b"/bin/sh\0";

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    rt::puts("pearinit: panic\n");
    rt::exit(127)
}

/// Make sure fds 0/1/2 refer to the console. Returns the console fd, or -1.
fn setup_console() -> i64 {
    let fd = rt::open(CONSOLE, rt::O_RDWR, 0);
    if fd < 0 {
        return fd;
    }
    // dup2 is a no-op when the descriptors already match, so this is safe even
    // if the kernel ever starts handing PID 1 an open console.
    rt::dup2(fd as i32, 0);
    rt::dup2(fd as i32, 1);
    rt::dup2(fd as i32, 2);
    if fd > 2 {
        rt::close(fd as i32);
    }
    0
}

/// Run `/bin/sh` until it exits, then start another. PID 1 must never exit:
/// the kernel panics with "initproc failed to start" when it does.
fn supervise() -> ! {
    loop {
        let pid = rt::fork();
        if pid == 0 {
            // Child: become the shell.
            let argv: [*const u8; 2] = [SHELL.as_ptr(), core::ptr::null()];
            let envp: [*const u8; 1] = [core::ptr::null()];
            let err = rt::execve(SHELL, &argv, &envp);
            rt::puts("pearinit: cannot exec /bin/sh: ");
            rt::put_number(err);
            rt::puts("\n");
            rt::exit(127);
        }
        if pid < 0 {
            rt::puts("pearinit: fork failed: ");
            rt::put_number(pid);
            rt::puts("\n");
            // Nothing sane to do; reap anything that is ready instead of
            // hammering fork() in a tight loop.
            let mut status = 0;
            let _ = rt::wait4(-1, &mut status, 0);
            continue;
        }

        // Reap the shell, and any orphan that was reparented to us.
        loop {
            let mut status: i32 = 0;
            let reaped = rt::wait4(-1, &mut status, 0);
            if reaped < 0 {
                rt::puts("pearinit: wait4 failed: ");
                rt::put_number(reaped);
                rt::puts("\n");
                break;
            }
            if reaped == pid {
                rt::puts("pearinit: shell exited, raw status ");
                rt::put_number(status as i64);
                rt::puts(" (signal ");
                rt::put_number((status & 0x7f) as i64);
                rt::puts(")\n");
                break;
            }
        }
    }
}

#[unsafe(naked)]
#[no_mangle]
pub unsafe extern "C" fn _start() -> ! {
    // The kernel builds the first thread's stack itself and its initial RSP is
    // not guaranteed to follow the SysV convention Rust code assumes (16-byte
    // aligned at a function boundary). Realign it before doing anything else;
    // `call` then puts `rust_start` at the expected rsp % 16 == 8.
    core::arch::naked_asm!(
        "and rsp, -16",
        "call {entry}",
        "ud2",
        entry = sym rust_start,
    )
}

extern "C" fn rust_start() -> ! {
    if setup_console() < 0 {
        // No console at all: keep running so PID 1 does not exit, but there is
        // nothing else useful to do.
        loop {
            core::hint::spin_loop();
        }
    }

    rt::puts("pearinit: PID 1 running on Darwin/XNU\n");
    rt::puts("pearinit: console is /dev/console\n");
    supervise()
}
