//! Codex-style shimmer for "working" text: a soft band of light sweeps
//! across the characters, timed from process start so every row moves in
//! step. True-color terminals get a blended grey ramp; others get a
//! three-step DIM / normal / BOLD band.

use ratatui::style::{Color, Modifier, Style};
use ratatui::text::Span;
use std::sync::OnceLock;
use std::time::Instant;

static START: OnceLock<Instant> = OnceLock::new();

/// Precomputed `0.5 * (1.0 + cos(PI * dist / 5.0))` for integer distances `0..=5`.
const COS_BAND: [f32; 6] = [1.0, 0.904_508_5, 0.654_508_5, 0.345_491_5, 0.095_491_5, 0.0];

fn true_color() -> bool {
    static TC: OnceLock<bool> = OnceLock::new();
    *TC.get_or_init(|| {
        let ct = std::env::var("COLORTERM").unwrap_or_default().to_ascii_lowercase();
        ct.contains("truecolor") || ct.contains("24bit")
    })
}

#[inline]
fn f32_to_u8_clamped(v: f32) -> u8 {
    if !v.is_finite() || v <= 0.0 {
        return 0;
    }
    if v >= 255.0 {
        return 255;
    }
    let rounded = v.round();
    // Safe integer decode via IEEE-754 bits (no truncating `as` cast).
    let bits = rounded.to_bits();
    let exp = ((bits >> 23) & 0xff).saturating_sub(127);
    let mant = (bits & 0x7f_ffff) | 0x80_0000;
    if exp >= 8 {
        255
    } else {
        let shift = 23u32.saturating_sub(exp);
        u8::try_from(mant >> shift).unwrap_or(255)
    }
}

#[inline]
fn blend(a: (u8, u8, u8), b: (u8, u8, u8), t: f32) -> (u8, u8, u8) {
    let f = |x: u8, y: u8| f32_to_u8_clamped(f32::from(x) + (f32::from(y) - f32::from(x)) * t);
    (f(a.0, b.0), f(a.1, b.1), f(a.2, b.2))
}

#[inline]
fn sweep_pos(len: usize) -> usize {
    let padding = 10usize;
    let period = len.saturating_add(padding.saturating_mul(2));
    let elapsed_ms = START.get_or_init(Instant::now).elapsed().as_millis();
    let phase_ms = u64::try_from(elapsed_ms % 2_000).unwrap_or(0);
    let scaled = u128::from(phase_ms).saturating_mul(period as u128) / 2_000;
    usize::try_from(scaled).unwrap_or(0)
}

#[inline]
fn style_at(
    i: usize,
    pos: usize,
    tc: bool,
    base: (u8, u8, u8),
    bright: (u8, u8, u8),
    rest_style: Style,
) -> Style {
    let dist = i.saturating_add(10).abs_diff(pos);
    let Some(&t) = COS_BAND.get(dist) else {
        return rest_style;
    };
    if t == 0.0 {
        return rest_style;
    }
    if tc {
        let (r, g, b) = blend(base, bright, (t * 0.9).clamp(0.0, 1.0));
        Style::default().fg(Color::Rgb(r, g, b)).add_modifier(Modifier::BOLD)
    } else if t < 0.2 {
        Style::default().add_modifier(Modifier::DIM)
    } else if t < 0.6 {
        Style::default()
    } else {
        Style::default().add_modifier(Modifier::BOLD)
    }
}

#[inline]
fn resting_style(tc: bool, base: (u8, u8, u8)) -> Style {
    if tc {
        Style::default().fg(Color::Rgb(base.0, base.1, base.2)).add_modifier(Modifier::BOLD)
    } else {
        Style::default().add_modifier(Modifier::DIM)
    }
}

/// Update per-character shimmer spans in place without allocating strings.
pub fn restyle_spans(spans: &mut [Span<'static>], base: (u8, u8, u8), bright: (u8, u8, u8)) {
    if spans.is_empty() {
        return;
    }
    let tc = true_color();
    let pos = sweep_pos(spans.len());
    let rest_style = resting_style(tc, base);
    for (i, sp) in spans.iter_mut().enumerate() {
        sp.style = style_at(i, pos, tc, base, bright, rest_style);
    }
}

/// One span per character. `base` is the resting grey and `bright` the
/// band's peak, both as RGB; the sweep takes two seconds.
pub fn spans(text: &str, base: (u8, u8, u8), bright: (u8, u8, u8)) -> Vec<Span<'static>> {
    if text.is_empty() {
        return Vec::new();
    }
    let len = if text.is_ascii() { text.len() } else { text.chars().count() };
    let pos = sweep_pos(len);
    let tc = true_color();
    let rest_style = resting_style(tc, base);
    let mut out = Vec::with_capacity(len);
    for (i, ch) in text.chars().enumerate() {
        let style = style_at(i, pos, tc, base, bright, rest_style);
        let mut s = String::with_capacity(ch.len_utf8());
        s.push(ch);
        out.push(Span::styled(s, style));
    }
    out
}
