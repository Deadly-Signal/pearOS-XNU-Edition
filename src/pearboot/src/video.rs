// SPDX-License-Identifier: MIT

//! Validated UEFI framebuffer information shared by the boot arguments and
//! pearOS-specific device-tree property.

/// Framebuffer formats as reported by UEFI Graphics Output Protocol.
pub const PIXEL_BGRX8: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Framebuffer {
    pub base: u64,
    pub size: u64,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub pixel_format: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    MissingStorage,
    InvalidDimensions,
    UnsupportedPixelFormat,
    InvalidRange,
    BootArgsRange,
}

impl Framebuffer {
    /// Validate fields before trusting UEFI firmware data or passing it to XNU.
    pub fn validate(self) -> Result<Self, Error> {
        if self.base == 0 || self.size == 0 {
            return Err(Error::MissingStorage);
        }
        if self.width == 0 || self.height == 0 || self.stride < self.width {
            return Err(Error::InvalidDimensions);
        }
        // XNU's legacy VideoV1 has no channel-order field. Its x86 console
        // expects little-endian packed pixels (blue, green, red, reserved).
        if self.pixel_format != PIXEL_BGRX8 {
            return Err(Error::UnsupportedPixelFormat);
        }
        let row_bytes = (self.stride as u64)
            .checked_mul(4)
            .ok_or(Error::InvalidRange)?;
        let required = row_bytes
            .checked_mul(self.height as u64)
            .ok_or(Error::InvalidRange)?;
        self.base.checked_add(self.size).ok_or(Error::InvalidRange)?;
        if self.size < required {
            return Err(Error::InvalidRange);
        }
        // boot_args v2 carries VideoV1 with a 32-bit physical base address.
        if self.base > u32::MAX as u64 || row_bytes > u32::MAX as u64 {
            return Err(Error::BootArgsRange);
        }
        Ok(self)
    }

    pub fn row_bytes(self) -> u32 {
        self.stride * 4
    }

    /// Stable little-endian pearOS device-tree payload:
    /// `{ base:u64, size:u64, width:u32, height:u32, stride:u32, format:u32 }`.
    pub fn to_device_tree_bytes(self) -> [u8; 32] {
        let mut out = [0u8; 32];
        out[0..8].copy_from_slice(&self.base.to_le_bytes());
        out[8..16].copy_from_slice(&self.size.to_le_bytes());
        out[16..20].copy_from_slice(&self.width.to_le_bytes());
        out[20..24].copy_from_slice(&self.height.to_le_bytes());
        out[24..28].copy_from_slice(&self.stride.to_le_bytes());
        out[28..32].copy_from_slice(&self.pixel_format.to_le_bytes());
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Framebuffer {
        Framebuffer {
            base: 0xe000_0000,
            size: 16 * 1024 * 1024,
            width: 1024,
            height: 768,
            stride: 1024,
            pixel_format: PIXEL_BGRX8,
        }
    }

    #[test]
    fn validates_and_encodes_framebuffer() {
        let fb = sample().validate().unwrap();
        assert_eq!(fb.row_bytes(), 4096);
        let bytes = fb.to_device_tree_bytes();
        assert_eq!(u64::from_le_bytes(bytes[0..8].try_into().unwrap()), fb.base);
        assert_eq!(u32::from_le_bytes(bytes[28..32].try_into().unwrap()), PIXEL_BGRX8);
    }

    #[test]
    fn rejects_invalid_or_unrepresentable_modes() {
        assert_eq!(
            Framebuffer { width: 0, ..sample() }.validate(),
            Err(Error::InvalidDimensions)
        );
        assert_eq!(
            Framebuffer { stride: 512, ..sample() }.validate(),
            Err(Error::InvalidDimensions)
        );
        assert_eq!(
            Framebuffer { pixel_format: 3, ..sample() }.validate(),
            Err(Error::UnsupportedPixelFormat)
        );
        assert_eq!(
            Framebuffer { size: 1, ..sample() }.validate(),
            Err(Error::InvalidRange)
        );
        assert_eq!(
            Framebuffer { base: 0x1_0000_0000, ..sample() }.validate(),
            Err(Error::BootArgsRange)
        );
    }
}
