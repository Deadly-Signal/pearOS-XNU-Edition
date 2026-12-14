// SPDX-License-Identifier: MIT

#![no_std]
#![no_main]

use core::{ffi::CStr, panic::PanicInfo};
use pearos_rt as rt;

// XNU bsd/kern/syscalls.master and bsd/sys/mount.h.
const SYS_UNMOUNT: i64 = 159;
const SYS_MOUNT: i64 = 167;
const MNT_RDONLY: i64 = 1;

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    rt::write(2, b"pearmount: panic\n");
    rt::exit(127)
}

#[unsafe(naked)]
#[no_mangle]
pub unsafe extern "C" fn _start() -> ! {
    // XNU's static process entry stack starts with argc, then argv.
    core::arch::naked_asm!(
        "mov rdi, [rsp]",
        "lea rsi, [rsp + 8]",
        "and rsp, -16",
        "call {entry}",
        "ud2",
        entry = sym rust_start,
    )
}

extern "C" fn rust_start(argc: usize, argv: *const *const core::ffi::c_char) -> ! {
    // XNU provides argc readable pointers to NUL-terminated arguments.
    let args = unsafe { core::slice::from_raw_parts(argv, argc) };
    let mut args = args
        .iter()
        .skip(1)
        .map(|&arg| unsafe { CStr::from_ptr(arg) });
    let result = match (args.next(), args.next(), args.next(), args.next()) {
        (Some(option), Some(path), None, None) if option.to_bytes() == b"-u" => {
            // SAFETY: the mountpoint remains a valid C string for the syscall.
            unsafe { rt::syscall2(SYS_UNMOUNT, path.as_ptr() as i64, 0) }
        }
        (Some(option), Some(device), Some(path), None) if option.to_bytes() == b"-r" => {
            mount_ext4(device, path, MNT_RDONLY)
        }
        (Some(device), Some(path), None, None) if !device.to_bytes().starts_with(b"-") => {
            mount_ext4(device, path, 0)
        }
        _ => {
            rt::write(
                2,
                b"usage: pearmount [-r] device mountpoint\n       pearmount -u mountpoint\n",
            );
            rt::exit(2)
        }
    };
    if result < 0 {
        rt::puts("pearmount: syscall failed, errno ");
        rt::put_number(-result);
        rt::puts("\n");
        rt::exit(1);
    }
    rt::exit(0)
}

fn mount_ext4(device: &CStr, path: &CStr, flags: i64) -> i64 {
    // The VFS local-volume ABI takes a pointer to the device path pointer.
    let device_path = device.as_ptr();
    // SAFETY: all pointers and the local mount argument outlive the syscall.
    unsafe {
        rt::syscall4(
            SYS_MOUNT,
            c"ext4".as_ptr() as i64,
            path.as_ptr() as i64,
            flags,
            &device_path as *const _ as i64,
        )
    }
}
