//! The CSS values the web theme writes (Windows/WebTheme.swift): colors as `rgba()` and `#rrggbb`,
//! the 8-bit alpha, px lengths, the app font stack and the page attributes that are one choice.
//!
//! `css`, `css_alpha` and `swift_double` are the menu slice's port of the same Swift lines
//! (`crate::menu::color`); they are re-exported here, not copied.

use std::fmt::Write as _;

pub use crate::menu::color::{ThemeRgb, css, css_alpha, swift_double};

/// `WebTheme.hex(_:)` (WebTheme.swift 552-555): `#rrggbb`, opaque (the alpha is dropped), each
/// channel rounded and clamped to 0...255.
pub fn hex(color: ThemeRgb) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let channel = |value: f64| ((value * 255.0).round() as i64).clamp(0, 255) as u8;
    let r = channel(color.red);
    let g = channel(color.green);
    let b = channel(color.blue);
    let hi = |v: u8| HEX.get(usize::from(v >> 4)).copied().unwrap_or(b'0');
    let lo = |v: u8| HEX.get(usize::from(v & 0x0f)).copied().unwrap_or(b'0');
    let bytes = [b'#', hi(r), lo(r), hi(g), lo(g), hi(b), lo(b)];
    String::from_utf8(bytes.to_vec()).unwrap_or_default()
}

/// `WebTheme.cssRounded(_:)` (WebTheme.swift 618-622): `color` as pages read it from [`css`],
/// each channel and the alpha rounded to 8 bits.
pub fn css_rounded(color: ThemeRgb) -> ThemeRgb {
    let channel = |value: f64| (value * 255.0).round() / 255.0;
    ThemeRgb::new(
        channel(color.red),
        channel(color.green),
        channel(color.blue),
        css_alpha(color.alpha),
    )
}

/// `SidebarCardMetrics.px(_:)` (SidebarRowTokens.swift 199-203): "6px", "10.5px": at most two
/// decimals, no trailing zeros (`%g` for a fraction).
pub fn px(value: f64) -> String {
    let rounded = (value * 100.0).round() / 100.0;
    if rounded == rounded.round() {
        let mut out = String::with_capacity(16);
        let _ = write!(out, "{}px", rounded as i64);
        return out;
    }
    let mut out = format_g(rounded);
    out.push_str("px");
    out
}

/// C's `%g` (precision 6): six significant digits, trailing zeros dropped, exponent form below
/// 1e-4 or from 1e6.
fn format_g(value: f64) -> String {
    if value == 0.0 || !value.is_finite() {
        return format!("{value}");
    }
    let exponent = format!("{value:.5e}");
    let (mantissa, exp) = exponent.split_once('e').unwrap_or((&exponent, "0"));
    let exp: i32 = exp.parse().unwrap_or(0);
    if !(-4..6).contains(&exp) {
        let mantissa = strip_zeros(mantissa);
        let sign = if exp < 0 { '-' } else { '+' };
        return format!("{mantissa}e{sign}{:02}", exp.abs());
    }
    let decimals = usize::try_from(5 - exp).unwrap_or(0);
    strip_zeros(&format!("{value:.decimals$}"))
}

fn strip_zeros(text: &str) -> String {
    if !text.contains('.') {
        return text.to_string();
    }
    text.trim_end_matches('0').trim_end_matches('.').to_string()
}

/// `WebTheme.systemUIStack` (WebTheme.swift 263): the system UI stack every page's `--font-ui`
/// holds by default (schemas/type-scale/ui-font-pin.json).
pub const SYSTEM_UI_STACK: &str = "-apple-system, BlinkMacSystemFont, system-ui, sans-serif";

/// Foundation's `CharacterSet.whitespaces`: tab and the Unicode space separators (Zs).
fn is_swift_whitespace(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{00A0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
    )
}

/// Swift's `Character.isNewline`.
fn is_swift_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `WebTheme.appFontStack(_:)` (WebTheme.swift 268-272): `family` first, then the system font for
/// any character it lacks; empty for nil, blank, or a name holding `"`, a newline or `<`. A
/// backslash is escaped, so the name stays one CSS string.
pub fn app_font_stack(family: Option<&str>) -> String {
    let Some(name) = family.map(|f| f.trim_matches(is_swift_whitespace)) else {
        return String::new();
    };
    if name.is_empty() || name.chars().any(|c| c == '"' || is_swift_newline(c) || c == '<') {
        return String::new();
    }
    let mut out = String::with_capacity(name.len() + SYSTEM_UI_STACK.len() + 6);
    out.push('"');
    if name.as_bytes().contains(&b'\\') {
        for ch in name.chars() {
            if ch == '\\' {
                out.push_str("\\\\");
            } else {
                out.push(ch);
            }
        }
    } else {
        out.push_str(name);
    }
    out.push_str("\", ");
    out.push_str(SYSTEM_UI_STACK);
    out
}

/// `WebTheme.pageSmoothing(_:native:)` (WebTheme.swift 278-281): `data-cmux-font-smoothing` for
/// `setting` (`auto`, `antialiased` or `subpixel`): an explicit choice as it is; `auto` the
/// smoothing native text draws with now (`subpixel` where it smooths stems, else `antialiased`).
pub fn page_smoothing(setting: &str, native_smooths_stems: bool) -> String {
    if setting != "auto" {
        return setting.to_string();
    }
    if native_smooths_stems { "subpixel" } else { "antialiased" }.to_string()
}

/// `WebTheme.motionValue(_:)` (WebTheme.swift 286-289): `data-cmux-motion`: `off` when the web
/// category (or the master switch, or speed) does not animate, `reduced` under Reduce Motion,
/// else `full`.
pub fn motion_value(category_animates: bool, reduce_motion: bool) -> &'static str {
    if !category_animates {
        "off"
    } else if reduce_motion {
        "reduced"
    } else {
        "full"
    }
}

/// `WebTheme.glassOff` (WebTheme.swift 50): `glass` while `appearance.liquidGlass` is off.
pub const GLASS_OFF: &str = "off";
/// `WebTheme.glassLevelsPrevious` (WebTheme.swift 57): `glassLevels` while
/// `appearance.previousGlass` is on.
pub const GLASS_LEVELS_PREVIOUS: &str = "previous";

/// `glass` (WebTheme.swift 252): the lens mode while Liquid Glass is on, else [`GLASS_OFF`].
pub fn glass_value(liquid_glass: bool, mode: &str) -> String {
    if liquid_glass { mode.to_string() } else { GLASS_OFF.to_string() }
}

/// `glassLevels` (WebTheme.swift 253).
pub fn glass_levels(previous_glass: bool) -> &'static str {
    if previous_glass { GLASS_LEVELS_PREVIOUS } else { "current" }
}

/// `statusIndicators` (WebTheme.swift 249): `static` when the indicator loops do not animate
/// (Reduce Motion, the category off) or `appearance.statusIndicator.animation` is `static`.
pub fn status_indicators(animates_loops: bool, animation_static: bool) -> &'static str {
    if !animates_loops || animation_static { "static" } else { "animated" }
}
