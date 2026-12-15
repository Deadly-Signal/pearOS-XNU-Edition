// SPDX-License-Identifier: MIT
//! Shared IRQ resource decoder for loader and kernel link verification.
/// Decode the IRQ resource at SourceIndex in an interrupt link's _CRS.
/// Reject multi-IRQ selections and unknown electrical semantics.
pub fn link_irq(data: &[u8], index: usize) -> Option<(u32, u8)> {
    let mut pos = 0;
    let mut ordinal = 0;
    let mut selected = None;
    while pos < data.len() {
        let tag = data[pos];
        let (header, len) = if tag & 0x80 != 0 {
            let size = data.get(pos+1..pos+3)?;
            (3, u16::from_le_bytes([size[0], size[1]]) as usize)
        } else { (1, (tag & 7) as usize) };
        let end = pos.checked_add(header + len)?;
        let item = data.get(pos+header..end)?;
        if tag == 0x79 {
            return if len == 1 && end == data.len() &&
                (item[0] == 0 || data.iter().fold(0u8, |a, b| a.wrapping_add(*b)) == 0) {
                selected
            } else { None };
        }
        if ordinal == index {
            selected = match tag {
                0x23 if len == 3 => {
                    let mask = u16::from_le_bytes([item[0], item[1]]);
                    let f = item[2];
                    if mask.count_ones() != 1 { return None; }
                    Some((mask.trailing_zeros(), u8::from(f & 1 == 0) |
                        (u8::from(f & 8 != 0) << 1) | (u8::from(f & 16 != 0) << 2)))
                }
                0x89 if len >= 6 && item[1] == 1 && item[0] & 1 != 0 => {
                    let f = item[0];
                    Some((u32::from_le_bytes(item[2..6].try_into().ok()?),
                        u8::from(f & 2 == 0) | (u8::from(f & 4 != 0) << 1) |
                        (u8::from(f & 8 != 0) << 2)))
                }
                _ => return None,
            };
        }
        ordinal += 1;
        pos = end;
    }
    None
}
