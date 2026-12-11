//! Tab and window corners (TabCornerRadius.swift, Metrics.swift's Shape section): the window's
//! standard radius, the card a tab strip sits on, the tab pill's radius, the pane radius and the
//! item and chip radii.

use crate::tokens::corner_flush::{ConcentricCorners, Size};
use crate::tokens::density::tokens::smin;
use crate::tokens::metrics::{chrome_row_corner_radius, scale};
use serde::Deserialize;

/// `Metrics.standardWindowCornerRadius(macOSMajor:)`: 16 from macOS 26, else 10.
pub fn standard_window_corner_radius(macos_major: i64) -> f64 {
    if macos_major >= 26 { 16.0 } else { 10.0 }
}

/// `Metrics.drawnWindowCornerRadius(reported:macOSMajor:)`: the reported radius from macOS 26,
/// else the standard one.
pub fn drawn_window_corner_radius(reported: Option<f64>, macos_major: i64) -> f64 {
    match reported {
        Some(r) if macos_major >= 26 => r,
        _ => standard_window_corner_radius(macos_major),
    }
}

/// `Metrics.paneCornerRadius`: 0 for an unpadded, unbordered pane, else the floating radius
/// under floating panes, else the one corner radius.
pub fn pane_corner_radius(
    pane_padding: f64,
    pane_border: bool,
    floating_panes: bool,
    floating_pane_corner_radius: f64,
    corner_radius: f64,
) -> f64 {
    if pane_padding == 0.0 && !pane_border {
        return 0.0;
    }
    if floating_panes { floating_pane_corner_radius } else { corner_radius }
}

/// `Metrics.tabStripCardRadius`'s inputs.
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CardRadiusInputs {
    /// `Metrics.floatingPanes`.
    #[serde(default)]
    pub floating_panes: bool,
    /// `Metrics.paneCornerRadius`.
    #[serde(default)]
    pub pane_corner_radius: f64,
    /// `Metrics.mainPaneCurved`.
    #[serde(default)]
    pub main_pane_curved: bool,
    /// `Metrics.paneBorder != .none`.
    #[serde(default)]
    pub pane_border: bool,
    /// `Metrics.mainPaneCornerRadius(windowCornerRadius: standardWindowCornerRadius)`.
    #[serde(default)]
    pub main_pane_corner_radius: f64,
}

/// `Metrics.tabStripCardRadius`: the rounded card a strip's tabs nest in, if any.
pub fn tab_strip_card_radius(i: &CardRadiusInputs) -> Option<f64> {
    if i.floating_panes {
        return (i.pane_corner_radius > 0.0).then_some(i.pane_corner_radius);
    }
    if !i.main_pane_curved || i.pane_border {
        return None;
    }
    (i.main_pane_corner_radius > 0.0).then_some(i.main_pane_corner_radius)
}

/// `Metrics.chromeTabCornerRadius`: the `tabCornerRadius` token, else the chrome row ratio.
pub fn chrome_tab_corner_radius(tab_corner_radius_token: Option<f64>, tab_height: f64) -> f64 {
    tab_corner_radius_token.unwrap_or_else(|| chrome_row_corner_radius(tab_height))
}

/// `Metrics.tabCornerRadius`'s inputs.
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TabCornerInputs {
    /// `Metrics.tabHeight`.
    pub tab_height: f64,
    /// `Metrics.usesChromeRowCorner`.
    #[serde(default)]
    pub uses_chrome_row_corner: bool,
    /// The density's `tabCornerRadius` token.
    #[serde(default)]
    pub tab_corner_radius_token: Option<f64>,
    /// `Metrics.cornerRadius` (`corners.outer`).
    pub corner_radius: f64,
    /// `Metrics.tabStripCardInset` (`PaneChromeMetrics.current.tabGap(scale: 2)`, also `cornerPadding`).
    pub tab_strip_card_inset: f64,
    /// `Metrics.tabStripCardRadius`.
    #[serde(default)]
    pub tab_strip_card_radius: Option<f64>,
}

/// `Metrics.tabCornerRadius`: Chrome's ratio under the chrome row corner, else the card's
/// radius nested by the card inset; either fits the tab square.
pub fn tab_corner_radius(i: &TabCornerInputs) -> f64 {
    let corners = ConcentricCorners::new(i.corner_radius, i.tab_strip_card_inset);
    let square = Size { width: i.tab_height, height: i.tab_height };
    if i.uses_chrome_row_corner {
        return corners.radius_fitting(
            square,
            chrome_tab_corner_radius(i.tab_corner_radius_token, i.tab_height),
        );
    }
    let outer = i.tab_strip_card_radius.unwrap_or(corners.outer);
    corners.radius_fitting(square, corners.nested(outer, i.tab_strip_card_inset))
}

/// `Metrics.legacyRadius(_:token:)`: the settings override, else the density token, scaled.
pub fn legacy_radius(
    override_value: Option<f64>,
    token: Option<f64>,
    interface_scale: f64,
) -> Option<f64> {
    override_value.or(token).map(|v| scale(v, interface_scale))
}

/// `Metrics.panelCornerRadius`: the `panelCornerRadius` override or token, else the outer radius.
pub fn panel_corner_radius(legacy: Option<f64>, corner_radius: f64, corner_padding: f64) -> f64 {
    legacy.unwrap_or_else(|| ConcentricCorners::new(corner_radius, corner_padding).outer)
}

/// `Metrics.itemCornerRadius`: the `itemCornerRadius` token (scaled), else two levels in.
pub fn item_corner_radius(legacy: Option<f64>, corner_radius: f64, corner_padding: f64) -> f64 {
    legacy.unwrap_or_else(|| ConcentricCorners::new(corner_radius, corner_padding).radius(2))
}

/// `Metrics.chipCornerRadius(height:)`: the item radius, at most a quarter of the height (floored).
pub fn chip_corner_radius(item_corner_radius: f64, height: f64) -> f64 {
    smin(item_corner_radius, (height / 4.0).floor())
}

/// `Metrics.heliumTabCornerRadius`.
pub const HELIUM_TAB_CORNER_RADIUS: f64 = 8.0;
