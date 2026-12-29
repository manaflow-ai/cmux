//! Ghostty color values: `#RRGGBB`, `RRGGBB`, `#RGB`, or an X11 color name.

use crate::Rgb;
use crate::rgb::parse_hex_u32;

/// Parses a Ghostty color value. Names cover the common X11 colors only
/// (Ghostty knows the whole X11 list; themes use hex).
pub fn parse_color(value: &str) -> Option<Rgb> {
    let v = value.trim();
    let hex = v.strip_prefix('#').unwrap_or(v);
    let hex_bytes = hex.as_bytes();
    if hex_bytes.len() == 6 {
        if let Some(n) = parse_hex_u32(hex_bytes) {
            return Some(Rgb::hex(n));
        }
    } else if hex_bytes.len() == 3
        && let Some(n) = parse_hex_u32(hex_bytes)
    {
        let r = (n >> 8) & 0xf;
        let g = (n >> 4) & 0xf;
        let b = n & 0xf;
        let expand = |d: u32| (d << 4) | d;
        return Some(Rgb::hex((expand(r) << 16) | (expand(g) << 8) | expand(b)));
    }

    // Normalize X11 name on the stack (longest entry is "darkslategray" = 13 bytes).
    let mut buf = [0u8; 16];
    let mut len = 0usize;
    if v.is_ascii() {
        for &b in v.as_bytes() {
            if b.is_ascii_whitespace() {
                continue;
            }
            let slot = buf.get_mut(len)?;
            *slot = b.to_ascii_lowercase();
            len = len.saturating_add(1);
        }
    } else {
        for c in v.chars() {
            if c.is_whitespace() {
                continue;
            }
            if !c.is_ascii() {
                return None;
            }
            let slot = buf.get_mut(len)?;
            *slot = (c as u8).to_ascii_lowercase();
            len = len.saturating_add(1);
        }
    }
    x11_color(buf.get(..len)?).map(Rgb::hex)
}

#[inline]
fn x11_color(name: &[u8]) -> Option<u32> {
    Some(match name {
        b"black" => 0x000000,
        b"white" => 0xffffff,
        b"red" => 0xff0000,
        b"green" => 0x00ff00,
        b"blue" => 0x0000ff,
        b"yellow" => 0xffff00,
        b"cyan" => 0x00ffff,
        b"magenta" => 0xff00ff,
        b"gray" | b"grey" => 0xbebebe,
        b"darkgray" | b"darkgrey" => 0xa9a9a9,
        b"lightgray" | b"lightgrey" => 0xd3d3d3,
        b"dimgray" | b"dimgrey" => 0x696969,
        b"orange" => 0xffa500,
        b"purple" => 0xa020f0,
        b"pink" => 0xffc0cb,
        b"brown" => 0xa52a2a,
        b"navy" | b"navyblue" => 0x000080,
        b"teal" => 0x008080,
        b"maroon" => 0xb03060,
        b"olive" => 0x808000,
        b"silver" => 0xc0c0c0,
        b"lime" => 0x00ff00,
        b"gold" => 0xffd700,
        b"ivory" => 0xfffff0,
        b"beige" => 0xf5f5dc,
        b"snow" => 0xfffafa,
        b"whitesmoke" => 0xf5f5f5,
        b"gainsboro" => 0xdcdcdc,
        b"darkslategray" | b"darkslategrey" => 0x2f4f4f,
        b"slategray" | b"slategrey" => 0x708090,
        b"midnightblue" => 0x191970,
        _ => return None,
    })
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn parse_color_handles_hex_and_x11_without_alloc() {
        assert_eq!(parse_color("#282c34"), Some(Rgb::hex(0x282c34)));
        assert_eq!(parse_color("282C34"), Some(Rgb::hex(0x282c34)));
        assert_eq!(parse_color("#f0a"), Some(Rgb::hex(0xff00aa)));
        assert_eq!(parse_color("  Dark Slate Gray "), Some(Rgb::hex(0x2f4f4f)));
        assert_eq!(parse_color("MidNightBlue"), Some(Rgb::hex(0x191970)));
        assert_eq!(parse_color("white\u{00a0}smoke"), Some(Rgb::hex(0xf5f5f5)));
        assert_eq!(parse_color("notacolorname12345"), None);
        assert_eq!(parse_color("café"), None);
    }
}
