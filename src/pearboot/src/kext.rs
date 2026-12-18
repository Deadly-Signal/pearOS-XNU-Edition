// SPDX-License-Identifier: MIT

//! Kext bundle metadata, validation and dependency ordering.
//!
//! This module is shared by `build.rs` (to generate and check the embedded
//! kext manifest) and by the UEFI loader (to validate and sort kexts loaded
//! from the ESP). It only depends on [`crate::plist`] and `core`, so it stays
//! usable from both a host build script and the `no_std` loader.

use crate::plist;

/// XNU rejects bundle identifiers at or above `KMOD_MAX_NAME` (64), so the
/// longest valid identifier is 63 bytes plus the terminator.
pub const MAX_IDENTIFIER_LEN: usize = 63;
pub const MAX_EXECUTABLE_LEN: usize = 63;
pub const MAX_VERSION_LEN: usize = 31;
pub const MAX_REQUIRED_LEN: usize = 31;
pub const MAX_LIBRARIES: usize = 32;
/// Upper bound on kexts ordered in one pass. Matches the core ordering table.
pub const MAX_ORDER_KEXTS: usize = 64;

const MH_MAGIC_64: u32 = 0xfeed_facf;
const CPU_TYPE_X86_64: i32 = 0x0100_0007;
const MH_KEXT_BUNDLE: u32 = 0xb;
const LC_SYMTAB: u32 = 0x2;
const FAT_MAGIC: u32 = 0xcafe_babe;
const FAT_MAGIC_64: u32 = 0xcafe_babf;
const N_STAB: u8 = 0xe0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    Plist(plist::Error),
    MissingBundleIdentifier,
    InvalidBundleIdentifier,
    MissingBundleVersion,
    InvalidBundleVersion,
    InvalidCompatibleVersion,
    CompatibleVersionTooHigh,
    InvalidPackageType,
    InvalidExecutableName,
    MissingLibraries,
    InvalidLibrary,
    InvalidLibraryVersion,
    TooManyLibraries,
    MissingKpiDependency,
    MissingExecutable,
    NotKextBundle,
    NotX86_64,
    BadMachO,
    DebugSymbols,
    TruncatedFat,
    NoX86_64Slice,
    StringTooLong(&'static str),
}

impl From<plist::Error> for Error {
    fn from(error: plist::Error) -> Self {
        Self::Plist(error)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OrderError {
    Plist(Error),
    TooMany,
    OutputTooSmall,
    Cycle,
}

impl From<Error> for OrderError {
    fn from(error: Error) -> Self {
        Self::Plist(error)
    }
}

impl From<plist::Error> for OrderError {
    fn from(error: plist::Error) -> Self {
        Self::Plist(Error::Plist(error))
    }
}

/// A bounded, NUL-free ASCII/UTF-8 string.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct FixedStr<const N: usize> {
    pub(crate) bytes: [u8; N],
    pub(crate) len: u16,
}

impl<const N: usize> Default for FixedStr<N> {
    fn default() -> Self {
        Self {
            bytes: [0; N],
            len: 0,
        }
    }
}

impl<const N: usize> FixedStr<N> {
    pub fn from_str(value: &str) -> Option<Self> {
        if value.len() > N {
            return None;
        }
        let mut out = Self::default();
        out.bytes[..value.len()].copy_from_slice(value.as_bytes());
        out.len = value.len() as u16;
        Some(out)
    }

    pub fn as_str(&self) -> &str {
        core::str::from_utf8(&self.bytes[..self.len as usize]).unwrap_or("")
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes[..self.len as usize]
    }

    pub fn len(&self) -> usize {
        self.len as usize
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
}

impl<const N: usize> core::fmt::Debug for FixedStr<N> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_tuple("FixedStr").field(&self.as_str()).finish()
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub struct Library {
    pub id: FixedStr<MAX_IDENTIFIER_LEN>,
    pub version: FixedStr<MAX_VERSION_LEN>,
}

impl core::fmt::Debug for Library {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("Library")
            .field("id", &self.id.as_str())
            .field("version", &self.version.as_str())
            .finish()
    }
}

#[derive(Clone, Copy)]
pub struct KextInfo {
    pub identifier: FixedStr<MAX_IDENTIFIER_LEN>,
    pub executable: Option<FixedStr<MAX_EXECUTABLE_LEN>>,
    pub version: FixedStr<MAX_VERSION_LEN>,
    pub compatible_version: Option<FixedStr<MAX_VERSION_LEN>>,
    pub required: Option<FixedStr<MAX_REQUIRED_LEN>>,
    pub libraries: [Library; MAX_LIBRARIES],
    pub library_count: usize,
}

impl core::fmt::Debug for KextInfo {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("KextInfo")
            .field("identifier", &self.identifier.as_str())
            .field("executable", &self.executable.as_ref().map(|s| s.as_str()))
            .field("version", &self.version.as_str())
            .field(
                "compatible_version",
                &self.compatible_version.as_ref().map(|s| s.as_str()),
            )
            .field("required", &self.required.as_ref().map(|s| s.as_str()))
            .field("libraries", &&self.libraries[..self.library_count])
            .finish()
    }
}

impl KextInfo {
    pub fn has_library(&self, identifier: &str) -> bool {
        self.libraries[..self.library_count]
            .iter()
            .any(|library| library.id.as_str() == identifier)
    }

    pub fn declares_executable(&self) -> bool {
        self.executable.is_some()
    }
}

/// Parse and validate a kext `Info.plist`.
pub fn parse_info_plist(info: &[u8]) -> Result<KextInfo, Error> {
    let document = plist::Document::parse(info)?;
    let root = document.root().as_dict().ok_or(Error::MissingBundleIdentifier)?;

    let mut identifier: FixedStr<MAX_IDENTIFIER_LEN> = FixedStr::default();
    let len = root
        .get_str("CFBundleIdentifier", &mut identifier.bytes)?
        .ok_or(Error::MissingBundleIdentifier)?;
    if len == 0 || !valid_identifier(&identifier.bytes[..len]) {
        return Err(Error::InvalidBundleIdentifier);
    }
    identifier.len = len as u16;

    if let Some(package_type) = root.get("CFBundlePackageType") {
        let mut buffer = [0u8; 32];
        let len = package_type
            .decode_str(&mut buffer)?
            .ok_or(Error::InvalidPackageType)?;
        if &buffer[..len] != b"KEXT" {
            return Err(Error::InvalidPackageType);
        }
    }

    let mut version: FixedStr<MAX_VERSION_LEN> = FixedStr::default();
    let len = root
        .get_str("CFBundleVersion", &mut version.bytes)?
        .ok_or(Error::MissingBundleVersion)?;
    if len == 0 || parse_version(core::str::from_utf8(&version.bytes[..len]).unwrap_or("")).is_none()
    {
        return Err(Error::InvalidBundleVersion);
    }
    version.len = len as u16;

    let compatible_version = match root.get("OSBundleCompatibleVersion") {
        Some(node) => {
            let mut value: FixedStr<MAX_VERSION_LEN> = FixedStr::default();
            let len = node
                .decode_str(&mut value.bytes)?
                .filter(|&len| len != 0)
                .ok_or(Error::InvalidCompatibleVersion)?;
            let parsed = parse_version(
                core::str::from_utf8(&value.bytes[..len]).unwrap_or(""),
            )
            .ok_or(Error::InvalidCompatibleVersion)?;
            value.len = len as u16;
            if parsed > parse_version(version.as_str()).ok_or(Error::InvalidBundleVersion)? {
                return Err(Error::CompatibleVersionTooHigh);
            }
            Some(value)
        }
        None => None,
    };

    let executable = match root.get("CFBundleExecutable") {
        Some(node) => {
            let mut value: FixedStr<MAX_EXECUTABLE_LEN> = FixedStr::default();
            let len = node
                .decode_str(&mut value.bytes)?
                .filter(|&len| len != 0)
                .ok_or(Error::InvalidExecutableName)?;
            if !valid_filename(&value.bytes[..len]) {
                return Err(Error::InvalidExecutableName);
            }
            value.len = len as u16;
            Some(value)
        }
        None => None,
    };

    let required = match root.get("OSBundleRequired") {
        Some(node) => {
            let mut value: FixedStr<MAX_REQUIRED_LEN> = FixedStr::default();
            let len = node
                .decode_str(&mut value.bytes)?
                .filter(|&len| len != 0)
                .ok_or(Error::StringTooLong("OSBundleRequired"))?;
            value.len = len as u16;
            Some(value)
        }
        None => None,
    };

    // Every executable 64-bit kext must declare at least one
    // com.apple.kpi.* library; the kernel synthesises those components from
    // its own symbol sets. Codeless info-only kexts (personality injectors)
    // are accepted with no libraries, matching OSKext::load().
    let libraries_node = if let Some(node) = root.get("OSBundleLibraries_x86_64") {
        Some(node.as_dict().ok_or(Error::InvalidLibrary)?)
    } else if let Some(node) = root.get("OSBundleLibraries") {
        Some(node.as_dict().ok_or(Error::InvalidLibrary)?)
    } else {
        None
    };

    let mut libraries = [Library::default(); MAX_LIBRARIES];
    let mut library_count = 0usize;
    let mut has_kpi = false;
    if let Some(libraries_node) = libraries_node {
        for item in libraries_node.iter() {
            let (raw_key, value) = item?;
            if library_count == MAX_LIBRARIES {
                return Err(Error::TooManyLibraries);
            }
            let mut key_bytes = [0u8; MAX_IDENTIFIER_LEN];
            let key_len = plist::unescape(raw_key, &mut key_bytes)?;
            if key_len == 0 || !valid_identifier(&key_bytes[..key_len]) {
                return Err(Error::InvalidLibrary);
            }
            let mut version_bytes = [0u8; MAX_VERSION_LEN];
            let version_len = value
                .decode_str(&mut version_bytes)?
                .filter(|&len| len != 0)
                .ok_or(Error::InvalidLibraryVersion)?;
            if parse_version(
                core::str::from_utf8(&version_bytes[..version_len]).unwrap_or(""),
            )
            .is_none()
            {
                return Err(Error::InvalidLibraryVersion);
            }
            let id = FixedStr::<MAX_IDENTIFIER_LEN>::from_str(
                core::str::from_utf8(&key_bytes[..key_len]).unwrap_or(""),
            )
            .ok_or(Error::InvalidLibrary)?;
            let version = FixedStr::<MAX_VERSION_LEN>::from_str(
                core::str::from_utf8(&version_bytes[..version_len]).unwrap_or(""),
            )
            .ok_or(Error::InvalidLibraryVersion)?;
            if id.as_str().starts_with("com.apple.kpi.") {
                has_kpi = true;
            }
            libraries[library_count] = Library { id, version };
            library_count += 1;
        }
    }
    if executable.is_some() {
        if library_count == 0 {
            return Err(Error::MissingLibraries);
        }
        if !has_kpi {
            return Err(Error::MissingKpiDependency);
        }
    }

    Ok(KextInfo {
        identifier,
        executable,
        version,
        compatible_version,
        required,
        libraries,
        library_count,
    })
}

/// Parse just the bundle identifier. Used by dependency ordering without
/// keeping the full metadata for every kext live at once.
pub fn parse_identifier(info: &[u8]) -> Result<FixedStr<MAX_IDENTIFIER_LEN>, Error> {
    let document = plist::Document::parse(info)?;
    let root = document.root().as_dict().ok_or(Error::MissingBundleIdentifier)?;
    let mut identifier: FixedStr<MAX_IDENTIFIER_LEN> = FixedStr::default();
    let len = root
        .get_str("CFBundleIdentifier", &mut identifier.bytes)?
        .ok_or(Error::MissingBundleIdentifier)?;
    if len == 0 || !valid_identifier(&identifier.bytes[..len]) {
        return Err(Error::InvalidBundleIdentifier);
    }
    identifier.len = len as u16;
    Ok(identifier)
}

/// Validate the executable for `info` and return the thin x86_64 kext image.
///
/// A codeless kext (no `CFBundleExecutable`) may pass an empty slice and gets
/// `Ok(None)`. Universal (fat) binaries are narrowed to their x86_64 slice,
/// which is what the kernel expects in `_BooterKextFileInfo`.
pub fn validate_executable<'a>(
    info: &KextInfo,
    executable: &'a [u8],
) -> Result<Option<&'a [u8]>, Error> {
    if !info.declares_executable() {
        return Ok(None);
    }
    if executable.is_empty() {
        return Err(Error::MissingExecutable);
    }
    let slice = select_x86_64_slice(executable)?;
    validate_kext_macho(slice)?;
    Ok(Some(slice))
}

/// Return the x86_64 slice of a thin or universal Mach-O file.
pub fn select_x86_64_slice(raw: &[u8]) -> Result<&[u8], Error> {
    if raw.len() < 4 {
        return Err(Error::BadMachO);
    }
    let magic = read_be_u32(raw, 0);
    match magic {
        FAT_MAGIC => {
            if raw.len() < 8 {
                return Err(Error::TruncatedFat);
            }
            let count = read_be_u32(raw, 4) as usize;
            if count == 0 || count > 32 {
                return Err(Error::TruncatedFat);
            }
            let mut found: Option<&[u8]> = None;
            for index in 0..count {
                let base = 8usize
                    .checked_add(index.checked_mul(20).ok_or(Error::TruncatedFat)?)
                    .ok_or(Error::TruncatedFat)?;
                if base + 20 > raw.len() {
                    return Err(Error::TruncatedFat);
                }
                let cpu_type = read_be_u32(raw, base) as i32;
                let offset = read_be_u32(raw, base + 8) as usize;
                let size = read_be_u32(raw, base + 12) as usize;
                let slice = raw
                    .get(offset..offset.checked_add(size).ok_or(Error::TruncatedFat)?)
                    .ok_or(Error::TruncatedFat)?;
                if cpu_type == CPU_TYPE_X86_64 && is_kext_macho(slice) {
                    found = Some(slice);
                    break;
                }
                if cpu_type == CPU_TYPE_X86_64 && found.is_none() {
                    found = Some(slice);
                }
            }
            found.ok_or(Error::NoX86_64Slice)
        }
        FAT_MAGIC_64 => {
            if raw.len() < 8 {
                return Err(Error::TruncatedFat);
            }
            let count = read_be_u32(raw, 4) as usize;
            if count == 0 || count > 32 {
                return Err(Error::TruncatedFat);
            }
            let mut found: Option<&[u8]> = None;
            for index in 0..count {
                let base = 8usize
                    .checked_add(index.checked_mul(32).ok_or(Error::TruncatedFat)?)
                    .ok_or(Error::TruncatedFat)?;
                if base + 32 > raw.len() {
                    return Err(Error::TruncatedFat);
                }
                let cpu_type = read_be_u32(raw, base) as i32;
                let offset = u64::from_be_bytes(
                    raw[base + 8..base + 16].try_into().map_err(|_| Error::TruncatedFat)?,
                ) as usize;
                let size = u64::from_be_bytes(
                    raw[base + 16..base + 24].try_into().map_err(|_| Error::TruncatedFat)?,
                ) as usize;
                let slice = raw
                    .get(offset..offset.checked_add(size).ok_or(Error::TruncatedFat)?)
                    .ok_or(Error::TruncatedFat)?;
                if cpu_type == CPU_TYPE_X86_64 && is_kext_macho(slice) {
                    found = Some(slice);
                    break;
                }
                if cpu_type == CPU_TYPE_X86_64 && found.is_none() {
                    found = Some(slice);
                }
            }
            found.ok_or(Error::NoX86_64Slice)
        }
        _ => Ok(raw),
    }
}

fn is_kext_macho(raw: &[u8]) -> bool {
    raw.len() >= 32
        && read_le_u32(raw, 0) == MH_MAGIC_64
        && read_le_u32(raw, 4) as i32 == CPU_TYPE_X86_64
        && read_le_u32(raw, 12) == MH_KEXT_BUNDLE
}

/// Validate a thin x86_64 kext Mach-O as far as KXLD requires up front.
pub fn validate_kext_macho(raw: &[u8]) -> Result<(), Error> {
    if raw.len() < 32 {
        return Err(Error::BadMachO);
    }
    if read_le_u32(raw, 0) != MH_MAGIC_64 {
        return Err(Error::NotKextBundle);
    }
    if read_le_u32(raw, 4) as i32 != CPU_TYPE_X86_64 {
        return Err(Error::NotX86_64);
    }
    if read_le_u32(raw, 12) != MH_KEXT_BUNDLE {
        return Err(Error::NotKextBundle);
    }
    let ncmds = read_le_u32(raw, 16) as usize;
    let sizeofcmds = read_le_u32(raw, 20) as usize;
    let commands_end = 32usize
        .checked_add(sizeofcmds)
        .ok_or(Error::BadMachO)?;
    if commands_end > raw.len() {
        return Err(Error::BadMachO);
    }
    let mut offset = 32usize;
    for _ in 0..ncmds {
        if offset.checked_add(8).ok_or(Error::BadMachO)? > commands_end {
            return Err(Error::BadMachO);
        }
        let command = read_le_u32(raw, offset);
        let size = read_le_u32(raw, offset + 4) as usize;
        if size < 8 || !size.is_multiple_of(8) || offset.checked_add(size).ok_or(Error::BadMachO)? > commands_end {
            return Err(Error::BadMachO);
        }
        if command == LC_SYMTAB {
            if size < 24 {
                return Err(Error::BadMachO);
            }
            let symoff = read_le_u32(raw, offset + 8) as usize;
            let nsyms = read_le_u32(raw, offset + 12) as usize;
            let stroff = read_le_u32(raw, offset + 16) as usize;
            let strsize = read_le_u32(raw, offset + 20) as usize;
            let sym_end = nsyms
                .checked_mul(16)
                .and_then(|bytes| symoff.checked_add(bytes))
                .ok_or(Error::BadMachO)?;
            if sym_end > raw.len()
                || stroff.checked_add(strsize).ok_or(Error::BadMachO)? > raw.len()
            {
                return Err(Error::BadMachO);
            }
            // KXLD rejects any symbol table with debug (N_STAB) entries.
            for index in 0..nsyms {
                let entry = symoff + index * 16;
                if raw[entry + 4] & N_STAB == N_STAB {
                    return Err(Error::DebugSymbols);
                }
            }
        }
        offset += size;
    }
    Ok(())
}

/// Order kexts so every dependency that is also in the set comes first.
///
/// `infos` are Info.plist bytes in preferred load order; `out` receives a
/// permutation of indices with the same length. Kernel-provided
/// `com.apple.kpi.*` libraries are ignored, as are libraries absent from the
/// set (the caller can diagnose those separately). Cycles are reported.
pub fn order_kexts(infos: &[&[u8]], out: &mut [usize]) -> Result<usize, OrderError> {
    let count = infos.len();
    if count > MAX_ORDER_KEXTS || out.len() < count {
        return Err(OrderError::TooMany);
    }
    if count == 0 {
        return Ok(0);
    }

    let mut identifiers = [FixedStr::<MAX_IDENTIFIER_LEN>::default(); MAX_ORDER_KEXTS];
    for (index, info) in infos.iter().enumerate() {
        identifiers[index] = parse_identifier(info)?;
    }

    // Bit i of `dependencies[n]` means node n needs node i before it.
    let mut dependencies = [0u64; MAX_ORDER_KEXTS];
    for (index, info) in infos.iter().enumerate() {
        let parsed = parse_info_plist(info)?;
        let mut mask = 0u64;
        for library in &parsed.libraries[..parsed.library_count] {
            let id = library.id.as_str();
            if id.starts_with("com.apple.kpi.") {
                continue;
            }
            for (candidate, known) in identifiers[..count].iter().enumerate() {
                if known.as_str() == id {
                    mask |= 1u64 << candidate;
                }
            }
        }
        dependencies[index] = mask;
    }

    let mut emitted = 0u64;
    let mut written = 0usize;
    let mut done = [false; MAX_ORDER_KEXTS];
    while written < count {
        let mut pick = None;
        // Choosing the lowest ready index preserves the preferred order.
        for index in 0..count {
            if done[index] {
                continue;
            }
            if dependencies[index] & !emitted == 0 {
                pick = Some(index);
                break;
            }
        }
        let Some(index) = pick else {
            return Err(OrderError::Cycle);
        };
        done[index] = true;
        emitted |= 1u64 << index;
        out[written] = index;
        written += 1;
    }
    Ok(written)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MissingLibrary {
    pub kext_index: usize,
    /// The first missing or incompatible dependency's bundle identifier.
    pub library: FixedStr<MAX_IDENTIFIER_LEN>,
    pub incompatible: bool,
}

/// Check the library graph against the set and report a missing or
/// incompatible dependency. Kernel KPI libraries are synthesised by XNU and
/// are not checked here.
pub fn first_dependency_problem(infos: &[&[u8]]) -> Result<Option<MissingLibrary>, Error> {
    let count = infos.len();
    if count > MAX_ORDER_KEXTS {
        return Err(Error::InvalidLibrary);
    }
    let mut identifiers = [FixedStr::<MAX_IDENTIFIER_LEN>::default(); MAX_ORDER_KEXTS];
    for (index, info) in infos.iter().enumerate() {
        identifiers[index] = parse_identifier(info)?;
    }
    for (index, info) in infos.iter().enumerate() {
        let parsed = parse_info_plist(info)?;
        for library in &parsed.libraries[..parsed.library_count] {
            let id = library.id.as_str();
            if id.starts_with("com.apple.kpi.") {
                continue;
            }
            let Some(target) = identifiers[..count]
                .iter()
                .position(|known| known.as_str() == id)
            else {
                return Ok(Some(MissingLibrary {
                    kext_index: index,
                    library: library.id,
                    incompatible: false,
                }));
            };
            let target_info = parse_info_plist(infos[target])?;
            let Some(compatible) = target_info.compatible_version else {
                // XNU leaves compatibleVersion at -1 when the key is absent,
                // which makes every dependent fail isCompatibleWithVersion().
                return Ok(Some(MissingLibrary {
                    kext_index: index,
                    library: library.id,
                    incompatible: true,
                }));
            };
            let requested = parse_version(library.version.as_str())
                .ok_or(Error::InvalidLibraryVersion)?;
            let available = parse_version(target_info.version.as_str())
                .ok_or(Error::InvalidBundleVersion)?;
            let minimum = parse_version(compatible.as_str())
                .ok_or(Error::InvalidCompatibleVersion)?;
            if minimum > available || requested > available {
                return Ok(Some(MissingLibrary {
                    kext_index: index,
                    library: library.id,
                    incompatible: true,
                }));
            }
        }
    }
    Ok(None)
}

/// Parse an XNU `OSKextVersion` string. Only the comparison order matters
/// here, matching the packed representation in `libkern/OSKextVersion.c`.
pub fn parse_version(raw: &str) -> Option<(u16, u16, u16, u8, u16)> {
    let bytes = raw.trim().as_bytes();
    if bytes.is_empty() || !bytes[0].is_ascii_digit() {
        return None;
    }
    let mut pos = 0usize;
    let parse_field = |pos: &mut usize, max_digits: usize| -> Option<u16> {
        let mut value = 0u32;
        let mut digits = 0usize;
        while *pos < bytes.len() && digits < max_digits {
            let byte = bytes[*pos];
            if byte.is_ascii_digit() {
                value = value * 10 + (byte - b'0') as u32;
                *pos += 1;
                digits += 1;
            } else {
                break;
            }
        }
        if digits == 0 {
            return None;
        }
        // More than the allowed number of digits is only invalid if the next
        // character is another digit.
        if *pos < bytes.len() && bytes[*pos].is_ascii_digit() {
            return None;
        }
        Some(value as u16)
    };

    let major = parse_field(&mut pos, 4)?;
    let mut minor = 0u16;
    let mut revision = 0u16;
    if pos < bytes.len() && bytes[pos] == b'.' {
        pos += 1;
        minor = parse_field(&mut pos, 4)?;
        if pos < bytes.len() && bytes[pos] == b'.' {
            pos += 1;
            revision = parse_field(&mut pos, 4)?;
        }
    }
    let mut stage = 9u8;
    let mut level = 0u16;
    if pos < bytes.len() && !bytes[pos].is_ascii_whitespace() {
        let marker = bytes[pos];
        pos += 1;
        stage = match marker {
            b'd' => 1,
            b'a' => 3,
            b'b' => 5,
            b'f' => {
                if pos < bytes.len() && bytes[pos] == b'c' {
                    pos += 1;
                }
                7
            }
            _ => return None,
        };
        let mut digits = 0usize;
        while pos < bytes.len() && digits < 3 && bytes[pos].is_ascii_digit() {
            level = level * 10 + (bytes[pos] - b'0') as u16;
            pos += 1;
            digits += 1;
        }
        if digits == 0 || level > 255 {
            return None;
        }
    }
    while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
        pos += 1;
    }
    if pos != bytes.len() {
        return None;
    }
    Some((major, minor, revision, stage, level))
}

fn valid_identifier(bytes: &[u8]) -> bool {
    !bytes.is_empty()
        && bytes.len() <= MAX_IDENTIFIER_LEN
        && bytes.iter().all(|byte| byte.is_ascii_graphic())
}

fn valid_filename(bytes: &[u8]) -> bool {
    !bytes.is_empty()
        && bytes.len() <= MAX_EXECUTABLE_LEN
        && bytes.iter().all(|byte| byte.is_ascii_graphic())
        && !bytes.iter().any(|&byte| byte == b'/' || byte == b'\\')
        && bytes != b"."
        && bytes != b".."
}

fn read_be_u32(raw: &[u8], offset: usize) -> u32 {
    u32::from_be_bytes([
        raw[offset],
        raw[offset + 1],
        raw[offset + 2],
        raw[offset + 3],
    ])
}

fn read_le_u32(raw: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes([
        raw[offset],
        raw[offset + 1],
        raw[offset + 2],
        raw[offset + 3],
    ])
}

/// Property name for a `Driver-*` `/chosen/memory-map` entry.
///
/// Device-tree property names are limited to 31 bytes (`kPropNameLength` is
/// 32 including the terminator), so long bundle identifiers are shortened and
/// suffixed with a deterministic hash. The kernel only uses the name as a key
/// and for logging; the identifier comes from the Info.plist itself.
pub fn memory_map_kext_name(identifier: &str, index: usize, out: &mut [u8; 32]) -> usize {
    const PREFIX: &[u8] = b"Driver-";
    let id = identifier.as_bytes();
    if PREFIX.len() + id.len() <= 31 {
        out[..PREFIX.len()].copy_from_slice(PREFIX);
        out[PREFIX.len()..PREFIX.len() + id.len()].copy_from_slice(id);
        return PREFIX.len() + id.len();
    }
    memory_map_kext_name_hashed(identifier, index, out)
}

/// Always use the shortened `Driver-<prefix>-<hash>-<index>` form. Used as a
/// collision fallback if a truncated long identifier happens to match another
/// entry's short name.
pub fn memory_map_kext_name_hashed(identifier: &str, index: usize, out: &mut [u8; 32]) -> usize {
    const PREFIX: &[u8] = b"Driver-";
    let id = identifier.as_bytes();
    // `Driver-` (7) + up to 10 identifier bytes + `-` (1) + 8 hex hash +
    // `-` (1) + 2 hex index = at most 29 bytes.
    let mut hash = 0x811c_9dc5u32;
    for &byte in id {
        hash ^= byte as u32;
        hash = hash.wrapping_mul(0x0100_0193);
    }
    let mut len = 0usize;
    out[..PREFIX.len()].copy_from_slice(PREFIX);
    len += PREFIX.len();
    let keep = id.len().min(10);
    out[len..len + keep].copy_from_slice(&id[..keep]);
    len += keep;
    out[len] = b'-';
    len += 1;
    for nibble in 0..8 {
        let shift = 28 - nibble * 4;
        out[len] = b"0123456789abcdef"[((hash >> shift) & 0xf) as usize];
        len += 1;
    }
    out[len] = b'-';
    len += 1;
    let index = (index as u8) & 0xff;
    out[len] = b"0123456789abcdef"[(index >> 4) as usize];
    len += 1;
    out[len] = b"0123456789abcdef"[(index & 0xf) as usize];
    len += 1;
    len
}
