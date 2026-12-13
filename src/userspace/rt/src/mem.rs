// SPDX-License-Identifier: MIT

//! The handful of C library functions Rust's code generator assumes exist.
//!
//! `rustc` emits calls to `memcpy`, `memset`, `memmove`, `memcmp`, `strlen`
//! and (on Darwin) `__bzero` for ordinary Rust code such as slice copies and
//! struct zeroing. On a normal Darwin target libSystem provides them. In the
//! bootstrap userland there is no libSystem, so `pearos-rt` defines them with
//! the C ABI names the linker expects (Mach-O adds the leading underscore).
//!
//! The loops use volatile accesses so the optimizer cannot recognise them and
//! replace them with a call to the very function being defined.

use core::ptr::{read_volatile, write_volatile};

/// `void *memcpy(void *dst, const void *src, size_t n)`
///
/// # Safety
/// `dst` and `src` must be valid for `n` bytes and must not overlap.
#[no_mangle]
pub unsafe extern "C" fn memcpy(dst: *mut u8, src: *const u8, n: usize) -> *mut u8 {
    let mut i = 0;
    while i < n {
        write_volatile(dst.add(i), read_volatile(src.add(i)));
        i += 1;
    }
    dst
}

/// `void *memmove(void *dst, const void *src, size_t n)`
///
/// # Safety
/// `dst` and `src` must be valid for `n` bytes; they may overlap.
#[no_mangle]
pub unsafe extern "C" fn memmove(dst: *mut u8, src: *const u8, n: usize) -> *mut u8 {
    if (dst as usize) < (src as usize) {
        let mut i = 0;
        while i < n {
            write_volatile(dst.add(i), read_volatile(src.add(i)));
            i += 1;
        }
    } else if (dst as usize) > (src as usize) {
        let mut i = n;
        while i > 0 {
            i -= 1;
            write_volatile(dst.add(i), read_volatile(src.add(i)));
        }
    }
    dst
}

/// `void *memset(void *dst, int c, size_t n)`
///
/// # Safety
/// `dst` must be valid for `n` bytes.
#[no_mangle]
pub unsafe extern "C" fn memset(dst: *mut u8, c: i32, n: usize) -> *mut u8 {
    let mut i = 0;
    while i < n {
        write_volatile(dst.add(i), c as u8);
        i += 1;
    }
    dst
}

/// `int memcmp(const void *a, const void *b, size_t n)`
///
/// # Safety
/// Both pointers must be valid for `n` bytes.
#[no_mangle]
pub unsafe extern "C" fn memcmp(a: *const u8, b: *const u8, n: usize) -> i32 {
    let mut i = 0;
    while i < n {
        let x = read_volatile(a.add(i));
        let y = read_volatile(b.add(i));
        if x != y {
            return x as i32 - y as i32;
        }
        i += 1;
    }
    0
}

/// `size_t strlen(const char *s)`
///
/// # Safety
/// `s` must point at a NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn strlen(s: *const u8) -> usize {
    let mut n = 0;
    while read_volatile(s.add(n)) != 0 {
        n += 1;
    }
    n
}

/// `void bzero(void *dst, size_t n)` — BSD's `memset(dst, 0, n)`.
///
/// # Safety
/// `dst` must be valid for `n` bytes.
#[no_mangle]
pub unsafe extern "C" fn bzero(dst: *mut u8, n: usize) {
    let mut i = 0;
    while i < n {
        write_volatile(dst.add(i), 0);
        i += 1;
    }
}

/// Darwin's libc spells the internal `bzero` `__bzero`; clang emits that name.
///
/// # Safety
/// `dst` must be valid for `n` bytes.
#[no_mangle]
pub unsafe extern "C" fn __bzero(dst: *mut u8, n: usize) {
    bzero(dst, n);
}
