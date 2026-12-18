// SPDX-License-Identifier: MIT

//! OpenCore-compatible configuration and boot-argument composition.
//!
//! pearBoot's built-in command line only covers what the loader itself needs
//! (`serial=3`, the console flags and the enabled feature knobs). Everything
//! else is read from the same places OpenCore uses:
//!
//! - `<ESP>/EFI/pearboot/config.plist` or `<ESP>/EFI/OC/config.plist`:
//!   `NVRAM/Add/<AppleBootGuid>/boot-args`, `NVRAM/Delete/<...>`, and
//!   `Kernel/Add` for ESP kexts.
//! - the UEFI NVRAM variable `boot-args` under the Apple boot GUID.
//!
//! This module is `no_std` so the loader and the host tests share exactly the
//! same parsing and merge rules.

use crate::kext::FixedStr;
use crate::plist;

/// Apple's `boot-args` NVRAM variable namespace (OpenCore's `4D1EDE05...` is
/// the boot GUID for other variables; this is the one XNU reads).
pub const APPLE_BOOT_VARS_GUID: &str = "7C436110-AB2A-4BBB-A880-FE41995C9F82";

pub const MAX_BOOT_ARGS_LEN: usize = crate::bootargs::BOOT_LINE_LENGTH - 1;
pub const MAX_KEXT_PATH_LEN: usize = 127;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    Plist(plist::Error),
    MissingRootDict,
    InvalidConfigShape,
    OutputTooSmall,
    InvalidEntry,
}

impl From<plist::Error> for Error {
    fn from(error: plist::Error) -> Self {
        Self::Plist(error)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ConfigBootArgs {
    /// `None` when the config does not set `boot-args`; `Some(0)` when it
    /// explicitly sets an empty string (which overrides NVRAM).
    pub value_len: Option<usize>,
    /// `NVRAM/Delete/<GUID>` contains `boot-args`.
    pub delete: bool,
}

/// Extract the OpenCore NVRAM `boot-args` configuration.
///
/// `out` receives the decoded string; its length is reported in
/// [`ConfigBootArgs::value_len`].
pub fn parse_config_boot_args(
    config: &[u8],
    out: &mut [u8],
) -> Result<ConfigBootArgs, Error> {
    let document = plist::Document::parse(config)?;
    let root = document.root().as_dict().ok_or(Error::MissingRootDict)?;
    let Some(nvram) = root.get("NVRAM").and_then(|node| node.as_dict()) else {
        return Ok(ConfigBootArgs::default());
    };

    let mut result = ConfigBootArgs::default();

    if let Some(delete) = nvram.get("Delete").and_then(|node| node.as_dict()) {
        for item in delete.iter() {
            let (raw_key, value) = item?;
            if !plist_key_matches_guid(raw_key, APPLE_BOOT_VARS_GUID) {
                continue;
            }
            match value {
                plist::Node::Array(array) => {
                    for value in array.iter() {
                        let value = value?;
                        let mut buffer = [0u8; 64];
                        if let Some(len) = value.decode_str(&mut buffer)? {
                            if &buffer[..len] == b"boot-args" {
                                result.delete = true;
                            }
                        }
                    }
                }
                plist::Node::String(raw) => {
                    let mut buffer = [0u8; 64];
                    let len = plist::unescape(raw, &mut buffer)?;
                    if &buffer[..len] == b"boot-args" {
                        result.delete = true;
                    }
                }
                _ => {}
            }
        }
    }

    if let Some(add) = nvram.get("Add").and_then(|node| node.as_dict()) {
        for item in add.iter() {
            let (raw_key, value) = item?;
            if !plist_key_matches_guid(raw_key, APPLE_BOOT_VARS_GUID) {
                continue;
            }
            let Some(guid_dict) = value.as_dict() else {
                continue;
            };
            if let Some(node) = guid_dict.get("boot-args") {
                let mut buffer = [0u8; MAX_BOOT_ARGS_LEN + 1];
                let len = node
                    .decode_str(&mut buffer)?
                    .ok_or(Error::InvalidEntry)?;
                if len > out.len() {
                    return Err(Error::OutputTooSmall);
                }
                out[..len].copy_from_slice(&buffer[..len]);
                result.value_len = Some(len);
            }
        }
    }

    Ok(result)
}

fn plist_key_matches_guid(raw: &str, guid: &str) -> bool {
    let mut buffer = [0u8; 64];
    let Ok(len) = plist::unescape(raw, &mut buffer) else {
        return false;
    };
    buffer[..len].eq_ignore_ascii_case(guid.as_bytes())
}

/// One entry of `Kernel/Add` from an OpenCore config.plist.
#[derive(Clone, Copy, Debug)]
pub struct KernelAddEntry {
    pub bundle_path: FixedStr<MAX_KEXT_PATH_LEN>,
    pub plist_path: Option<FixedStr<MAX_KEXT_PATH_LEN>>,
    pub executable_path: Option<FixedStr<MAX_KEXT_PATH_LEN>>,
    pub arch: Option<FixedStr<16>>,
    pub enabled: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct KernelAddReport {
    /// Whether `Kernel/Add` exists at all. An explicitly empty array means
    /// "load no external kexts"; a missing array lets the loader scan the
    /// conventional kext directories instead.
    pub present: bool,
    pub total: usize,
}

/// Visit every `Kernel/Add` entry in order.
pub fn for_each_kernel_add(
    config: &[u8],
    mut visit: impl FnMut(&KernelAddEntry),
) -> Result<KernelAddReport, Error> {
    let document = plist::Document::parse(config)?;
    let root = document.root().as_dict().ok_or(Error::MissingRootDict)?;
    let Some(kernel) = root.get("Kernel").and_then(|node| node.as_dict()) else {
        return Ok(KernelAddReport::default());
    };
    let Some(add_node) = kernel.get("Add") else {
        return Ok(KernelAddReport::default());
    };
    let array = add_node.as_array().ok_or(Error::InvalidConfigShape)?;

    let mut report = KernelAddReport {
        present: true,
        total: 0,
    };
    for item in array.iter() {
        let dict = item?.as_dict().ok_or(Error::InvalidEntry)?;
        let mut entry = KernelAddEntry {
            bundle_path: FixedStr::default(),
            plist_path: None,
            executable_path: None,
            arch: None,
            enabled: true,
        };
        if let Some(node) = dict.get("Enabled") {
            entry.enabled = node.as_bool().ok_or(Error::InvalidEntry)?;
        }
        let Some(bundle) = dict.get("BundlePath") else {
            return Err(Error::InvalidEntry);
        };
        let mut buffer = [0u8; MAX_KEXT_PATH_LEN];
        let len = bundle
            .decode_str(&mut buffer)?
            .filter(|&len| len != 0)
            .ok_or(Error::InvalidEntry)?;
        let bundle_str = core::str::from_utf8(&buffer[..len]).map_err(|_| Error::InvalidEntry)?;
        entry.bundle_path =
            FixedStr::from_str(bundle_str).ok_or(Error::InvalidEntry)?;

        entry.plist_path = optional_path(&dict, "PlistPath")?;
        entry.executable_path = optional_path(&dict, "ExecutablePath")?;
        if let Some(node) = dict.get("Arch") {
            let mut arch = FixedStr::<16>::default();
            let len = node.decode_str(&mut arch.bytes)?.unwrap_or(0);
            if len != 0 {
                arch.len = len as u16;
                entry.arch = Some(arch);
            }
        }

        report.total += 1;
        visit(&entry);
    }
    Ok(report)
}

fn optional_path(
    dict: &plist::Dict<'_>,
    key: &str,
) -> Result<Option<FixedStr<MAX_KEXT_PATH_LEN>>, Error> {
    let Some(node) = dict.get(key) else {
        return Ok(None);
    };
    let mut buffer = [0u8; MAX_KEXT_PATH_LEN];
    let len = node.decode_str(&mut buffer)?.unwrap_or(0);
    if len == 0 {
        return Ok(None);
    }
    let value = core::str::from_utf8(&buffer[..len]).map_err(|_| Error::InvalidEntry)?;
    Ok(Some(FixedStr::from_str(value).ok_or(Error::InvalidEntry)?))
}

/// Whether a config `Arch` value matches this x86_64 loader.
pub fn arch_matches(arch: Option<&str>) -> bool {
    match arch {
        None => true,
        Some("") | Some("Any") | Some("x86_64") | Some("x86_64h") => true,
        _ => false,
    }
}

/// The loader's feature-derived default command line.
///
/// `ramdisk` adds the RAM-disk root arguments just like the old compile-time
/// `CMDLINE` did; callers that have an embedded root image pass `true`.
pub fn default_boot_args(ramdisk: bool, out: &mut [u8]) -> Result<usize, Error> {
    let mut writer = LineWriter::new(out);

    for token in [
        "-v",
        "keepsyms=1",
        "serial=3",
        "startup_debug=1",
        "pear_gop_console=1",
        "pear_ps2_keyboard=1",
    ] {
        writer.push(token)?;
    }

    // Keep the historical feature precedence: only the first matching branch
    // contributes its extra knobs, exactly as the old `if cfg!` chain did.
    if cfg!(feature = "q35-apic-link-test") {
        writer.push("pear_fixed_sci=1")?;
        writer.push("pear_aml_runtime=1")?;
        writer.push("pear_q35_apic_link_test=1")?;
        writer.push("pear_q35_link_inject=1")?;
    } else if cfg!(feature = "aml-link-test") {
        writer.push("pear_fixed_sci=1")?;
        writer.push("pear_aml_runtime=1")?;
        writer.push("pear_aml_link_test=1")?;
    } else if cfg!(feature = "acpi-ec") {
        writer.push("pear_fixed_sci=1")?;
        writer.push("pear_aml_runtime=1")?;
        writer.push("pear_acpi_ec=1")?;
    } else if cfg!(feature = "aml-runtime") {
        writer.push("pear_fixed_sci=1")?;
        writer.push("pear_aml_runtime=1")?;
    } else if cfg!(feature = "fixed-sci") {
        writer.push("pear_fixed_sci=1")?;
    }

    // This independent test flag may be combined with any of the platform
    // feature sets above, so do not put it in their mutually exclusive chain.
    if cfg!(feature = "virtio-recovery-test") {
        writer.push("pear_virtio_test_recovery=1")?;
    }

    if ramdisk {
        writer.push("pear_root_ext4=1")?;
        writer.push("rd=md0")?;
    }
    Ok(writer.len)
}

/// Merge user boot arguments over the loader defaults.
///
/// Rules, chosen to behave like OpenCore's raw `boot-args` string while never
/// losing the pearBoot console/serial requirements:
/// - the defaults are emitted first;
/// - a user `key=value` replaces a default token with the same key (so
///   `serial=0` or `rd=disk0s2` overrides the built-in value);
/// - the last user occurrence of a key wins;
/// - duplicate flags/tokens are emitted once;
/// - if the result would exceed the XNU command-line limit, the operation
///   fails instead of silently truncating.
pub fn compose_boot_args(defaults: &str, user: &str, out: &mut [u8]) -> Result<usize, Error> {
    let mut writer = LineWriter::new(out);
    let mut rest = defaults;
    while let Some((token, next)) = next_token(rest) {
        rest = next;
        if user_overrides(user, token) {
            continue;
        }
        if !contains_token(writer.as_str(), token) {
            writer.push(token)?;
        }
    }

    let mut rest = user;
    while let Some((token, next)) = next_token(rest) {
        if user_superseded_after(next, token) {
            rest = next;
            continue;
        }
        rest = next;
        if !contains_token(writer.as_str(), token) {
            writer.push(token)?;
        }
    }
    Ok(writer.len)
}

struct LineWriter<'a> {
    out: &'a mut [u8],
    len: usize,
}

impl<'a> LineWriter<'a> {
    fn new(out: &'a mut [u8]) -> Self {
        Self { out, len: 0 }
    }

    fn as_str(&self) -> &str {
        core::str::from_utf8(&self.out[..self.len]).unwrap_or("")
    }

    fn push(&mut self, token: &str) -> Result<(), Error> {
        let extra = token.len() + usize::from(self.len != 0);
        if self.len + extra > self.out.len() {
            return Err(Error::OutputTooSmall);
        }
        if self.len != 0 {
            self.out[self.len] = b' ';
            self.len += 1;
        }
        self.out[self.len..self.len + token.len()].copy_from_slice(token.as_bytes());
        self.len += token.len();
        Ok(())
    }
}

fn next_token(s: &str) -> Option<(&str, &str)> {
    let bytes = s.as_bytes();
    let mut start = 0usize;
    while start < bytes.len() && bytes[start].is_ascii_whitespace() {
        start += 1;
    }
    if start >= bytes.len() {
        return None;
    }
    let mut end = start;
    while end < bytes.len() && !bytes[end].is_ascii_whitespace() {
        end += 1;
    }
    Some((&s[start..end], &s[end..]))
}

fn token_key(token: &str) -> &str {
    match token.find('=') {
        Some(index) => &token[..index],
        None => token,
    }
}

fn user_overrides(user: &str, default_token: &str) -> bool {
    let default_key = token_key(default_token);
    let mut rest = user;
    while let Some((token, next)) = next_token(rest) {
        rest = next;
        if token_key(token) == default_key {
            return true;
        }
    }
    false
}

fn user_superseded_after(rest: &str, token: &str) -> bool {
    let key = token_key(token);
    let mut rest = rest;
    while let Some((later, next)) = next_token(rest) {
        rest = next;
        if token_key(later) == key {
            return true;
        }
    }
    false
}

fn contains_token(line: &str, token: &str) -> bool {
    let mut rest = line;
    while let Some((candidate, next)) = next_token(rest) {
        rest = next;
        if candidate == token {
            return true;
        }
    }
    false
}

#[cfg(all(test, feature = "intx-routes", feature = "virtio-recovery-test"))]
#[test]
fn virtio_recovery_argument_composes_with_interrupt_routing_features() {
    let mut out = [0u8; 512];
    let len = default_boot_args(false, &mut out).expect("feature boot args");
    let args = core::str::from_utf8(&out[..len]).expect("UTF-8 boot args");
    assert!(
        contains_token(args, "pear_virtio_test_recovery=1"),
        "VirtIO recovery argument was omitted when combined with intx-routes"
    );
}
