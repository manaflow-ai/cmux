//! The page's own background color for `rb.page` (`background`), from the facts
//! the shim reads in the page (`on_page_colors`). Pure.
//!
//! The shim's page script reports, each time one of them changes:
//!
//! ```json
//! {"html": [r, g, b, a] | null, "html_image": bool,
//!  "body": [r, g, b, a] | null, "theme": [r, g, b, a] | null, "dark": bool}
//! ```
//!
//! `html` and `body` are the computed `background-color` of `<html>` and
//! `<body>`, `html_image` whether `<html>` has a `background-image`, `theme`
//! the first `<meta name="theme-color">` whose `media` matches, and `dark`
//! whether the page's used color scheme is dark. Each color went through a
//! 1x1 canvas in the page, so any CSS color (named, `hsl()`, `oklch()`,
//! `color-mix()`) arrives as sRGB bytes `r`, `g`, `b` (0...255) and alpha `a`
//! (0...1).
//!
//! The color is the page's canvas background, the one a browser paints behind
//! and around the page's content, in this order:
//!
//! 1. `<html>`'s `background-color`, when it is not transparent.
//! 2. Otherwise `<body>`'s, when it is not transparent and `<html>` has no
//!    background image: CSS Backgrounds 3 §2.11.2, "The Canvas Background and
//!    the HTML `<body>` Element", propagates the body's background to the
//!    canvas only when the root's is transparent and has no image.
//! 3. Otherwise the page's `theme-color`: it painted no canvas color of its
//!    own (its look is a wrapper element's), and the color it asks browsers to
//!    tint their chrome with is the best hint left. Its alpha is ignored, as
//!    browsers ignore it.
//! 4. Otherwise the canvas color of the page's used color scheme: white, or
//!    `#121212` for a dark one (Chromium's `Canvas` system color in dark).
//!
//! A translucent color is blended over that scheme color (what the canvas
//! shows through it). The canvas background comes before `theme-color`
//! because it is what fills the space around a page in the browsers people
//! know: WebKit's `underPageBackgroundColor` (Safari's overscroll fill)
//! defaults to it, as does Chromium's `WebContents::GetBackgroundColor()`,
//! while `theme-color` tints the browser's own bars. The phone fills the
//! space around a streamed page with it, so it must be the page's background
//! property, not a color sampled from the frames (which follows headers,
//! images and scrolling).

use serde::Deserialize;

/// An sRGB color, 0...255 per channel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rgb(pub u8, pub u8, pub u8);

impl Rgb {
    /// `#rrggbb`, lowercase.
    pub fn hex(self) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let hi = |v: u8| HEX.get(usize::from(v >> 4)).copied().unwrap_or(b'0');
        let lo = |v: u8| HEX.get(usize::from(v & 0x0f)).copied().unwrap_or(b'0');
        let bytes = [b'#', hi(self.0), lo(self.0), hi(self.1), lo(self.1), hi(self.2), lo(self.2)];
        String::from_utf8(bytes.to_vec()).unwrap_or_default()
    }
}

/// The page facts the shim's script reports (module docs).
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct PageColorFacts {
    #[serde(default)]
    pub html: Option<[f64; 4]>,
    #[serde(default)]
    pub html_image: bool,
    #[serde(default)]
    pub body: Option<[f64; 4]>,
    #[serde(default)]
    pub theme: Option<[f64; 4]>,
    #[serde(default)]
    pub dark: bool,
}

/// The canvas color of a used color scheme.
pub fn scheme_canvas(dark: bool) -> Rgb {
    if dark { Rgb(0x12, 0x12, 0x12) } else { Rgb(0xff, 0xff, 0xff) }
}

/// The page's background for `facts` (module docs for the order).
pub fn resolve(facts: &PageColorFacts) -> Rgb {
    let base = scheme_canvas(facts.dark);
    let painted = |c: &Option<[f64; 4]>| c.filter(|c| alpha(c) > 0.0);
    if let Some(html) = painted(&facts.html) {
        return over(&html, base);
    }
    if !facts.html_image
        && let Some(body) = painted(&facts.body)
    {
        return over(&body, base);
    }
    if let Some([r, g, b, _]) = facts.theme {
        return over(&[r, g, b, 1.0], base);
    }
    base
}

/// `rb.page`'s `background` for the shim's facts JSON; `None` when it does
/// not parse (a page script that failed reports `null`).
pub fn background(facts_json: &str) -> Option<String> {
    let facts: Option<PageColorFacts> = serde_json::from_str(facts_json).ok()?;
    Some(resolve(&facts?).hex())
}

fn alpha(&[_, _, _, a]: &[f64; 4]) -> f64 {
    if a.is_finite() { a.clamp(0.0, 1.0) } else { 0.0 }
}

/// `c` over the opaque `base` (source-over).
fn over(c: &[f64; 4], base: Rgb) -> Rgb {
    let a = alpha(c);
    let channel = |v: f64, b: u8| {
        let v = if v.is_finite() { v.clamp(0.0, 255.0) } else { 0.0 };
        let mixed = (v * a + f64::from(b) * (1.0 - a)).round().clamp(0.0, 255.0);
        // In 0...255 after the clamp: the cast keeps the value.
        mixed as u8
    };
    let [r, g, b, _] = *c;
    Rgb(channel(r, base.0), channel(g, base.1), channel(b, base.2))
}

#[cfg(test)]
#[path = "page_color_tests.rs"]
mod tests;
