//! `AppTheme`: cmux's app tokens derived from a terminal palette, and the
//! accent `appearance.accent` gives the chrome (port of cmux-next
//! `AppTheme.swift` and `ThemeAccent.swift`, CmuxTheme package on
//! `feat-cmux-next`; the Swift is a line-for-line port of the web module
//! `webviews/src/theme/appTheme.ts` and `color.ts`). Every token is opaque.
//! Each pair in the contract meets its WCAG 2 minimum (4.5:1 text, 3:1 UI
//! marks); OKLCH lightness moves keep a color's hue. `ThemeTokens::derive`
//! reads the accent and onAccent from here when the accent is not neutral or
//! the theme has its own accent color.

use crate::Rgb;
use std::sync::OnceLock;

/// Where the chrome's accent comes from (`appearance.accent`; Swift
/// `ThemeAccent`). `Neutral` (the default) is the foreground without hue;
/// `Theme` is the palette's signature hue (magenta, else blue, else cyan,
/// else neutral); a color name is that ANSI slot (the more colorful of its
/// normal and bright variants).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum ThemeAccent {
    #[default]
    Neutral,
    Theme,
    Red,
    Green,
    Yellow,
    Blue,
    Magenta,
    Cyan,
}

impl ThemeAccent {
    /// Every value, in the schema's order.
    pub const ALL: [ThemeAccent; 8] = [
        Self::Neutral,
        Self::Theme,
        Self::Red,
        Self::Green,
        Self::Yellow,
        Self::Blue,
        Self::Magenta,
        Self::Cyan,
    ];

    /// The cmux.json value (`"neutral"`, `"red"`, ...).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Neutral => "neutral",
            Self::Theme => "theme",
            Self::Red => "red",
            Self::Green => "green",
            Self::Yellow => "yellow",
            Self::Blue => "blue",
            Self::Magenta => "magenta",
            Self::Cyan => "cyan",
        }
    }

    /// The value of a cmux.json string; None for anything else (Swift
    /// `AccentSetting.parse` then uses neutral with a diagnostic).
    pub fn parse(value: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|a| a.as_str() == value)
    }

    /// The ANSI slot of a named accent (its bright variant is 8 higher).
    fn slot(self) -> Option<usize> {
        match self {
            Self::Neutral | Self::Theme => None,
            Self::Red => Some(1),
            Self::Green => Some(2),
            Self::Yellow => Some(3),
            Self::Blue => Some(4),
            Self::Magenta => Some(5),
            Self::Cyan => Some(6),
        }
    }
}

/// One token of the app theme contract (Swift `AppTheme.Token`, in its
/// order).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AppToken {
    Window,
    Sidebar,
    Content,
    Elevated,
    Control,
    Hover,
    Pressed,
    Selection,
    Separator,
    ControlStroke,
    Text,
    TextSecondary,
    Icon,
    Accent,
    OnAccent,
    AccentText,
    FocusRing,
    Danger,
    Warning,
    Success,
}

impl AppToken {
    /// Every token, in the contract's order.
    pub const ALL: [AppToken; 20] = [
        Self::Window,
        Self::Sidebar,
        Self::Content,
        Self::Elevated,
        Self::Control,
        Self::Hover,
        Self::Pressed,
        Self::Selection,
        Self::Separator,
        Self::ControlStroke,
        Self::Text,
        Self::TextSecondary,
        Self::Icon,
        Self::Accent,
        Self::OnAccent,
        Self::AccentText,
        Self::FocusRing,
        Self::Danger,
        Self::Warning,
        Self::Success,
    ];

    /// The CSS custom property web pages read (`--cmux-app-*`).
    pub fn variable(self) -> &'static str {
        match self {
            Self::Window => "--cmux-app-window",
            Self::Sidebar => "--cmux-app-sidebar",
            Self::Content => "--cmux-app-content",
            Self::Elevated => "--cmux-app-elevated",
            Self::Control => "--cmux-app-control",
            Self::Hover => "--cmux-app-hover",
            Self::Pressed => "--cmux-app-pressed",
            Self::Selection => "--cmux-app-selection",
            Self::Separator => "--cmux-app-separator",
            Self::ControlStroke => "--cmux-app-control-stroke",
            Self::Text => "--cmux-app-text",
            Self::TextSecondary => "--cmux-app-text-secondary",
            Self::Icon => "--cmux-app-icon",
            Self::Accent => "--cmux-app-accent",
            Self::OnAccent => "--cmux-app-on-accent",
            Self::AccentText => "--cmux-app-accent-text",
            Self::FocusRing => "--cmux-app-focus-ring",
            Self::Danger => "--cmux-app-danger",
            Self::Warning => "--cmux-app-warning",
            Self::Success => "--cmux-app-success",
        }
    }
}

/// The app theme of a terminal palette (Swift `AppTheme`).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AppTheme {
    /// The palette is dark (its background darker than its foreground).
    pub is_dark: bool,
    /// Every token, opaque, indexed by `AppToken as usize`.
    pub tokens: [Rgb; 20],
}

const TEXT_MINIMUM: f64 = 4.5;
const UI_MINIMUM: f64 = 3.0;
/// A slot reads as a hue (not a gray) at this OKLCH chroma or more.
const HUED_CHROMA: f64 = 0.05;
/// Surface tint strengths, tried in order until every pair passes.
const TINT_SCALES: [f64; 6] = [1.0, 0.7, 0.45, 0.25, 0.1, 0.0];

use AppToken as T;
const PLAIN_SURFACES: [AppToken; 4] = [T::Window, T::Sidebar, T::Content, T::Elevated];
const TEXT_SURFACES: [AppToken; 8] = [
    T::Window,
    T::Sidebar,
    T::Content,
    T::Elevated,
    T::Control,
    T::Hover,
    T::Pressed,
    T::Selection,
];
const STATUS_SURFACES: [AppToken; 5] = [T::Window, T::Sidebar, T::Content, T::Elevated, T::Hover];

impl AppTheme {
    /// The token's color.
    pub fn get(&self, token: AppToken) -> Rgb {
        self.tokens[token as usize]
    }

    /// Every pair the tokens are used in: (token, on, minimum) (Swift
    /// `AppTheme.contract`).
    pub fn contract() -> Vec<(AppToken, AppToken, f64)> {
        let mut pairs = Vec::new();
        let mut add = |token: AppToken, on: &[AppToken], minimum: f64| {
            pairs.extend(on.iter().map(|o| (token, *o, minimum)));
        };
        add(T::Text, &TEXT_SURFACES, TEXT_MINIMUM);
        add(T::TextSecondary, &TEXT_SURFACES, TEXT_MINIMUM);
        add(T::Icon, &TEXT_SURFACES, UI_MINIMUM);
        add(
            T::ControlStroke,
            &[T::Window, T::Sidebar, T::Content, T::Elevated, T::Control],
            UI_MINIMUM,
        );
        add(T::Accent, &PLAIN_SURFACES, UI_MINIMUM);
        add(T::FocusRing, &PLAIN_SURFACES, UI_MINIMUM);
        add(T::OnAccent, &[T::Accent], TEXT_MINIMUM);
        add(
            T::AccentText,
            &[T::Window, T::Sidebar, T::Content, T::Elevated, T::Hover, T::Selection],
            TEXT_MINIMUM,
        );
        add(T::Danger, &STATUS_SURFACES, TEXT_MINIMUM);
        add(T::Warning, &STATUS_SURFACES, TEXT_MINIMUM);
        add(T::Success, &STATUS_SURFACES, TEXT_MINIMUM);
        pairs
    }

    /// Whether any contract pair is below its minimum.
    fn fails(&self) -> bool {
        let mut lums = [0.0f64; 20];
        for (slot, &c) in lums.iter_mut().zip(&self.tokens) {
            *slot = luminance_quantized(c);
        }
        let check = |token: AppToken, surfaces: &[AppToken], minimum: f64| -> bool {
            let a = lums.get(token as usize).copied().unwrap_or(0.0);
            surfaces.iter().any(|&s| {
                let b = lums.get(s as usize).copied().unwrap_or(0.0);
                contrast_lums(a, b) < minimum
            })
        };
        check(T::Text, &TEXT_SURFACES, TEXT_MINIMUM)
            || check(T::TextSecondary, &TEXT_SURFACES, TEXT_MINIMUM)
            || check(T::Icon, &TEXT_SURFACES, UI_MINIMUM)
            || check(T::Accent, &PLAIN_SURFACES, UI_MINIMUM)
            || check(T::OnAccent, &[T::Accent], TEXT_MINIMUM)
            || check(T::AccentText, &STATUS_SURFACES, TEXT_MINIMUM)
            || check(T::FocusRing, &PLAIN_SURFACES, UI_MINIMUM)
            || check(T::ControlStroke, &PLAIN_SURFACES, UI_MINIMUM)
            || check(T::Danger, &STATUS_SURFACES, TEXT_MINIMUM)
            || check(T::Warning, &STATUS_SURFACES, TEXT_MINIMUM)
            || check(T::Success, &STATUS_SURFACES, TEXT_MINIMUM)
    }

    /// The tokens of a terminal palette (alpha ignored) with `accent`. Every
    /// contract pair meets its minimum. `accent_color` is the theme's own
    /// accent (a `<theme>/accent` edit or the theme file's `# cmux-accent`):
    /// when set it is the accent's starting color, whatever `accent` says.
    pub fn derive(
        background: Rgb,
        foreground: Rgb,
        palette: &[Rgb; 16],
        accent: ThemeAccent,
        accent_color: Option<Rgb>,
    ) -> Self {
        let (bg, fg) = (background.with_alpha(1.0), foreground.with_alpha(1.0));
        let palette = palette.map(|c| c.with_alpha(1.0));
        let source = accent_color.map(|c| c.with_alpha(1.0));
        let mut theme = derive_at(bg, fg, &palette, accent, source, TINT_SCALES[0]);
        for scale in &TINT_SCALES[1..] {
            if !theme.fails() {
                break;
            }
            theme = derive_at(bg, fg, &palette, accent, source, *scale);
        }
        theme
    }
}

/// The more colorful of a normal and a bright slot.
fn colorful(palette: &[Rgb; 16], normal: usize, bright: usize) -> Rgb {
    if oklch(palette[bright]).c > oklch(palette[normal]).c + 0.02 {
        palette[bright]
    } else {
        palette[normal]
    }
}

/// The accent's starting color (Swift `AppTheme.accentSeed`): the theme's
/// own color when it has one, else the named accent.
fn accent_seed(accent: ThemeAccent, color: Option<Rgb>, fg: Rgb, palette: &[Rgb; 16]) -> Rgb {
    if let Some(color) = color {
        return color;
    }
    if let Some(slot) = accent.slot() {
        return colorful(palette, slot, slot + 8);
    }
    if accent == ThemeAccent::Theme {
        for named in [ThemeAccent::Magenta, ThemeAccent::Blue, ThemeAccent::Cyan] {
            let slot = named.slot().unwrap_or(0);
            let color = colorful(palette, slot, slot + 8);
            if oklch(color).c >= HUED_CHROMA {
                return color;
            }
        }
    }
    from_oklch(Oklch { l: oklch(fg).l, c: 0.0, h: 0.0 })
}

fn fill_constraints<const N: usize>(
    lums: &[f64; 20],
    names: &[AppToken; N],
    minimum: f64,
) -> [Constraint; N] {
    let mut out = [Constraint { on_lum: 0.0, minimum }; N];
    for (dst, &tok) in out.iter_mut().zip(names) {
        dst.on_lum = lums.get(tok as usize).copied().unwrap_or(0.0);
    }
    out
}

fn derive_at(
    bg: Rgb,
    fg: Rgb,
    palette: &[Rgb; 16],
    accent: ThemeAccent,
    accent_color: Option<Rgb>,
    tint: f64,
) -> AppTheme {
    let is_dark = luminance(bg) < luminance(fg);
    let dark = |d: f64, l: f64| if is_dark { d } else { l };
    let mut t = [Rgb::BLACK; 20];
    let mut lums = [0.0f64; 20];
    let set_q = |t: &mut [Rgb; 20], lums: &mut [f64; 20], tok: AppToken, c: Rgb| -> Rgb {
        let (q, lum) = quantized_with_lum(c);
        if let Some(slot) = t.get_mut(tok as usize) {
            *slot = q;
        }
        if let Some(slot) = lums.get_mut(tok as usize) {
            *slot = lum;
        }
        q
    };
    let window = set_q(&mut t, &mut lums, T::Window, bg);
    let _ = set_q(&mut t, &mut lums, T::Content, bg);
    let _ = set_q(&mut t, &mut lums, T::Sidebar, bg.mixed(fg, dark(0.04, 0.035) * tint));
    let _ = set_q(
        &mut t,
        &mut lums,
        T::Elevated,
        if is_dark { bg.mixed(fg, 0.075 * tint) } else { bg.mixed(Rgb::WHITE, 0.7 * tint) },
    );
    let _ = set_q(&mut t, &mut lums, T::Control, bg.mixed(fg, dark(0.1, 0.065) * tint));
    let _ = set_q(&mut t, &mut lums, T::Hover, bg.mixed(fg, dark(0.06, 0.045) * tint));
    let _ = set_q(&mut t, &mut lums, T::Pressed, bg.mixed(fg, dark(0.12, 0.09) * tint));
    let _ = set_q(&mut t, &mut lums, T::Separator, bg.mixed(fg, dark(0.13, 0.11)));

    let (lighter, darker) = (Some(Direction::Lighter), Some(Direction::Darker));
    let away = if is_dark { lighter } else { darker };

    let on_accent_wanted = if is_dark { window } else { Rgb::WHITE };
    let on_accent_wanted_lum =
        if is_dark { lums.get(T::Window as usize).copied().unwrap_or(0.0) } else { 1.0 };
    let [p0, p1, p2, p3] = fill_constraints(&lums, &PLAIN_SURFACES, UI_MINIMUM);
    let accent_on =
        [p0, p1, p2, p3, Constraint { on_lum: on_accent_wanted_lum, minimum: TEXT_MINIMUM }];
    let (accent, accent_lum) =
        fit_with_lum(accent_seed(accent, accent_color, fg, palette), &accent_on, away);
    if let Some(slot) = t.get_mut(T::Accent as usize) {
        *slot = accent;
    }
    if let Some(slot) = lums.get_mut(T::Accent as usize) {
        *slot = accent_lum;
    }
    if let Some(slot) = t.get_mut(T::FocusRing as usize) {
        *slot = accent;
    }
    if let Some(slot) = lums.get_mut(T::FocusRing as usize) {
        *slot = accent_lum;
    }
    let on_accent_rule = [Constraint { on_lum: accent_lum, minimum: TEXT_MINIMUM }];
    let (on_accent, on_accent_lum) = if meets_lum(on_accent_wanted_lum, &on_accent_rule) {
        (on_accent_wanted, on_accent_wanted_lum)
    } else {
        fit_with_lum(if is_dark { Rgb::BLACK } else { Rgb::WHITE }, &on_accent_rule, None)
    };
    if let Some(slot) = t.get_mut(T::OnAccent as usize) {
        *slot = on_accent;
    }
    if let Some(slot) = lums.get_mut(T::OnAccent as usize) {
        *slot = on_accent_lum;
    }
    let _ = set_q(&mut t, &mut lums, T::Selection, bg.mixed(accent, dark(0.26, 0.16) * tint));

    let text_c = fill_constraints(&lums, &TEXT_SURFACES, TEXT_MINIMUM);
    let (text, _) = fit_with_lum(fg, &text_c, None);
    if let Some(slot) = t.get_mut(T::Text as usize) {
        *slot = text;
    }
    let (text_sec, _) = fit_with_lum(text.mixed(bg, 0.34), &text_c, away);
    if let Some(slot) = t.get_mut(T::TextSecondary as usize) {
        *slot = text_sec;
    }
    let icon_c = fill_constraints(&lums, &TEXT_SURFACES, UI_MINIMUM);
    let (icon, _) = fit_with_lum(text.mixed(bg, 0.3), &icon_c, away);
    if let Some(slot) = t.get_mut(T::Icon as usize) {
        *slot = icon;
    }
    let ctrl_c = fill_constraints(
        &lums,
        &[T::Window, T::Sidebar, T::Content, T::Elevated, T::Control],
        UI_MINIMUM,
    );
    let (ctrl_stroke, _) = fit_with_lum(bg.mixed(fg, 0.42), &ctrl_c, away);
    if let Some(slot) = t.get_mut(T::ControlStroke as usize) {
        *slot = ctrl_stroke;
    }
    let status_and_selection =
        [T::Window, T::Sidebar, T::Content, T::Elevated, T::Hover, T::Selection];
    let accent_text_c = fill_constraints(&lums, &status_and_selection, TEXT_MINIMUM);
    let (accent_text, _) = fit_with_lum(accent, &accent_text_c, away);
    if let Some(slot) = t.get_mut(T::AccentText as usize) {
        *slot = accent_text;
    }
    let status_c = fill_constraints(&lums, &STATUS_SURFACES, TEXT_MINIMUM);
    let (danger, _) = fit_with_lum(colorful(palette, 1, 9), &status_c, away);
    if let Some(slot) = t.get_mut(T::Danger as usize) {
        *slot = danger;
    }
    let (warning, _) = fit_with_lum(colorful(palette, 3, 11), &status_c, away);
    if let Some(slot) = t.get_mut(T::Warning as usize) {
        *slot = warning;
    }
    let (success, _) = fit_with_lum(colorful(palette, 2, 10), &status_c, away);
    if let Some(slot) = t.get_mut(T::Success as usize) {
        *slot = success;
    }
    AppTheme { is_dark, tokens: t }
}

// The color math (Swift `AppColor`, the web `color.ts`).

/// An OKLCH color: lightness 0...1, chroma, hue in degrees 0..<360 (Swift
/// `ThemeRGB.oklch`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Oklch {
    pub l: f64,
    pub c: f64,
    pub h: f64,
}

#[derive(Clone, Copy)]
struct Constraint {
    on_lum: f64,
    minimum: f64,
}

#[derive(Clone, Copy, PartialEq)]
enum Direction {
    Lighter,
    Darker,
}

fn linear_lut() -> &'static [f64; 256] {
    static LUT: OnceLock<[f64; 256]> = OnceLock::new();
    LUT.get_or_init(|| {
        let mut table = [0.0f64; 256];
        for (i, slot) in table.iter_mut().enumerate() {
            *slot = linear(i as f64 / 255.0);
        }
        table
    })
}

#[inline]
fn byte_u8(v: f64) -> u8 {
    (v.clamp(0.0, 1.0) * 255.0).round() as u8
}

/// The color as its 8-bit hex rounds it (opaque), paired with its exact relative luminance.
#[inline]
fn quantized_with_lum(c: Rgb) -> (Rgb, f64) {
    let br = byte_u8(c.r);
    let bg = byte_u8(c.g);
    let bb = byte_u8(c.b);
    let lut = linear_lut();
    let lr = lut.get(usize::from(br)).copied().unwrap_or(0.0);
    let lg = lut.get(usize::from(bg)).copied().unwrap_or(0.0);
    let lb = lut.get(usize::from(bb)).copied().unwrap_or(0.0);
    let lum = 0.2126 * lr + 0.7152 * lg + 0.0722 * lb;
    (Rgb::new(f64::from(br) / 255.0, f64::from(bg) / 255.0, f64::from(bb) / 255.0, 1.0), lum)
}

#[inline]
fn luminance_quantized(c: Rgb) -> f64 {
    let br = byte_u8(c.r);
    let bg = byte_u8(c.g);
    let bb = byte_u8(c.b);
    let lut = linear_lut();
    let lr = lut.get(usize::from(br)).copied().unwrap_or(0.0);
    let lg = lut.get(usize::from(bg)).copied().unwrap_or(0.0);
    let lb = lut.get(usize::from(bb)).copied().unwrap_or(0.0);
    0.2126 * lr + 0.7152 * lg + 0.0722 * lb
}

fn linear(c: f64) -> f64 {
    if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
}

fn gamma(c: f64) -> f64 {
    if c <= 0.0031308 { c * 12.92 } else { 1.055 * c.powf(1.0 / 2.4) - 0.055 }
}

fn luminance(c: Rgb) -> f64 {
    0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
}

#[inline]
fn contrast_lums(x: f64, y: f64) -> f64 {
    (x.max(y) + 0.05) / (x.min(y) + 0.05)
}

/// The OKLCH value of an opaque sRGB color (Swift `ThemeRGB.oklch`).
pub fn oklch(c: Rgb) -> Oklch {
    let (r, g, b) = (linear(c.r), linear(c.g), linear(c.b));
    let l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b).cbrt();
    let m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b).cbrt();
    let s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b).cbrt();
    let lightness = 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s;
    let a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s;
    let bb = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s;
    let hue = bb.atan2(a) * 180.0 / std::f64::consts::PI;
    Oklch { l: lightness, c: a.hypot(bb), h: if hue < 0.0 { hue + 360.0 } else { hue } }
}

/// CSS `color-mix(in oklab, a, b fraction)`: `fraction` 0 is `a`, 1 is `b`
/// (opaque; out-of-gamut channels clamp, as a browser draws them). The chat's
/// link blue is such a mix (webviews `--agent-link`).
pub fn mix_oklab(a: Rgb, b: Rgb, fraction: f64) -> Rgb {
    let lab = |c: Rgb| {
        let v = oklch(c);
        let (sin_h, cos_h) = (v.h * std::f64::consts::PI / 180.0).sin_cos();
        (v.l, v.c * cos_h, v.c * sin_h)
    };
    let (x, y, t) = (lab(a), lab(b), fraction.clamp(0.0, 1.0));
    let (l, aa, bb) = (x.0 + (y.0 - x.0) * t, x.1 + (y.1 - x.1) * t, x.2 + (y.2 - x.2) * t);
    let (r, g, b) = to_linear_ab(l, aa, bb);
    let channel = |c: f64| gamma(c.clamp(0.0, 1.0)).clamp(0.0, 1.0);
    Rgb::new(channel(r), channel(g), channel(b), 1.0)
}

#[inline]
fn to_linear_ab(l_in: f64, a: f64, b: f64) -> (f64, f64, f64) {
    let l0 = l_in + 0.3963377774 * a + 0.2158037573 * b;
    let m0 = l_in - 0.1055613458 * a - 0.0638541728 * b;
    let s0 = l_in - 0.0894841775 * a - 1.291485548 * b;
    let l = l0 * l0 * l0;
    let m = m0 * m0 * m0;
    let s = s0 * s0 * s0;
    (
        4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s,
    )
}

#[inline]
fn in_gamut((r, g, b): (f64, f64, f64)) -> bool {
    (-1e-4..=1.0 + 1e-4).contains(&r)
        && (-1e-4..=1.0 + 1e-4).contains(&g)
        && (-1e-4..=1.0 + 1e-4).contains(&b)
}

fn from_oklch_trig(l_in: f64, c_in: f64, cos_h: f64, sin_h: f64) -> Rgb {
    let l = l_in.clamp(0.0, 1.0);
    let mut low = 0.0;
    let mut high = c_in.max(0.0);
    let mut rgb = to_linear_ab(l, high * cos_h, high * sin_h);
    if !in_gamut(rgb) {
        for _ in 0..24 {
            let middle = (low + high) * 0.5;
            if in_gamut(to_linear_ab(l, middle * cos_h, middle * sin_h)) {
                low = middle;
            } else {
                high = middle;
            }
        }
        rgb = to_linear_ab(l, low * cos_h, low * sin_h);
    }
    let channel = |c: f64| gamma(c.clamp(0.0, 1.0)).clamp(0.0, 1.0);
    Rgb::new(channel(rgb.0), channel(rgb.1), channel(rgb.2), 1.0)
}

/// The sRGB color of an OKLCH value; out of gamut, chroma drops until it fits
/// (Swift `ThemeRGB(oklchLightness:chroma:hue:)`).
pub fn from_oklch(v: Oklch) -> Rgb {
    let (sin_h, cos_h) = (v.h * std::f64::consts::PI / 180.0).sin_cos();
    from_oklch_trig(v.l, v.c, cos_h, sin_h)
}

#[inline]
fn meets_lum(color_lum: f64, constraints: &[Constraint]) -> bool {
    constraints.iter().all(|c| contrast_lums(color_lum, c.on_lum) >= c.minimum)
}

/// `color`, as its 8-bit hex rounds it, with the smallest OKLCH lightness
/// change that gives it at least each `(on, minimum)` contrast; `lighter`
/// tries that way first (None: away from the constraints' average). The app
/// theme's own fit, for other derivations (Swift
/// `ThemeRGB.fitted(contrast:lighter:)`).
pub fn fit_contrast(color: Rgb, on: &[(Rgb, f64)], lighter: Option<bool>) -> Rgb {
    let prefer = lighter.map(|up| if up { Direction::Lighter } else { Direction::Darker });
    if on.len() <= 8 {
        let mut buf = [Constraint { on_lum: 0.0, minimum: 0.0 }; 8];
        for (dst, &(rgb, minimum)) in buf.iter_mut().zip(on) {
            *dst = Constraint { on_lum: luminance(rgb), minimum };
        }
        return fit_with_lum(color, buf.get(..on.len()).unwrap_or_default(), prefer).0;
    }
    let constraints: Vec<Constraint> =
        on.iter().map(|&(on, minimum)| Constraint { on_lum: luminance(on), minimum }).collect();
    fit_with_lum(color, &constraints, prefer).0
}

/// `color` with the smallest OKLCH lightness change that meets every
/// constraint (the web `fit`).
fn fit_with_lum(color: Rgb, constraints: &[Constraint], prefer: Option<Direction>) -> (Rgb, f64) {
    let (start, start_lum) = quantized_with_lum(color);
    if meets_lum(start_lum, constraints) {
        return (start, start_lum);
    }
    let lch = oklch(start);
    let (sin_h, cos_h) = (lch.h * std::f64::consts::PI / 180.0).sin_cos();
    let average =
        constraints.iter().map(|c| c.on_lum).sum::<f64>() / constraints.len().max(1) as f64;
    let first =
        prefer.unwrap_or(if average < 0.18 { Direction::Lighter } else { Direction::Darker });
    let second = if first == Direction::Lighter { Direction::Darker } else { Direction::Lighter };
    for direction in [first, second] {
        let pole = if direction == Direction::Lighter { 1.0 } else { 0.0 };
        let at = |t: f64| {
            quantized_with_lum(from_oklch_trig(lch.l + (pole - lch.l) * t, lch.c, cos_h, sin_h))
        };
        if !meets_lum(at(1.0).1, constraints) {
            continue;
        }
        let (mut low, mut high) = (0.0, 1.0);
        for _ in 0..28 {
            let middle = (low + high) * 0.5;
            if meets_lum(at(middle).1, constraints) {
                high = middle;
            } else {
                low = middle;
            }
        }
        return at(high);
    }
    let worst = |pole_lum: f64| {
        constraints.iter().map(|c| contrast_lums(pole_lum, c.on_lum)).fold(f64::INFINITY, f64::min)
    };
    let (white, black) = if constraints.is_empty() { (0.0, 0.0) } else { (worst(1.0), worst(0.0)) };
    if white >= black { (Rgb::WHITE, 1.0) } else { (Rgb::BLACK, 0.0) }
}
