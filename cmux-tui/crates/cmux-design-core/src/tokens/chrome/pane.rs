//! `PaneChromeMetrics` (PaneChromeMetrics.swift): a pane's tab strip, its pill and the card top
//! that centers the pill on the top row's line; plus the tab icon's even leading inset, the strip
//! end gap and the trailing control column (Metrics.swift, Metrics+PaneTrailingColumn.swift).

use crate::tokens::density::tokens::{smax, smin};
use serde::{Deserialize, Serialize};

/// `PaneChromeMetrics.terminalTextInset` (`Metrics.space2`).
pub const TERMINAL_TEXT_INSET: f64 = 4.0;

/// `PaneChromeMetrics`: the strip and tab heights and the strip's top outset.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PaneChromeMetrics {
    /// The tab strip's height.
    pub strip_height: f64,
    /// A tab pill's height.
    pub tab_height: f64,
    /// The pane padding above the strip (never negative once built with [`PaneChromeMetrics::new`]).
    pub pane_padding: f64,
    /// The pane draws a border (the pill sits flush to the leading edge).
    #[serde(default)]
    pub outlined_content: bool,
}

/// `PaneChromeMetrics.snap`: the nearest device pixel.
pub fn snap(value: f64, scale: f64) -> f64 {
    let s = smax(scale, 1.0);
    (value * s).round() / s
}

/// `PaneChromeMetrics.snapDown`: the device pixel at or below (a 0.0001 nudge for float error).
pub fn snap_down(value: f64, scale: f64) -> f64 {
    let s = smax(scale, 1.0);
    (value * s + 0.0001).floor() / s
}

impl PaneChromeMetrics {
    /// `init`: clamps the padding to 0 and up.
    pub fn new(
        strip_height: f64,
        tab_height: f64,
        pane_padding: f64,
        outlined_content: bool,
    ) -> Self {
        PaneChromeMetrics {
            strip_height,
            tab_height,
            pane_padding: smax(0.0, pane_padding),
            outlined_content,
        }
    }

    /// The request's metrics with the init clamp applied.
    pub fn clamped(self) -> Self {
        Self::new(self.strip_height, self.tab_height, self.pane_padding, self.outlined_content)
    }

    /// `pillLeading(scale:)`: 0 under a border, else the pill's top gap.
    pub fn pill_leading(&self, scale: f64) -> f64 {
        if self.outlined_content { 0.0 } else { self.pill_top(scale) }
    }

    /// `pillTop(scale:)`: the gap above the pill with the padding taken from the strip.
    pub fn pill_top(&self, scale: f64) -> f64 {
        let padding = snap(self.pane_padding, scale);
        smax(0.0, snap_down((self.strip_height - self.tab_height - padding) / 2.0, scale))
    }

    /// `tabGap(scale:)`: the padding plus the pill's top gap.
    pub fn tab_gap(&self, scale: f64) -> f64 {
        snap(self.pane_padding, scale) + self.pill_top(scale)
    }

    /// `resolvedStripHeight(scale:)`.
    pub fn resolved_strip_height(&self, scale: f64) -> f64 {
        self.pill_top(scale) + self.tab_height + self.tab_gap(scale)
    }

    /// `pillTop(stripTop:rim:scale:)`: the pill's gap in a strip whose top is `strip_top` down.
    pub fn pill_top_at(&self, strip_top: f64, rim: f64, scale: f64) -> f64 {
        let room = self.strip_height - self.tab_height;
        if room <= 0.0 {
            return 0.0;
        }
        smin(
            smax(0.0, snap_down((room - (smax(0.0, strip_top) - smax(0.0, rim))) / 2.0, scale)),
            room,
        )
    }

    /// `topRowPillCenter(cardTop:rim:scale:)`.
    pub fn top_row_pill_center(&self, card_top: f64, rim: f64, scale: f64) -> f64 {
        let strip_top = card_top + snap(self.pane_padding, scale);
        strip_top + self.pill_top_at(strip_top, rim, scale) + self.tab_height / 2.0
    }

    /// `cardTop(centeringPillOn:rim:scale:)`: the card top whose pill centers on `center_y`.
    pub fn card_top(&self, center_y: f64, rim: f64, scale: f64) -> f64 {
        let rim = smax(0.0, rim);
        if rim != 0.0 {
            return rim + self.card_top(center_y - rim, 0.0, scale);
        }
        let padding = snap(self.pane_padding, scale);
        let want = 2.0 * center_y - self.strip_height - padding;
        if want <= 0.0 {
            return 0.0;
        }
        let room = self.strip_height - self.tab_height - padding;
        if room <= 0.0 {
            return 0.0;
        }
        let pill = snap_down(smin(smax(0.0, (room - want) / 2.0), room / 2.0), scale);
        room - 2.0 * pill
    }

    /// `cardTopKeepingStripCentering(centeringPillOn:scale:)`.
    pub fn card_top_keeping_strip_centering(&self, center_y: f64, scale: f64) -> f64 {
        smax(
            0.0,
            snap_down(
                center_y
                    - snap(self.pane_padding, scale)
                    - self.pill_top(scale)
                    - self.tab_height / 2.0,
                scale,
            ),
        )
    }

    /// `evenSplitCardTop(_:within:rim:scale:)`: one device pixel up or down (within
    /// `lower...upper`) when the room left is odd, so the gaps above and below the pill match.
    pub fn even_split_card_top(
        &self,
        card_top: f64,
        lower: f64,
        upper: f64,
        rim: f64,
        scale: f64,
    ) -> f64 {
        let s = smax(scale, 1.0);
        let room = self.strip_height
            - self.tab_height
            - snap(self.pane_padding, scale)
            - (card_top - smax(0.0, rim));
        if room <= 0.0 || ((room * s).round() as i64) % 2 == 0 {
            return card_top;
        }
        if card_top + 1.0 / s <= upper {
            return card_top + 1.0 / s;
        }
        if card_top - 1.0 / s >= lower {
            return card_top - 1.0 / s;
        }
        card_top
    }
}

/// `PaneChromeMetrics.current`'s inputs: `Metrics.tabStripHeight`, `Metrics.tabHeight`,
/// `Metrics.stripTopOutset` (0 under floating panes, else the pane padding) and the pane border.
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CurrentInputs {
    /// `Metrics.tabStripHeight`.
    pub tab_strip_height: f64,
    /// `Metrics.tabHeight`.
    pub tab_height: f64,
    /// `Metrics.panePadding`.
    pub pane_padding: f64,
    /// `Metrics.floatingPanes`.
    #[serde(default)]
    pub floating_panes: bool,
    /// `Metrics.paneBorder != .none`.
    #[serde(default)]
    pub pane_border: bool,
}

/// `Metrics.stripTopOutset`: 0 under floating panes, else the pane padding.
pub fn strip_top_outset(pane_padding: f64, floating_panes: bool) -> f64 {
    if floating_panes { 0.0 } else { pane_padding }
}

/// `PaneChromeMetrics.current` from live inputs.
pub fn current(inputs: &CurrentInputs) -> PaneChromeMetrics {
    PaneChromeMetrics::new(
        inputs.tab_strip_height,
        inputs.tab_height,
        strip_top_outset(inputs.pane_padding, inputs.floating_panes),
        inputs.pane_border,
    )
}

/// `Metrics.evenIconLeadingInset(rowHeight:iconSize:scale:)`: the icon's ink as far from the
/// pill's leading edge as from its top and bottom (the ink is the 14/16 of the frame's middle).
pub fn even_icon_leading_inset(row_height: f64, icon_size: f64, scale: f64) -> f64 {
    let px = smax(scale, 1.0);
    smax(0.0, (((row_height - icon_size) / 2.0 + icon_size / 16.0) * px).round() / px)
}

/// `Metrics.tabStripEndGap`: the chrome inset under a corner padding or set corner radius, else
/// the `tabStripEndGap` token, else the 2x pill top.
pub fn tab_strip_end_gap(
    corner_padding_or_radius_set: bool,
    pane_chrome_inset: f64,
    end_gap_token: Option<f64>,
    pill_top_2x: f64,
) -> f64 {
    if corner_padding_or_radius_set {
        return pane_chrome_inset;
    }
    end_gap_token.unwrap_or(pill_top_2x)
}

/// `Metrics.paneTrailingControlCenter` (Metrics+PaneTrailingColumn.swift): the trailing
/// control's center from the pane's trailing edge, a tab-height square.
pub fn trailing_control_center(
    pane_chrome_inset: f64,
    tab_strip_height: f64,
    tab_height: f64,
) -> f64 {
    let side = tab_height;
    smax(
        pane_chrome_inset + side / 2.0,
        smax(0.0, ((tab_strip_height - side) / 2.0).round()) + side / 2.0,
    )
}
