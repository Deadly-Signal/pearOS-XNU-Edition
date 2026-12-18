// SPDX-License-Identifier: MIT

//! Small safe-ish wrappers around the UEFI file and variable protocols.
//!
//! pearBoot keeps the embedded kernel/kexts as its fallback, then uses these
//! helpers before `ExitBootServices` to read an OpenCore-style config.plist,
//! enumerate and read ESP kext bundles, and read/update the Apple
//! `boot-args` NVRAM variable.

use core::ffi::c_void;

use r_efi::efi;
use r_efi::protocols::{file, loaded_image, simple_file_system};

pub const APPLE_BOOT_GUID: efi::Guid = efi::Guid::from_fields(
    0x7C43_6110,
    0xAB2A,
    0x4BBB,
    0xA8,
    0x80,
    &[0xFE, 0x41, 0x99, 0x5C, 0x9F, 0x82],
);

const FILE_INFO_HEADER: usize = core::mem::offset_of!(file::Info<0>, file_name);
const FILE_ATTRIBUTE_OFFSET: usize = core::mem::offset_of!(file::Info<0>, attribute);
const MAX_PATH_CHARS: usize = 320;

pub struct PoolBuffer {
    ptr: *mut u8,
    len: usize,
}

impl PoolBuffer {
    pub fn as_slice(&self) -> &[u8] {
        if self.len == 0 {
            &[]
        } else {
            // SAFETY: `ptr` is a live UEFI pool allocation of at least `len`
            // bytes; callers only use the slice before `free`.
            unsafe { core::slice::from_raw_parts(self.ptr, self.len) }
        }
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn free(self, bs: &mut efi::BootServices) {
        if !self.ptr.is_null() {
            // The pointer came from AllocatePool on this boot-services table
            // and is not used again after this call.
            (bs.free_pool)(self.ptr as *mut c_void);
        }
    }
}

pub fn locate_root(
    bs: &mut efi::BootServices,
    image: efi::Handle,
) -> Option<*mut file::Protocol> {
    // Prefer the volume this loader image was loaded from. On OVMF that is the
    // ESP; when firmware does not expose LoadedImage, fall back to the first
    // SimpleFileSystem handle.
    let mut loaded_guid = loaded_image::PROTOCOL_GUID;
    let mut loaded = core::ptr::null_mut();
    // SAFETY: `image` is our own valid image handle and the output is local.
    let status = (bs.handle_protocol)(image, &mut loaded_guid, &mut loaded);
    if !status.is_error() && !loaded.is_null() {
        // SAFETY: HandleProtocol returned EFI_LOADED_IMAGE_PROTOCOL.
        let device = unsafe { (*(loaded as *const loaded_image::Protocol)).device_handle };
        if let Some(root) = open_volume_on_handle(bs, device) {
            return Some(root);
        }
    }

    let mut fs_guid = simple_file_system::PROTOCOL_GUID;
    let mut handles: *mut efi::Handle = core::ptr::null_mut();
    let mut count = 0usize;
    // SAFETY: LocateHandleBuffer allocates `handles` with AllocatePool.
    let status = (bs.locate_handle_buffer)(
        efi::BY_PROTOCOL,
        &mut fs_guid,
        core::ptr::null_mut(),
        &mut count,
        &mut handles,
    );
    if status.is_error() || handles.is_null() {
        return None;
    }
    let mut result = None;
    for index in 0..count {
        // SAFETY: firmware returned `count` handles in `handles`.
        let handle = unsafe { *handles.add(index) };
        if let Some(root) = open_volume_on_handle(bs, handle) {
            result = Some(root);
            break;
        }
    }
    // `handles` was allocated by LocateHandleBuffer.
    (bs.free_pool)(handles as *mut c_void);
    result
}

fn open_volume_on_handle(
    bs: &mut efi::BootServices,
    handle: efi::Handle,
) -> Option<*mut file::Protocol> {
    let mut fs_guid = simple_file_system::PROTOCOL_GUID;
    let mut interface = core::ptr::null_mut();
    // SAFETY: `handle` is a valid firmware handle; `interface` is an output.
    let status = (bs.handle_protocol)(handle, &mut fs_guid, &mut interface);
    if status.is_error() || interface.is_null() {
        return None;
    }
    let protocol = interface as *mut simple_file_system::Protocol;
    let mut root = core::ptr::null_mut();
    // SAFETY: the protocol pointer came from HandleProtocol.
    let status = unsafe { ((*protocol).open_volume)(protocol, &mut root) };
    if status.is_error() || root.is_null() {
        None
    } else {
        Some(root)
    }
}

pub fn close_root(_bs: &mut efi::BootServices, root: *mut file::Protocol) {
    if !root.is_null() {
        // SAFETY: `root` is a File protocol handle opened by open_volume.
        unsafe {
            let _ = ((*root).close)(root);
        }
    }
}

fn path_to_utf16(path: &str, out: &mut [u16; MAX_PATH_CHARS]) -> Option<usize> {
    if path.is_empty() {
        return None;
    }
    let mut len = 0usize;
    // Normalize to a leading backslash so callers can use either slash.
    if !path.starts_with('\\') && !path.starts_with('/') {
        if len + 1 >= out.len() {
            return None;
        }
        out[len] = b'\\' as u16;
        len += 1;
    }
    for byte in path.bytes() {
        if len + 1 >= out.len() {
            return None;
        }
        let byte = if byte == b'/' { b'\\' } else { byte };
        if byte == 0 {
            return None;
        }
        out[len] = byte as u16;
        len += 1;
    }
    out[len] = 0;
    len += 1;
    Some(len)
}

fn open(
    bs: &mut efi::BootServices,
    root: *mut file::Protocol,
    path: &str,
) -> Option<*mut file::Protocol> {
    let _ = bs;
    if root.is_null() {
        return None;
    }
    let mut utf16 = [0u16; MAX_PATH_CHARS];
    path_to_utf16(path, &mut utf16)?;
    let mut opened = core::ptr::null_mut();
    // SAFETY: root is a live File protocol handle and utf16 is NUL-terminated.
    let status = unsafe {
        ((*root).open)(
            root,
            &mut opened,
            utf16.as_mut_ptr(),
            file::MODE_READ,
            0,
        )
    };
    if status.is_error() || opened.is_null() {
        None
    } else {
        Some(opened)
    }
}

fn close(bs: &mut efi::BootServices, file: *mut file::Protocol) {
    let _ = bs;
    if !file.is_null() {
        // SAFETY: file was opened by `open`.
        unsafe {
            let _ = ((*file).close)(file);
        }
    }
}

fn file_info(
    bs: &mut efi::BootServices,
    file: *mut file::Protocol,
) -> Result<(u64, u64), efi::Status> {
    let _ = bs;
    let mut info = [0u64; 128];
    let mut info_size = info.len() * core::mem::size_of::<u64>();
    let mut guid = file::INFO_ID;
    // SAFETY: `file` is live and `info` is aligned and large enough for any
    // normal EFI_FILE_INFO record.
    let status = unsafe {
        ((*file).get_info)(
            file,
            &mut guid,
            &mut info_size,
            info.as_mut_ptr() as *mut c_void,
        )
    };
    if status.is_error() {
        return Err(status);
    }
    let bytes = unsafe { core::slice::from_raw_parts(info.as_ptr() as *const u8, info_size) };
    if bytes.len() < FILE_INFO_HEADER {
        return Err(efi::Status::LOAD_ERROR);
    }
    let record_size = read_le_u64(bytes, 0) as usize;
    if record_size < FILE_INFO_HEADER || record_size > bytes.len() {
        return Err(efi::Status::LOAD_ERROR);
    }
    let file_size = read_le_u64(bytes, 8);
    let attribute = read_le_u64(bytes, FILE_ATTRIBUTE_OFFSET);
    Ok((file_size, attribute))
}

pub fn read_file(
    bs: &mut efi::BootServices,
    root: *mut file::Protocol,
    path: &str,
    max_size: usize,
) -> Result<Option<PoolBuffer>, efi::Status> {
    let Some(file) = open(bs, root, path) else {
        return Ok(None);
    };
    let (file_size, attribute) = match file_info(bs, file) {
        Ok(info) => info,
        Err(error) => {
            close(bs, file);
            return Err(error);
        }
    };
    if attribute & file::DIRECTORY != 0 || file_size > max_size as u64 {
        close(bs, file);
        return Err(efi::Status::LOAD_ERROR);
    }
    let alloc_size = (file_size as usize).max(1);
    let mut ptr = core::ptr::null_mut();
    // SAFETY: BootServices::allocate_pool returns a buffer of alloc_size bytes.
    let status = (bs.allocate_pool)(
        efi::LOADER_DATA,
        alloc_size,
        &mut ptr,
    );
    if status.is_error() || ptr.is_null() {
        close(bs, file);
        return Err(if status.is_error() {
            status
        } else {
            efi::Status::OUT_OF_RESOURCES
        });
    }
    let ptr = ptr as *mut u8;
    let wanted = file_size as usize;
    let mut got = 0usize;
    while got < wanted {
        let mut chunk = wanted - got;
        // SAFETY: destination is inside the pool allocation.
        let status = unsafe {
            ((*file).read)(file, &mut chunk, ptr.add(got) as *mut c_void)
        };
        if status.is_error() {
            // Allocation came from AllocatePool.
            (bs.free_pool)(ptr as *mut c_void);
            close(bs, file);
            return Err(status);
        }
        if chunk == 0 {
            break;
        }
        got += chunk;
    }
    close(bs, file);
    if got != wanted {
        // Allocation came from AllocatePool.
        (bs.free_pool)(ptr as *mut c_void);
        return Err(efi::Status::LOAD_ERROR);
    }
    Ok(Some(PoolBuffer { ptr, len: got }))
}

/// Enumerate a directory. Returns `Ok(None)` if the directory does not exist;
/// otherwise the number of entries visited.
pub fn list_dir(
    bs: &mut efi::BootServices,
    root: *mut file::Protocol,
    dir_path: &str,
    mut visit: impl FnMut(&str, bool),
) -> Result<Option<usize>, efi::Status> {
    let Some(dir) = open(bs, root, dir_path) else {
        return Ok(None);
    };
    let mut count = 0usize;
    let mut buffer = [0u64; 512]; // 4096 bytes, 8-byte aligned.
    let capacity = buffer.len() * core::mem::size_of::<u64>();
    loop {
        let mut size = capacity;
        // SAFETY: buffer is writable for `size` bytes and dir is live.
        let status = unsafe {
            ((*dir).read)(dir, &mut size, buffer.as_mut_ptr() as *mut c_void)
        };
        if status.is_error() {
            close(bs, dir);
            return Err(status);
        }
        if size == 0 || size > capacity {
            break;
        }
        let bytes = unsafe { core::slice::from_raw_parts(buffer.as_ptr() as *const u8, size) };
        let mut offset = 0usize;
        while offset + FILE_INFO_HEADER <= bytes.len() {
            let record = &bytes[offset..];
            let record_size = read_le_u64(record, 0) as usize;
            if record_size < FILE_INFO_HEADER || offset + record_size > bytes.len() {
                close(bs, dir);
                return Err(efi::Status::LOAD_ERROR);
            }
            let attribute = read_le_u64(record, FILE_ATTRIBUTE_OFFSET);
            let is_dir = attribute & file::DIRECTORY != 0;
            let mut name_buf = [0u8; 256];
            let mut name_len = 0usize;
            let mut pos = FILE_INFO_HEADER;
            while pos + 1 < record_size {
                let unit = u16::from_le_bytes([record[pos], record[pos + 1]]);
                pos += 2;
                if unit == 0 {
                    break;
                }
                let Some(ch) = char::from_u32(unit as u32) else {
                    continue;
                };
                let mut encoded = [0u8; 4];
                let encoded = ch.encode_utf8(&mut encoded).as_bytes();
                if name_len + encoded.len() > name_buf.len() {
                    break;
                }
                name_buf[name_len..name_len + encoded.len()].copy_from_slice(encoded);
                name_len += encoded.len();
            }
            if let Ok(name) = core::str::from_utf8(&name_buf[..name_len]) {
                if !name.is_empty() && name != "." && name != ".." {
                    visit(name, is_dir);
                    count += 1;
                }
            }
            offset += record_size;
        }
    }
    close(bs, dir);
    Ok(Some(count))
}

fn read_le_u64(bytes: &[u8], offset: usize) -> u64 {
    if offset + 8 > bytes.len() {
        return 0;
    }
    let mut value = [0u8; 8];
    value.copy_from_slice(&bytes[offset..offset + 8]);
    u64::from_le_bytes(value)
}

fn boot_args_name() -> [u16; 10] {
    let mut name = [0u16; 10];
    let text = b"boot-args";
    for (index, byte) in text.iter().enumerate() {
        name[index] = *byte as u16;
    }
    name
}

/// Read the Apple `boot-args` NVRAM variable into `out`.
pub fn read_boot_args_nvram(
    rt: &efi::RuntimeServices,
    out: &mut [u8],
) -> Option<usize> {
    let mut name = boot_args_name();
    let mut guid = APPLE_BOOT_GUID;
    let mut size = 0usize;
    // SAFETY: `rt` is the live runtime-services table; name/guid are valid and
    // the first call asks only for the required size.
    let status = (rt.get_variable)(
        name.as_mut_ptr(),
        &mut guid,
        core::ptr::null_mut(),
        &mut size,
        core::ptr::null_mut(),
    );
    if status.is_error() || size == 0 {
        return if status.is_error() { None } else { Some(0) };
    }
    if size > out.len() {
        return None;
    }
    // SAFETY: `out` has `size` writable bytes.
    let status = (rt.get_variable)(
        name.as_mut_ptr(),
        &mut guid,
        core::ptr::null_mut(),
        &mut size,
        out.as_mut_ptr() as *mut c_void,
    );
    if status.is_error() || size > out.len() {
        return None;
    }
    let mut len = size;
    while len != 0 && out[len - 1] == 0 {
        len -= 1;
    }
    Some(len)
}

/// Apply OpenCore-style NVRAM Add/Delete semantics for `boot-args`.
pub fn write_boot_args_nvram(
    rt: &efi::RuntimeServices,
    value: Option<&[u8]>,
    delete: bool,
) -> Result<(), efi::Status> {
    let mut name = boot_args_name();
    let mut guid = APPLE_BOOT_GUID;
    let mut dummy = 0u8;
    if let Some(value) = value {
        // SAFETY: value remains valid for the duration of the firmware call.
        let status = (rt.set_variable)(
            name.as_mut_ptr(),
            &mut guid,
            efi::VARIABLE_NON_VOLATILE
                | efi::VARIABLE_BOOTSERVICE_ACCESS
                | efi::VARIABLE_RUNTIME_ACCESS,
            value.len(),
            value.as_ptr() as *mut c_void,
        );
        if status.is_error() {
            return Err(status);
        }
        return Ok(());
    }
    if delete {
        // SAFETY: setting a zero-length data buffer deletes the variable.
        let status = (rt.set_variable)(
            name.as_mut_ptr(),
            &mut guid,
            efi::VARIABLE_NON_VOLATILE
                | efi::VARIABLE_BOOTSERVICE_ACCESS
                | efi::VARIABLE_RUNTIME_ACCESS,
            0,
            &mut dummy as *mut u8 as *mut c_void,
        );
        if status.is_error() {
            return Err(status);
        }
    }
    Ok(())
}
