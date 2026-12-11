// SPDX-License-Identifier: MIT

//! Minimal Mach-O 64 parser for the XNU kernel image.
//!
//! Only the load commands pearBoot needs are decoded: `LC_SEGMENT_64` and
//! `LC_UNIXTHREAD`. All offsets are validated against the slice before use.

pub const MH_MAGIC_64: u32 = 0xfeed_facf;
pub const CPU_TYPE_X86_64: i32 = 0x0100_0007;
pub const MH_EXECUTE: u32 = 0x2;
pub const LC_SEGMENT_64: u32 = 0x19;
pub const LC_UNIXTHREAD: u32 = 0x5;
pub const X86_THREAD_STATE64: u32 = 4;

#[derive(Debug, Clone, Copy)]
pub struct Segment {
    pub name: [u8; 16],
    pub vmaddr: u64,
    pub vmsize: u64,
    pub fileoff: u64,
    pub filesize: u64,
}

impl Segment {
    pub fn name_str(&self) -> &str {
        let end = self.name.iter().position(|&b| b == 0).unwrap_or(16);
        core::str::from_utf8(&self.name[..end]).unwrap_or("?")
    }

    /// True for segments which only reserve zero-filled memory.
    pub fn is_zerofill(&self) -> bool {
        self.filesize == 0
    }
}

#[derive(Debug)]
pub struct MachO<'a> {
    pub raw: &'a [u8],
    pub segments: [Option<Segment>; 16],
    pub nsegments: usize,
    pub entry: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    TooShort,
    BadMagic,
    NotX86_64,
    NotExecutable,
    BadLoadCommand,
    TooManySegments,
    NoSegments,
    NoEntryPoint,
    BadThreadState,
}

/// Read a little-endian `u32` at `off`.
fn u32_at(raw: &[u8], off: usize) -> Result<u32, Error> {
    let bytes = raw.get(off..off + 4).ok_or(Error::TooShort)?;
    Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

fn i32_at(raw: &[u8], off: usize) -> Result<i32, Error> {
    Ok(u32_at(raw, off)? as i32)
}

fn u64_at(raw: &[u8], off: usize) -> Result<u64, Error> {
    let bytes = raw.get(off..off + 8).ok_or(Error::TooShort)?;
    Ok(u64::from_le_bytes([
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
    ]))
}

impl<'a> MachO<'a> {
    pub fn parse(raw: &'a [u8]) -> Result<Self, Error> {
        if raw.len() < 32 {
            return Err(Error::TooShort);
        }
        if u32_at(raw, 0)? != MH_MAGIC_64 {
            return Err(Error::BadMagic);
        }
        if i32_at(raw, 4)? != CPU_TYPE_X86_64 {
            return Err(Error::NotX86_64);
        }
        if u32_at(raw, 12)? != MH_EXECUTE {
            return Err(Error::NotExecutable);
        }

        let ncmds = u32_at(raw, 16)? as usize;
        let sizeofcmds = u32_at(raw, 20)? as usize;
        let cmds_end = 32usize
            .checked_add(sizeofcmds)
            .ok_or(Error::BadLoadCommand)?;
        if cmds_end > raw.len() {
            return Err(Error::TooShort);
        }

        let mut segments = [None; 16];
        let mut nsegments = 0usize;
        let mut entry = 0u64;
        let mut found_entry = false;
        let mut off = 32usize;

        for _ in 0..ncmds {
            if off.checked_add(8).ok_or(Error::BadLoadCommand)? > cmds_end {
                return Err(Error::BadLoadCommand);
            }
            let cmd = u32_at(raw, off)?;
            let cmdsize = u32_at(raw, off + 4)? as usize;
            if cmdsize < 8
                || !cmdsize.is_multiple_of(8)
                || off.checked_add(cmdsize).ok_or(Error::BadLoadCommand)? > cmds_end
            {
                return Err(Error::BadLoadCommand);
            }

            match cmd {
                LC_SEGMENT_64 => {
                    if cmdsize < 72 {
                        return Err(Error::BadLoadCommand);
                    }
                    // nsects lives at cmdsize-4 of the 64-byte fixed portion (offset 64).
                    let nsects = u32_at(raw, off + 64)? as usize;
                    let sections = nsects.checked_mul(80).ok_or(Error::BadLoadCommand)?;
                    let sections_end = off
                        .checked_add(72)
                        .and_then(|v| v.checked_add(sections))
                        .ok_or(Error::BadLoadCommand)?;
                    if sections_end > off + cmdsize {
                        return Err(Error::BadLoadCommand);
                    }
                    let mut name = [0u8; 16];
                    name.copy_from_slice(&raw[off + 8..off + 24]);
                    if nsegments == segments.len() {
                        return Err(Error::TooManySegments);
                    }
                    segments[nsegments] = Some(Segment {
                        name,
                        vmaddr: u64_at(raw, off + 24)?,
                        vmsize: u64_at(raw, off + 32)?,
                        fileoff: u64_at(raw, off + 40)?,
                        filesize: u64_at(raw, off + 48)?,
                    });
                    nsegments += 1;
                }
                LC_UNIXTHREAD => {
                    if cmdsize < 24 {
                        return Err(Error::BadLoadCommand);
                    }
                    let flavor = u32_at(raw, off + 8)?;
                    let count = u32_at(raw, off + 12)? as usize;
                    if flavor != X86_THREAD_STATE64 || count < 42 {
                        return Err(Error::BadThreadState);
                    }
                    // x86_thread_state64_t: rip is the 17th u64 (index 16).
                    let registers = count.checked_mul(4).ok_or(Error::BadThreadState)?;
                    let need = 16usize
                        .checked_add(16)
                        .and_then(|v| v.checked_add(registers))
                        .ok_or(Error::BadThreadState)?;
                    if need > off + cmdsize {
                        return Err(Error::BadThreadState);
                    }
                    entry = u64_at(raw, off + 16 + 16 * 8)?;
                    found_entry = true;
                }
                _ => {}
            }
            off += cmdsize;
        }

        if nsegments == 0 {
            return Err(Error::NoSegments);
        }
        if !found_entry {
            return Err(Error::NoEntryPoint);
        }
        Ok(Self {
            raw,
            segments,
            nsegments,
            entry,
        })
    }

    pub fn segments(&self) -> impl Iterator<Item = &Segment> {
        self.segments[..self.nsegments]
            .iter()
            .map(|s| s.as_ref().expect("parsed segment"))
    }
}

// `x86_thread_state64_t` has 42 u32 words = 21 u64 registers; rip is #17.
