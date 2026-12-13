// SPDX-License-Identifier: MIT

//! Minimal shell for the pearOS serial console.
//!
//! This is the first program `pearinit` runs. It is deliberately tiny and
//! static: with no libSystem there is no `readline`, no libc `printf`, and
//! external commands are limited to what is already in the image. It exists to
//! prove the interactive path end to end — console read, line editing, argument
//! parsing, fork/exec and wait — and to be the bootstrap shell until the real
//! userland (`zsh`, `sh`, coreutils) can be built.
//!
//! Builtins: `echo`, `cd`, `pwd`, `help`, `exit`. Anything else is exec'd from
//! `/bin/NAME`, `./NAME` or an absolute path with the inherited descriptors, so
//! binaries added to the image work without changing the shell.
//!
//! All state lives in `Shell`, on the stack: no mutable statics. (A `static
//! mut` handed out as `&'static [u8]` while later mutated is undefined
//! behaviour, and LLVM does miscompile it.)

#![no_std]
#![no_main]

use core::panic::PanicInfo;

use pearos_rt as rt;

/// Longest line the shell keeps, including the NUL sentinel.
const LINE_MAX: usize = 512;
const ARG_MAX: usize = 32;
const PATH_MAX: usize = 256;

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    rt::puts("pearsh: panic\n");
    rt::exit(127)
}

/// Append `name` to a base directory, `/` and `.`/`..` aware. Returns the
/// buffer and its used length: the buffer is zero-filled, but the tail must not
/// be relied on as a terminator because `..` truncates in place.
fn join_path(base: &[u8], name: &[u8]) -> ([u8; PATH_MAX], usize) {
    let mut out = [0u8; PATH_MAX];
    let mut n = 0usize;

    if name.first() == Some(&b'/') {
        out[n] = b'/';
        n += 1;
    } else {
        for &b in base {
            if n < PATH_MAX - 1 {
                out[n] = b;
                n += 1;
            }
        }
    }

    for component in name.split(|&b| b == b'/') {
        if component.is_empty() || component == b"." {
            continue;
        }
        if component == b".." {
            // Drop the trailing slash, then the last component; ".." at the
            // root stays at the root.
            if n > 0 && out[n - 1] == b'/' && n > 1 {
                n -= 1;
            }
            while n > 0 && out[n - 1] != b'/' {
                n -= 1;
            }
            if n > 0 && out[n - 1] == b'/' {
                n -= 1;
            }
            if n == 0 {
                out[n] = b'/';
                n += 1;
            }
            continue;
        }
        if n > 0 && out[n - 1] != b'/' {
            out[n] = b'/';
            n += 1;
        }
        for &b in component {
            if n < PATH_MAX - 1 {
                out[n] = b;
                n += 1;
            }
        }
    }

    if n == 0 {
        out[0] = b'/';
        n = 1;
    }
    (out, n)
}

/// Read a C string (an argument pointer from `execve`/`argv`).
fn arg_bytes<'a>(arg: *const u8) -> &'a [u8] {
    let mut len = 0;
    unsafe {
        while *arg.add(len) != 0 {
            len += 1;
        }
        core::slice::from_raw_parts(arg, len)
    }
}

struct Shell {
    /// Absolute current directory. Darwin resolves relative paths in the kernel
    /// and there is no `getcwd()` syscall, so the shell tracks it itself.
    cwd: [u8; PATH_MAX],
    cwd_len: usize,
}

impl Shell {
    const fn new() -> Self {
        let mut cwd = [0u8; PATH_MAX];
        cwd[0] = b'/';
        Self { cwd, cwd_len: 1 }
    }

    fn cwd(&self) -> &[u8] {
        &self.cwd[..self.cwd_len]
    }

    /// Print a line. Arguments are printed as-is, whatever bytes they hold.
    fn puts(&self, text: &[u8]) {
        rt::put_bytes(text);
    }

    fn prompt(&self) {
        self.puts(self.cwd());
        self.puts(b" # ");
    }

    fn cmd_echo(&self, args: &[*const u8]) {
        for (i, &arg) in args.iter().enumerate() {
            if i != 0 {
                self.puts(b" ");
            }
            self.puts(arg_bytes(arg));
        }
        self.puts(b"\n");
    }

    fn cmd_cd(&mut self, args: &[*const u8]) {
        let target: &[u8] = if args.is_empty() {
            b"/"
        } else {
            arg_bytes(args[0])
        };
        let (mut path, len) = join_path(self.cwd(), target);
        if len >= PATH_MAX - 1 {
            self.puts(b"cd: path too long\n");
            return;
        }
        // `join_path` may leave stale bytes after a `..` truncation, so write
        // the terminator explicitly rather than trusting the tail.
        path[len] = 0;
        let err = rt::chdir(&path[..=len]);
        if err < 0 {
            // The runtime returns -errno; print the errno the way a user
            // expects to read it.
            self.puts(b"cd: cannot change directory: ");
            rt::put_number(-err);
            self.puts(b"\n");
            return;
        }
        self.cwd[..len].copy_from_slice(&path[..len]);
        self.cwd_len = len;
    }

    fn cmd_help(&self) {
        self.puts(b"pearOS bootstrap shell\n");
        self.puts(b"builtins: echo cd pwd help exit\n");
        self.puts(b"other commands run from /bin/NAME, ./NAME or an absolute path\n");
    }

    /// Run an external command: `/bin/NAME`, `./NAME`, or an absolute path.
    /// `argv` includes argv[0] and is NUL-terminated.
    fn run_external(&self, name: &[u8], argv: &[*const u8]) -> i64 {
        let mut path = [0u8; PATH_MAX];
        let mut n = 0usize;

        if name.first() == Some(&b'/') {
            for &b in name {
                if n < PATH_MAX - 1 {
                    path[n] = b;
                    n += 1;
                }
            }
        } else if name.starts_with(b"./") || name.starts_with(b"../") {
            let (joined, len) = join_path(self.cwd(), name);
            path[..len].copy_from_slice(&joined[..len]);
            n = len;
        } else {
            for &b in b"/bin/" {
                path[n] = b;
                n += 1;
            }
            for &b in name {
                if n < PATH_MAX - 1 {
                    path[n] = b;
                    n += 1;
                }
            }
        }
        if n >= PATH_MAX - 1 {
            self.puts(b"pearsh: path too long\n");
            return -1;
        }
        path[n] = 0;

        let child = rt::fork();
        if child == 0 {
            let envp: [*const u8; 1] = [core::ptr::null()];
            let err = rt::execve(&path[..=n], argv, &envp);
            self.puts(b"pearsh: cannot exec: ");
            // `execve` returns -errno; show the errno itself.
            rt::put_number(-err);
            self.puts(b"\n");
            rt::exit(127);
        }
        if child < 0 {
            self.puts(b"pearsh: fork failed: ");
            rt::put_number(-child);
            self.puts(b"\n");
            return child;
        }
        let mut status: i32 = 0;
        let reaped = rt::wait4(child, &mut status, 0);
        if reaped < 0 {
            return reaped;
        }
        ((status >> 8) & 0xff) as i64
    }

    fn run_line(&mut self, line: &[u8]) {
        let mut buf = [0u8; LINE_MAX];
        let mut argv = [core::ptr::null::<u8>(); ARG_MAX];
        let argc = parse(line, &mut buf, &mut argv);
        if argc == 0 {
            return;
        }
        argv[argc] = core::ptr::null();
        let name = arg_bytes(argv[0]);
        let args = &argv[1..argc];

        match name {
            b"exit" => rt::exit(0),
            b"echo" => self.cmd_echo(args),
            b"pwd" => {
                self.puts(self.cwd());
                self.puts(b"\n");
            }
            b"cd" => self.cmd_cd(args),
            b"help" => self.cmd_help(),
            _ => {
                self.run_external(name, &argv[..=argc]);
            }
        }
    }
}

/// Split `line` on spaces/tabs, writing NUL-terminated words into `buf` and
/// their addresses into `argv`. Returns the number of arguments, leaving one
/// `argv` slot free for the terminating NULL. Both buffers are bounds-checked:
/// an over-long line stops at the last argument that fits.
fn parse(line: &[u8], buf: &mut [u8; LINE_MAX], argv: &mut [*const u8; ARG_MAX]) -> usize {
    let mut argc = 0;
    let mut i = 0;
    let mut out = 0;
    // Keep a slot for the NULL terminator `run_line` appends.
    while i < line.len() && argc < ARG_MAX - 1 {
        while i < line.len() && (line[i] == b' ' || line[i] == b'\t') {
            i += 1;
        }
        if i >= line.len() {
            break;
        }
        argv[argc] = buf.as_ptr().wrapping_add(out);
        argc += 1;
        while i < line.len() && line[i] != b' ' && line[i] != b'\t' {
            // Reserve the last byte for this word's NUL.
            if out >= buf.len() - 1 {
                break;
            }
            buf[out] = line[i];
            out += 1;
            i += 1;
        }
        buf[out] = 0;
        out += 1;
        // Out of buffer: ignore the rest of the line rather than overflow.
        if out >= buf.len() - 1 {
            break;
        }
    }
    argc
}

/// Read one line from stdin into `line`. Returns the length without the
/// newline, or -1 on end of file.
fn read_line(line: &mut [u8]) -> i64 {
    let mut len = 0usize;
    let mut byte = [0u8; 1];
    loop {
        let n = rt::read(0, &mut byte);
        if n < 0 {
            return n;
        }
        if n == 0 {
            return -1;
        }
        // The console is a line-mode tty: read() returns one line at a time,
        // but it may be delivered in pieces, so handle every byte received.
        for i in 0..n as usize {
            match byte[i] {
                b'\r' | b'\n' => {
                    rt::puts("\n");
                    return len as i64;
                }
                // Backspace / delete: erase the character on the console.
                0x7f | 0x08 => {
                    if len > 0 {
                        len -= 1;
                        rt::puts("\x08 \x08");
                    }
                }
                // Ctrl-C: abandon the line.
                0x03 => {
                    rt::puts("^C\n");
                    return 0;
                }
                // Ctrl-D on an empty line ends the shell.
                0x04 => {
                    if len == 0 {
                        return -1;
                    }
                }
                c => {
                    if len < line.len() - 1 {
                        line[len] = c;
                        len += 1;
                        rt::put_bytes(&[c]);
                    }
                }
            }
        }
    }
}

#[unsafe(naked)]
#[no_mangle]
pub unsafe extern "C" fn _start() -> ! {
    // XNU builds the first user thread's stack itself, and its initial RSP does
    // not necessarily follow the SysV convention Rust code assumes. Realign it
    // before running any Rust code: `call` then leaves rsp % 16 == 8 at the
    // entry of `rust_start`, as the ABI requires.
    core::arch::naked_asm!(
        "and rsp, -16",
        "call {entry}",
        "ud2",
        entry = sym rust_start,
    )
}

extern "C" fn rust_start() -> ! {
    // pearinit already opened /dev/console on 0/1/2; a direct exec (there is no
    // dyld yet) should end up with them too.
    let fd = rt::open(b"/dev/console\0", rt::O_RDWR, 0);
    if fd >= 0 && fd != 0 {
        rt::dup2(fd as i32, 0);
        rt::dup2(fd as i32, 1);
        rt::dup2(fd as i32, 2);
        rt::close(fd as i32);
    }

    rt::puts("\npearOS bootstrap shell (pearsh) -- type 'help'\n\n");

    let mut shell = Shell::new();
    let mut line = [0u8; LINE_MAX];
    loop {
        shell.prompt();
        let len = read_line(&mut line);
        if len < 0 {
            // EOF on the console: exit; init restarts the shell.
            rt::puts("\n");
            rt::exit(0);
        }
        let len = len as usize;
        shell.run_line(&line[..len]);
    }
}
