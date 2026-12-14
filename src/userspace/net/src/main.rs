// SPDX-License-Identifier: MIT
#![no_std]
#![no_main]

use core::{ffi::CStr, net::Ipv4Addr, panic::PanicInfo};
use pearos_rt as rt;

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    rt::exit(127)
}

#[unsafe(naked)]
#[no_mangle]
pub unsafe extern "C" fn _start() -> ! {
    core::arch::naked_asm!(
        "mov rdi, [rsp]", "lea rsi, [rsp + 8]", "and rsp, -16",
        "call {entry}", "ud2", entry = sym start,
    )
}

fn check(result: i64, operation: &str) -> i64 {
    if result < 0 {
        rt::puts(operation);
        rt::puts(": errno ");
        rt::put_number(-result);
        rt::puts("\n");
        rt::exit(1);
    }
    result
}

// Darwin sockaddr_in starts with a byte length and a byte address family.
fn address(ip: Ipv4Addr, port: u16) -> [u8; 16] {
    let mut value = [0; 16];
    value[0] = 16;
    value[1] = 2;
    value[2..4].copy_from_slice(&port.to_be_bytes());
    value[4..8].copy_from_slice(&ip.octets());
    value
}

fn usage() -> ! {
    rt::puts("usage: pearnet interface local-ip prefix-length [echo-ip port]\n");
    rt::exit(2)
}

extern "C" fn start(argc: usize, argv: *const *const core::ffi::c_char) -> ! {
    if argc != 4 && argc != 6 {
        usage();
    }
    // XNU's initial stack contains argc NUL-terminated argument strings.
    let args = unsafe { core::slice::from_raw_parts(argv, argc) };
    let arg = |i: usize| {
        unsafe { CStr::from_ptr(args[i]) }
            .to_str()
            .unwrap_or_else(|_| usage())
    };
    let name = arg(1).as_bytes();
    let ip = arg(2).parse::<Ipv4Addr>().unwrap_or_else(|_| usage());
    let prefix = arg(3).parse::<u32>().unwrap_or_else(|_| usage());
    if name.is_empty() || name.len() >= 16 || prefix > 32 {
        usage();
    }
    let mask = u32::MAX.checked_shl(32 - prefix).unwrap_or(0);
    // ifaliasreq: IFNAMSIZ followed by address, broadcast, and netmask.
    let mut request = [[0u8; 16]; 4];
    request[0][..name.len()].copy_from_slice(name);
    request[1] = address(ip, 0);
    request[2] = address((u32::from(ip) | !mask).into(), 0);
    request[3] = address(mask.into(), 0);
    let fd = check(unsafe { rt::syscall3(97, 2, 2, 0) }, "socket");
    // SIOCAIFADDR = _IOW('i', 26, struct ifaliasreq); request outlives ioctl.
    check(
        unsafe { rt::syscall3(54, fd, 0x8040691a, request.as_ptr() as i64) },
        "SIOCAIFADDR",
    );
    if argc == 6 {
        let peer = address(
            arg(4).parse().unwrap_or_else(|_| usage()),
            arg(5).parse().unwrap_or_else(|_| usage()),
        );
        // Connected UDP restricts replies to the specified endpoint.
        check(
            unsafe { rt::syscall3(98, fd, peer.as_ptr() as i64, 16) },
            "connect",
        );
        for seq in 0..24u8 {
            let mut payload = *b"pearOS UDP echo!";
            payload[15] = seq;
            if check(rt::write(fd as i32, &payload), "write") != 16 {
                rt::exit(1);
            }
            // pollfd = int fd, short events, short revents. Bound each wait.
            let mut pollfd = [fd as i32, 1];
            if check(
                unsafe { rt::syscall3(230, pollfd.as_mut_ptr() as i64, 1, 3000) },
                "poll",
            ) == 0
            {
                rt::puts("UDP timeout at sequence ");
                rt::put_number(seq as i64);
                rt::puts("\n");
                rt::exit(1);
            }
            let mut reply = [0u8; 17];
            if check(rt::read(fd as i32, &mut reply), "read") != 16 || reply[..16] != payload {
                rt::puts("UDP reply mismatch\n");
                rt::exit(1);
            }
        }
        rt::puts("24 UDP echoes verified\n");
    }
    rt::close(fd as i32);
    rt::exit(0)
}
