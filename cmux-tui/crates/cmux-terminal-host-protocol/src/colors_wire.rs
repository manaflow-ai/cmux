//! The terminal-host Colors frame payload: dynamic render metadata.

use ghostty_vt::{CursorShape, Rgb, TerminalColorOverrides};

pub const TERMINAL_COLORS_WIRE_VERSION_V1: u16 = 1;
pub const TERMINAL_COLORS_WIRE_VERSION: u16 = 2;
pub const MAX_TERMINAL_COLORS_PAYLOAD: usize = 8 + 3 * 3 + 2 + 256 * 4;

/// Encode a complete dynamic render-metadata state.
///
/// Wire layout is little-endian: schema_version:u16, flags:u16 (foreground,
/// background, cursor color, cursor visual), palette_count:u16, reserved:u16,
/// each flagged RGB in that order, the atomic cursor style/blink pair when
/// flagged, then palette_count repetitions of index:u8 + RGB. RGB and palette
/// fields remain sparse theme overrides. Version 2 producers populate the
/// host-resolved cursor visual. An absent visual is the version 1 fallback:
/// the cursor state is unknown and the receiving renderer must preserve its
/// current raw-VT/default cursor rather than infer a reset.
pub fn encode_terminal_color_overrides(colors: &TerminalColorOverrides) -> Vec<u8> {
    // Version 2 producers always resolve the cursor visual. Without one the
    // payload is version 1: the receiver keeps its current cursor.
    let cursor_visual = colors.cursor_visual;
    let mut flags = 0u16;
    flags |= colors.foreground.is_some() as u16;
    flags |= (colors.background.is_some() as u16) << 1;
    flags |= (colors.cursor.is_some() as u16) << 2;
    flags |= u16::from(cursor_visual.is_some()) << 3;
    let version = if cursor_visual.is_some() {
        TERMINAL_COLORS_WIRE_VERSION
    } else {
        TERMINAL_COLORS_WIRE_VERSION_V1
    };
    let mut buf = [0u8; MAX_TERMINAL_COLORS_PAYLOAD];
    let mut pos = 8usize;
    for color in [colors.foreground, colors.background, colors.cursor].into_iter().flatten() {
        if let Some(dst) = buf.get_mut(pos..pos + 3) {
            dst.copy_from_slice(&[color.r, color.g, color.b]);
            pos += 3;
        }
    }
    if let Some((style, blink)) = cursor_visual {
        let style = match style {
            CursorShape::Block | CursorShape::BlockHollow => 1,
            CursorShape::Underline => 2,
            CursorShape::Bar => 3,
        };
        if let Some(dst) = buf.get_mut(pos..pos + 2) {
            dst.copy_from_slice(&[style, blink as u8]);
            pos += 2;
        }
    }
    let mut palette_count = 0u16;
    for (index, color) in colors.palette.iter().enumerate() {
        if let Some(color) = color
            && let Some(dst) = buf.get_mut(pos..pos + 4)
        {
            dst.copy_from_slice(&[index as u8, color.r, color.g, color.b]);
            pos += 4;
            palette_count += 1;
        }
    }
    let [v0, v1] = version.to_le_bytes();
    let [f0, f1] = flags.to_le_bytes();
    let [p0, p1] = palette_count.to_le_bytes();
    if let Some(hdr) = buf.get_mut(..8) {
        hdr.copy_from_slice(&[v0, v1, f0, f1, p0, p1, 0, 0]);
    }
    debug_assert!(pos <= MAX_TERMINAL_COLORS_PAYLOAD);
    buf.get(..pos).unwrap_or_default().to_vec()
}

pub fn decode_terminal_color_overrides(payload: &[u8]) -> anyhow::Result<TerminalColorOverrides> {
    if payload.len() > MAX_TERMINAL_COLORS_PAYLOAD {
        anyhow::bail!("terminal-host Colors payload length is out of range");
    }
    let Some((hdr, mut rest)) = payload.split_first_chunk::<8>() else {
        anyhow::bail!("terminal-host Colors payload length is out of range");
    };
    let [v0, v1, f0, f1, p0, p1, r0, r1] = *hdr;
    let version = u16::from_le_bytes([v0, v1]);
    let flags = u16::from_le_bytes([f0, f1]);
    let palette_count = usize::from(u16::from_le_bytes([p0, p1]));
    let reserved = u16::from_le_bytes([r0, r1]);
    let allowed_flags = match version {
        TERMINAL_COLORS_WIRE_VERSION_V1 => 0b111,
        TERMINAL_COLORS_WIRE_VERSION if flags & 0b1000 != 0 => 0b1111,
        TERMINAL_COLORS_WIRE_VERSION => {
            anyhow::bail!("terminal-host Colors v2 is missing the cursor visual")
        }
        _ => anyhow::bail!("unsupported terminal-host Colors payload version"),
    };
    if flags & !allowed_flags != 0 || reserved != 0 {
        anyhow::bail!("unsupported terminal-host Colors payload header");
    }
    if palette_count > 256 {
        anyhow::bail!("terminal-host Colors palette count is out of range");
    }
    let expected = 8
        + (flags & 0b111).count_ones() as usize * 3
        + usize::from(flags & 0b1000 != 0) * 2
        + palette_count * 4;
    if payload.len() != expected {
        anyhow::bail!("malformed terminal-host Colors payload");
    }
    fn take_flagged_rgb(present: bool, rest: &mut &[u8]) -> anyhow::Result<Option<Rgb>> {
        if !present {
            return Ok(None);
        }
        let Some(([r, g, b], tail)) = rest.split_first_chunk::<3>() else {
            anyhow::bail!("malformed terminal-host Colors payload");
        };
        *rest = tail;
        Ok(Some(Rgb { r: *r, g: *g, b: *b }))
    }
    let foreground = take_flagged_rgb(flags & 1 != 0, &mut rest)?;
    let background = take_flagged_rgb(flags & 2 != 0, &mut rest)?;
    let cursor = take_flagged_rgb(flags & 4 != 0, &mut rest)?;
    let cursor_visual = if flags & 8 != 0 {
        let Some(([style_byte, blink_byte], tail)) = rest.split_first_chunk::<2>() else {
            anyhow::bail!("malformed terminal-host Colors payload");
        };
        rest = tail;
        let style = match *style_byte {
            1 => CursorShape::Block,
            2 => CursorShape::Underline,
            3 => CursorShape::Bar,
            _ => anyhow::bail!("terminal-host Colors cursor style is out of range"),
        };
        let blink = match *blink_byte {
            0 => false,
            1 => true,
            _ => anyhow::bail!("terminal-host Colors cursor blink is out of range"),
        };
        Some((style, blink))
    } else {
        None
    };
    let mut palette = [None; 256];
    for chunk in rest.chunks_exact(4) {
        let [index, r, g, b] = *chunk else {
            anyhow::bail!("malformed terminal-host Colors payload");
        };
        let Some(slot) = palette.get_mut(usize::from(index)) else {
            anyhow::bail!("terminal-host Colors palette index is out of range");
        };
        if slot.is_some() {
            anyhow::bail!("duplicate terminal-host Colors palette index");
        }
        *slot = Some(Rgb { r, g, b });
    }
    Ok(TerminalColorOverrides { foreground, background, cursor, cursor_visual, palette })
}
