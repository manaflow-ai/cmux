//! `MetricKey` (DesignSettings.swift): the `appearance.metrics.*` overrides, their allowed
//! ranges and the clamps `setOverride`, `clampedUIScale` and `clampedInterfaceScale` apply.

use crate::tokens::density::tokens::{smax, smin};

/// `MetricKey.allCases`, in Swift's order, each with `allowedRange(_:)`.
pub const METRIC_KEYS: [(&str, f64, f64); 28] = [
    ("sidebarWidth", 160.0, 420.0),
    ("sidebarRowHeight", 20.0, 48.0),
    ("spaceButtonSpacing", 18.0, 48.0),
    ("tabStripHeight", 22.0, 44.0),
    ("tabMaxWidth", 120.0, 320.0),
    ("tabMinActiveWidth", 32.0, 200.0),
    ("tabMinInactiveWidth", 16.0, 120.0),
    ("tabPinnedWidth", 24.0, 120.0),
    ("paletteRowHeight", 26.0, 48.0),
    ("columnGap", 0.0, 24.0),
    ("dividerThickness", 0.0, 6.0),
    ("dividerHitWidth", 1.0, 24.0),
    ("panelCornerRadius", 0.0, 20.0),
    ("chromeFontSize", 10.0, 20.0),
    ("tabFontSize", 10.0, 18.0),
    ("titlebarHeight", 24.0, 56.0),
    ("sidebarRowInset", 0.0, 24.0),
    ("sidebarRowPadding", 0.0, 24.0),
    ("sidebarRowGap", 0.0, 12.0),
    ("sidebarRowHeightWithSubtitle", 28.0, 96.0),
    ("toolbarButtonSize", 16.0, 40.0),
    ("toolbarButtonGap", 0.0, 16.0),
    ("toolbarButtonCornerRadius", 0.0, 20.0),
    ("toolbarButtonActiveFill", 0.0, 0.4),
    ("headerDivider", 0.0, 1.0),
    ("spacingScale", 0.5, 2.0),
    ("composerPadding", 0.0, 24.0),
    ("composerMinHeight", 32.0, 160.0),
];

/// `DesignSettings.allowedRange(_:)`; `None` for a name that is no `MetricKey`.
pub fn allowed_range(key: &str) -> Option<(f64, f64)> {
    METRIC_KEYS.iter().find(|(k, _, _)| *k == key).map(|(_, lo, hi)| (*lo, *hi))
}

/// `setOverride(_:_:)`'s stored value: `None` clears, else clamped into the key's range.
/// `None` too for an unknown key (Swift's `MetricKey` would not decode it).
pub fn clamp_override(key: &str, value: Option<f64>) -> Option<f64> {
    let (lo, hi) = allowed_range(key)?;
    value.map(|v| smin(smax(v, lo), hi))
}

/// `DesignSettings.clampedUIScale(_:)`: 0.25 through 5.
pub fn clamped_ui_scale(value: f64) -> f64 {
    smin(smax(value, 0.25), 5.0)
}

/// `DesignSettings.clampedInterfaceScale(_:)`: 0.9 through 1.25.
pub fn clamped_interface_scale(value: f64) -> f64 {
    smin(smax(value, 0.9), 1.25)
}
