//! The type scale (TypeScale.generated.swift, from schemas/type-scale/type-scale.json) and the
//! chrome's type styles (`Typography` in Metrics.swift): one size per style from the density,
//! the Text Size override and the interface scale.

use crate::tokens::density::page::type_scale as base;
use crate::tokens::density::tokens::{sidebar_title_size, smax, user_scale};
use crate::tokens::density::{DensityPreset, DensityTokens};
use crate::tokens::metrics;
use serde::Serialize;

/// `TypeScale.fontStack`.
pub const FONT_STACK: &str = "-apple-system, BlinkMacSystemFont, system-ui, sans-serif";

/// `TypeScale.sizes`.
pub const SIZES: [f64; 6] =
    [base::CAPTION, base::DETAIL, base::BODY, base::FIELD, base::TITLE, base::HEADING];

/// `TypeScale.Base`: `(name, size, line height)`.
pub const BASE: [(&str, f64, f64); 6] = [
    ("caption", base::CAPTION, 14.0),
    ("detail", base::DETAIL, 16.0),
    ("body", base::BODY, 18.0),
    ("field", base::FIELD, 18.0),
    ("title", base::TITLE, 20.0),
    ("heading", base::HEADING, 26.0),
];

/// `SceneType.styles`: `(name, size, weight)`.
pub const SCENE_STYLES: [(&str, f64, &str); 14] = [
    ("numeral", 34.0, "semibold"),
    ("heading", 20.0, "semibold"),
    ("title", 15.0, "semibold"),
    ("label", 13.0, "semibold"),
    ("body", 13.0, "regular"),
    ("caption", 12.0, "regular"),
    ("footnote", 11.0, "regular"),
    ("largeTitle", 34.0, "regular"),
    ("title2", 20.0, "regular"),
    ("title3", 15.0, "regular"),
    ("headline", 13.0, "semibold"),
    ("callout", 13.0, "regular"),
    ("subheadline", 12.0, "regular"),
    ("caption2", 11.0, "regular"),
];

/// `Typography`'s styles: `(name, compact, comfortable, design, weight)`, the sizes `size(_:_:)` takes.
pub const STYLES: [(&str, f64, f64, &str, &str); 9] = [
    ("body", 12.0, 13.0, "default", "regular"),
    ("bodyEmphasized", 12.0, 13.0, "default", "medium"),
    ("caption", 10.5, 11.0, "default", "regular"),
    ("captionDigits", 10.5, 11.0, "monospacedDigit", "regular"),
    ("header", 11.0, 12.0, "default", "semibold"),
    ("search", 16.0, 18.0, "default", "regular"),
    ("shortcut", 10.5, 11.0, "monospaced", "medium"),
    ("title", 20.0, 22.0, "default", "semibold"),
    ("subtitle", 13.0, 14.0, "default", "regular"),
];

/// `Typography.tabTitleSize(_:)`: the `tabTitleSize` font token, else 2 under the body (at least 12).
pub fn tab_title_size(tokens: &DensityTokens) -> f64 {
    tokens.font_token("tabTitleSize").unwrap_or_else(|| smax(12.0, tokens.body_size() - 2.0))
}

/// `Typography.pageScale`: the body (Text Size, else the density's), at least Default's, over
/// Default's, times the interface scale.
pub fn page_scale(tokens: &DensityTokens, font_override: Option<f64>, interface_scale: f64) -> f64 {
    let body = font_override.unwrap_or_else(|| tokens.body_size());
    let drawn = DensityPreset::Cozy.tokens().body_size();
    smax(body, drawn) / drawn * interface_scale
}

/// `Typography.size(_:_:)`.
pub fn style_size(tokens: &DensityTokens, compact: f64, comfortable: f64, scale: f64) -> f64 {
    tokens.text_size(compact, comfortable) * scale
}

/// `Typography.tabTitle`'s size: the `tabFontSize` override (interface-scaled), else the tab
/// title size times the user scale.
pub fn tab_title(
    tokens: &DensityTokens,
    tab_font_override: Option<f64>,
    user_scale: f64,
    interface_scale: f64,
) -> f64 {
    match tab_font_override {
        Some(points) => metrics::scale(points, interface_scale),
        None => tab_title_size(tokens) * user_scale,
    }
}

/// One chrome type style's size.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Style {
    /// The style's name in `Typography`.
    pub name: &'static str,
    /// The point size.
    pub size: f64,
    /// `Typography.Design`.
    pub design: &'static str,
    /// The weight.
    pub weight: &'static str,
}

/// The chrome's type at one density and setting.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Typography {
    /// `Typography.userScale`.
    pub user_scale: f64,
    /// `Typography.pageScale`.
    pub page_scale: f64,
    /// Every `size(_:_:)` style, then `tabTitle` and `sidebarTitle`.
    pub styles: Vec<Style>,
    /// `TypeScale.*` (the base sizes times the user scale): `(name, size, line height)`.
    pub type_scale: Vec<(&'static str, f64, f64)>,
}

/// The chrome's type: `interface_scale` is the multiplier while Interface Size is on, else 1.
pub fn typography(
    tokens: &DensityTokens,
    chrome_font_override: Option<f64>,
    tab_font_override: Option<f64>,
    interface_scale: f64,
) -> Typography {
    let scale = user_scale(tokens, chrome_font_override, interface_scale);
    let mut styles: Vec<Style> = STYLES
        .iter()
        .map(|(name, c, cf, design, weight)| Style {
            name,
            size: style_size(tokens, *c, *cf, scale),
            design,
            weight,
        })
        .collect();
    styles.push(Style {
        name: "tabTitle",
        size: tab_title(tokens, tab_font_override, scale, interface_scale),
        design: "default",
        weight: "regular",
    });
    styles.push(Style {
        name: "sidebarTitle",
        size: sidebar_title_size(tokens) * scale,
        design: "default",
        weight: "regular",
    });
    Typography {
        user_scale: scale,
        page_scale: page_scale(tokens, chrome_font_override, interface_scale),
        styles,
        type_scale: BASE.iter().map(|(n, s, l)| (*n, s * scale, l * scale)).collect(),
    }
}
