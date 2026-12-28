//! Runtime `GhosttyCell` packed bit layout parsed from `ghostty_type_json()`.

use std::ffi::CStr;
use std::sync::OnceLock;

use ghostty_vt_sys as sys;

use crate::render::{CellWidth, cell_width_from};
use crate::terminal::Rgb;

/// One packed bitfield within a 64-bit `GhosttyCell`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct BitField {
    shift: u32,
    mask: u64,
}

impl BitField {
    fn new(lsb: u64, width: u64) -> Option<Self> {
        if width == 0 || width > 64 || lsb.saturating_add(width) > 64 {
            return None;
        }
        let mask = if width == 64 { u64::MAX } else { (1u64 << width).saturating_sub(1) };
        Some(Self { shift: u32::try_from(lsb).ok()?, mask })
    }

    #[inline(always)]
    fn extract(self, raw: u64) -> u64 {
        (raw >> self.shift) & self.mask
    }

    #[inline(always)]
    fn extract_u8(self, raw: u64) -> u8 {
        self.extract(raw).to_le_bytes()[0]
    }

    #[inline(always)]
    fn extract_u16(self, raw: u64) -> u16 {
        let bytes = self.extract(raw).to_le_bytes();
        u16::from_le_bytes([bytes[0], bytes[1]])
    }

    #[inline(always)]
    fn extract_u32(self, raw: u64) -> u32 {
        let bytes = self.extract(raw).to_le_bytes();
        u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
    }
}

/// Authoritative bit layout of `GhosttyCell` (`u64`) parsed once from
/// `ghostty_type_json()`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CellBitLayout {
    content_tag: BitField,
    codepoint: BitField,
    grapheme_codepoint: BitField,
    bg_palette_index: BitField,
    bg_rgb_r: BitField,
    bg_rgb_g: BitField,
    bg_rgb_b: BitField,
    style_id: BitField,
    wide: BitField,
    zero_is_blank: bool,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct DecodedCell {
    pub(crate) tag: sys::GhosttyCellContentTag,
    pub(crate) wide: CellWidth,
    pub(crate) style_id: sys::GhosttyStyleId,
    pub(crate) codepoint: u32,
    pub(crate) bg_palette: u8,
    pub(crate) bg_rgb: Rgb,
}

static CELL_LAYOUT: OnceLock<Option<CellBitLayout>> = OnceLock::new();

impl CellBitLayout {
    /// Parses the `GhosttyCell` layout from `ghostty_type_json()` once per process.
    pub(crate) fn get() -> Option<&'static Self> {
        CELL_LAYOUT.get_or_init(parse_runtime_layout).as_ref()
    }

    #[inline(always)]
    pub(crate) fn is_blank_zero(&self, raw: sys::GhosttyCell) -> bool {
        self.zero_is_blank && raw == 0
    }

    #[inline(always)]
    pub(crate) fn decode(&self, raw: sys::GhosttyCell) -> DecodedCell {
        let tag = sys::GhosttyCellContentTag::try_from(self.content_tag.extract(raw))
            .unwrap_or(sys::GHOSTTY_CELL_CONTENT_CODEPOINT);
        let wide_raw = sys::GhosttyCellWide::try_from(self.wide.extract(raw))
            .unwrap_or(sys::GHOSTTY_CELL_WIDE_NARROW);
        let style_id = self.style_id.extract_u16(raw);
        let codepoint = if tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT {
            self.codepoint.extract_u32(raw)
        } else if tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME {
            self.grapheme_codepoint.extract_u32(raw)
        } else {
            0
        };
        let bg_palette = if tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE {
            self.bg_palette_index.extract_u8(raw)
        } else {
            0
        };
        let bg_rgb = if tag == sys::GHOSTTY_CELL_CONTENT_BG_COLOR_RGB {
            Rgb {
                r: self.bg_rgb_r.extract_u8(raw),
                g: self.bg_rgb_g.extract_u8(raw),
                b: self.bg_rgb_b.extract_u8(raw),
            }
        } else {
            Rgb::default()
        };
        DecodedCell {
            tag,
            wide: cell_width_from(wide_raw),
            style_id,
            codepoint,
            bg_palette,
            bg_rgb,
        }
    }
}

fn parse_runtime_layout() -> Option<CellBitLayout> {
    let ptr = unsafe { sys::ghostty_type_json() };
    if ptr.is_null() {
        return None;
    }
    let json = unsafe { CStr::from_ptr(ptr) }.to_str().ok()?;
    parse_cell_layout_json(json)
}

pub(crate) fn parse_cell_layout_json(json: &str) -> Option<CellBitLayout> {
    let types = json_object_field(json, "types")?;
    let cell = json_object_field(types, "GhosttyCell")?;
    if json_string_field(cell, "underlying")? != "u64" {
        return None;
    }
    let bits = json_object_field(cell, "bits")?;
    let content_tag = parse_bitfield(json_object_field(bits, "content_tag")?, 0)?;
    let style_id = parse_bitfield(json_object_field(bits, "style_id")?, 0)?;
    let wide = parse_bitfield(json_object_field(bits, "wide")?, 0)?;

    let content = json_object_field(bits, "content")?;
    let content_lsb = json_u64_field(content, "lsb")?;
    let arms = json_object_field(content, "arms")?;

    let cp_arm = json_object_field(arms, "CODEPOINT")?;
    let cp_bits = json_object_field(cp_arm, "bits")?;
    let codepoint = parse_bitfield(json_object_field(cp_bits, "codepoint")?, content_lsb)?;

    let gr_arm = json_object_field(arms, "CODEPOINT_GRAPHEME")?;
    let gr_bits = json_object_field(gr_arm, "bits")?;
    let grapheme_codepoint = parse_bitfield(json_object_field(gr_bits, "codepoint")?, content_lsb)?;

    let pal_arm = json_object_field(arms, "BG_COLOR_PALETTE")?;
    let pal_bits = json_object_field(pal_arm, "bits")?;
    let bg_palette_index = parse_bitfield(json_object_field(pal_bits, "index")?, content_lsb)?;

    let rgb_arm = json_object_field(arms, "BG_COLOR_RGB")?;
    let rgb_bits = json_object_field(rgb_arm, "bits")?;
    let bg_rgb_r = parse_bitfield(json_object_field(rgb_bits, "r")?, content_lsb)?;
    let bg_rgb_g = parse_bitfield(json_object_field(rgb_bits, "g")?, content_lsb)?;
    let bg_rgb_b = parse_bitfield(json_object_field(rgb_bits, "b")?, content_lsb)?;

    let mut layout = CellBitLayout {
        content_tag,
        codepoint,
        grapheme_codepoint,
        bg_palette_index,
        bg_rgb_r,
        bg_rgb_g,
        bg_rgb_b,
        style_id,
        wide,
        zero_is_blank: false,
    };
    let zero = layout.decode(0);
    layout.zero_is_blank = zero.tag == sys::GHOSTTY_CELL_CONTENT_CODEPOINT
        && zero.codepoint == 0
        && zero.style_id == 0
        && zero.wide == CellWidth::Narrow;
    Some(layout)
}

fn parse_bitfield(obj: &str, base_lsb: u64) -> Option<BitField> {
    let lsb = base_lsb.checked_add(json_u64_field(obj, "lsb")?)?;
    let width = json_u64_field(obj, "width")?;
    BitField::new(lsb, width)
}

// ---------------------------------------------------------------------------
// Minimal dependency-free JSON object field extractor for `ghostty_type_json()`.
// ---------------------------------------------------------------------------

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            i = i.saturating_add(1);
        } else {
            break;
        }
    }
    i
}

fn parse_json_string(src: &str, start: usize) -> Option<(&str, usize)> {
    let bytes = src.as_bytes();
    if bytes.get(start) != Some(&b'"') {
        return None;
    }
    let body_start = start.checked_add(1)?;
    let mut i = body_start;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i = i.checked_add(2)?;
            continue;
        }
        if b == b'"' {
            return Some((src.get(body_start..i)?, i.checked_add(1)?));
        }
        i = i.checked_add(1)?;
    }
    None
}

fn skip_json_value(src: &str, start: usize) -> Option<usize> {
    let bytes = src.as_bytes();
    let i = skip_ws(bytes, start);
    let &first = bytes.get(i)?;
    match first {
        b'"' => parse_json_string(src, i).map(|(_, end)| end),
        b'{' | b'[' => {
            let mut depth = 0usize;
            let mut at = i;
            while let Some(&b) = bytes.get(at) {
                match b {
                    b'"' => {
                        at = parse_json_string(src, at)?.1;
                        continue;
                    }
                    b'{' | b'[' => depth = depth.checked_add(1)?,
                    b'}' | b']' => {
                        depth = depth.checked_sub(1)?;
                        if depth == 0 {
                            return at.checked_add(1);
                        }
                    }
                    _ => {}
                }
                at = at.checked_add(1)?;
            }
            None
        }
        _ => {
            let mut at = i;
            while let Some(&b) = bytes.get(at) {
                if matches!(b, b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                    break;
                }
                at = at.saturating_add(1);
            }
            (at > i).then_some(at)
        }
    }
}

fn json_raw_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let bytes = obj.as_bytes();
    let mut i = skip_ws(bytes, 0);
    if bytes.get(i) != Some(&b'{') {
        return None;
    }
    i = i.checked_add(1)?;
    loop {
        i = skip_ws(bytes, i);
        if bytes.get(i) == Some(&b'}') {
            return None;
        }
        let (field_name, after_key) = parse_json_string(obj, i)?;
        i = skip_ws(bytes, after_key);
        if bytes.get(i) != Some(&b':') {
            return None;
        }
        let val_start = skip_ws(bytes, i.checked_add(1)?);
        let val_end = skip_json_value(obj, val_start)?;
        if field_name == key {
            return obj.get(val_start..val_end);
        }
        i = skip_ws(bytes, val_end);
        match bytes.get(i) {
            Some(&b',') => i = i.checked_add(1)?,
            Some(&b'}') => return None,
            _ => return None,
        }
    }
}

fn json_object_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let raw = json_raw_field(obj, key)?;
    raw.starts_with('{').then_some(raw)
}

fn json_string_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let raw = json_raw_field(obj, key)?;
    parse_json_string(raw, 0).map(|(s, _)| s)
}

fn json_u64_field(obj: &str, key: &str) -> Option<u64> {
    json_raw_field(obj, key)?.parse::<u64>().ok()
}
