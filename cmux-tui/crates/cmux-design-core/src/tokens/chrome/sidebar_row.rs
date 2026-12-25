//! Sidebar rows and cards (SidebarRowTokens.swift, SidebarRowTokens+HoverCard.swift,
//! SidebarHoverCardMetrics.swift; SidebarDensity and SidebarTextSize in CmuxNextDesignTokens).

use crate::tokens::density::tokens::smin;
use crate::tokens::settings::format::format_g;
use serde::{Deserialize, Serialize};

/// `SidebarDensity`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SidebarDensity {
    /// `compact`.
    #[default]
    Compact,
    /// `comfortable`.
    Comfortable,
    /// `expanded`: compact rows, comfortable hover cards and band.
    Expanded,
}

impl SidebarDensity {
    /// Every case, in Swift's order.
    pub const ALL: [SidebarDensity; 3] = [Self::Compact, Self::Comfortable, Self::Expanded];
}

/// `SidebarTextSize` (raw `default`, `large`, `larger`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SidebarTextSize {
    /// `standard` (raw `default`).
    #[default]
    #[serde(rename = "default")]
    Standard,
    /// `large`.
    Large,
    /// `larger`.
    Larger,
}

impl SidebarTextSize {
    /// Every case, in Swift's order.
    pub const ALL: [SidebarTextSize; 3] = [Self::Standard, Self::Large, Self::Larger];

    /// `textStep` (also `glyphStep`).
    pub fn text_step(self) -> f64 {
        match self {
            Self::Standard => 0.0,
            Self::Large => 1.0,
            Self::Larger => 2.0,
        }
    }

    /// `rowStep`.
    pub fn row_step(self) -> f64 {
        match self {
            Self::Standard => 0.0,
            Self::Large => 3.0,
            Self::Larger => 5.0,
        }
    }
}

/// `SidebarRowTokens.Base`: the live metrics a row reads.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Base {
    /// `Metrics.sidebarRowHeight`.
    pub row_height: f64,
    /// `Metrics.space1`.
    pub space1: f64,
    /// `Metrics.space2`.
    pub space2: f64,
    /// `Metrics.space3`.
    pub space3: f64,
    /// `Metrics.space4`.
    pub space4: f64,
    /// `Metrics.buttonCornerRadius`.
    pub corner_radius: f64,
    /// `Typography.sidebarTitle.pointSize`.
    pub body: f64,
    /// `Typography.caption.pointSize`.
    pub caption: f64,
    /// `Metrics.tokens.usesDefaultRowFill`.
    #[serde(default)]
    pub is_codex_density: bool,
    /// The density's `rowCornerRadius` token, scaled.
    #[serde(default)]
    pub row_corner_radius: Option<f64>,
}

/// `SidebarRowTokens`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarRowTokens {
    /// The sidebar's density.
    #[serde(default)]
    pub density: SidebarDensity,
    /// The sidebar's text size.
    #[serde(default)]
    pub text_size: SidebarTextSize,
    /// The live metrics.
    pub base: Base,
}

/// `SidebarCardMetrics`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarCardMetrics {
    /// `paddingX`.
    pub padding_x: f64,
    /// `paddingY`.
    pub padding_y: f64,
    /// `gap`.
    pub gap: f64,
    /// `cornerRadius`.
    pub corner_radius: f64,
    /// `titleSize`.
    pub title_size: f64,
    /// `noteSize`.
    pub note_size: f64,
    /// `buttonHeight`.
    pub button_height: f64,
    /// `buttonPaddingX`.
    pub button_padding_x: f64,
    /// `buttonRadius`.
    pub button_radius: f64,
    /// `closeSide`.
    pub close_side: f64,
}

/// `SidebarCardMetrics.cssKeys`, in order.
pub const CARD_CSS_KEYS: [&str; 10] = [
    "--cmux-sidebar-card-padding-x",
    "--cmux-sidebar-card-padding-y",
    "--cmux-sidebar-card-gap",
    "--cmux-sidebar-card-radius",
    "--cmux-sidebar-card-title",
    "--cmux-sidebar-card-note",
    "--cmux-sidebar-card-button",
    "--cmux-sidebar-card-button-padding-x",
    "--cmux-sidebar-card-button-radius",
    "--cmux-sidebar-card-close",
];

/// `SidebarCardMetrics.px`: two decimals, a whole number without a point, else `%g`, then `px`.
pub fn px(value: f64) -> String {
    let rounded = (value * 100.0).round() / 100.0;
    let text = if rounded == rounded.round() && rounded.is_finite() {
        // Swift's `Int(_:)` (in range for any CSS length).
        format!("{}", rounded as i64)
    } else {
        format_g(rounded)
    };
    text + "px"
}

impl SidebarCardMetrics {
    /// `cssVariables(pageZoom:)`: `(key, value)` in `cssKeys` order, each over the zoom.
    pub fn css_variables(&self, page_zoom: f64) -> Vec<(String, String)> {
        let zoom = crate::tokens::density::tokens::smax(page_zoom, 0.01);
        let values = [
            self.padding_x,
            self.padding_y,
            self.gap,
            self.corner_radius,
            self.title_size,
            self.note_size,
            self.button_height,
            self.button_padding_x,
            self.button_radius,
            self.close_side,
        ];
        CARD_CSS_KEYS.iter().zip(values).map(|(k, v)| ((*k).to_string(), px(v / zoom))).collect()
    }
}

/// `SidebarHoverCardMetrics`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarHoverCardMetrics {
    /// `padding`.
    pub padding: f64,
    /// `iconSide`.
    pub icon_side: f64,
    /// `titleSize`.
    pub title_size: f64,
    /// `captionSize`.
    pub caption_size: f64,
    /// `width`.
    pub width: f64,
    /// `maxWidth`.
    pub max_width: f64,
    /// `minWidth`.
    pub min_width: f64,
    /// `logWidth`.
    pub log_width: f64,
    /// `sidebarReach`.
    pub sidebar_reach: f64,
    /// `timelineMaxHeight`.
    pub timeline_max_height: f64,
    /// `logMaxHeight`.
    pub log_max_height: f64,
    /// `tabRowHeight`.
    pub tab_row_height: f64,
    /// `tabRowHeightTwoLines`.
    pub tab_row_height_two_lines: f64,
    /// `disclosureHeight`.
    pub disclosure_height: f64,
}

/// `SidebarHoverCardMetrics.textColumnInTitles`.
pub const TEXT_COLUMN_IN_TITLES: f64 = 18.0;
/// `SidebarHoverCardMetrics.maxTextColumnInTitles`.
pub const MAX_TEXT_COLUMN_IN_TITLES: f64 = 24.0;
/// `SidebarHoverCardMetrics.minTextColumnInTitles`.
pub const MIN_TEXT_COLUMN_IN_TITLES: f64 = 10.0;
/// `SidebarHoverCardMetrics.logTextColumnInTitles`.
pub const LOG_TEXT_COLUMN_IN_TITLES: f64 = 27.0;
/// `SidebarHoverCardMetrics.sidebarReachInTitles`.
pub const SIDEBAR_REACH_IN_TITLES: f64 = 10.0;
/// `SidebarHoverCardMetrics.timelineRows`.
pub const TIMELINE_ROWS: f64 = 6.0;
/// `SidebarHoverCardMetrics.logRows`.
pub const LOG_ROWS: f64 = 15.0;

impl SidebarRowTokens {
    /// `init(density:textSize:base:)`.
    pub fn new(density: SidebarDensity, text_size: SidebarTextSize, base: Base) -> Self {
        SidebarRowTokens { density, text_size, base }
    }

    /// `isComfortable`.
    pub fn is_comfortable(&self) -> bool {
        self.density == SidebarDensity::Comfortable
    }

    /// `extraHeight`.
    pub fn extra_height(&self) -> f64 {
        extra_height(self.density, self.text_size, self.base.space2)
    }

    /// `rowHeight` (also `listRowHeight`).
    pub fn row_height(&self) -> f64 {
        self.base.row_height
            + self.extra_height()
            + list_fill_gain(self.base.is_codex_density, self.density, self.base.space1)
    }

    /// `band`: Expanded's rows reach Comfortable's band.
    pub fn band(&self) -> SidebarRowTokens {
        if self.density == SidebarDensity::Expanded {
            SidebarRowTokens::new(SidebarDensity::Comfortable, self.text_size, self.base)
        } else {
            *self
        }
    }

    /// `horizontalInset`.
    pub fn horizontal_inset(&self) -> f64 {
        if self.is_comfortable() { self.base.space4 } else { self.base.space3 }
    }

    /// `matchesCodex`.
    pub fn matches_codex(&self) -> bool {
        self.base.is_codex_density && self.density == SidebarDensity::Compact
    }

    /// `rowGap` (also `listRowGap`).
    pub fn row_gap(&self) -> f64 {
        self.base.space1
    }

    /// `contentInset`.
    pub fn content_inset(&self) -> f64 {
        if self.matches_codex() { self.base.space4 } else { self.horizontal_inset() }
    }

    /// `listRowCornerRadius`: the token (at most half the row), else Chrome's 8/28 ratio.
    pub fn list_row_corner_radius(&self) -> f64 {
        let row = self.row_height();
        match self.base.row_corner_radius {
            Some(r) => smin(r, row / 2.0),
            None => (row * 8.0 / 28.0).round(),
        }
    }

    /// `titleSize`.
    pub fn title_size(&self) -> f64 {
        self.base.body + self.text_size.text_step()
    }

    /// `captionSize`.
    pub fn caption_size(&self) -> f64 {
        self.base.caption + self.text_size.text_step()
    }

    /// `card`.
    pub fn card(&self) -> SidebarCardMetrics {
        let b = &self.base;
        let padding_y = if self.is_comfortable() { b.space3 } else { b.space2 };
        let row = self.row_height();
        SidebarCardMetrics {
            padding_x: self.horizontal_inset(),
            padding_y,
            gap: if self.is_comfortable() { b.space2 } else { b.space1 },
            corner_radius: b.corner_radius + padding_y,
            title_size: self.title_size(),
            note_size: self.caption_size(),
            button_height: row - 2.0 * b.space1,
            button_padding_x: self.horizontal_inset(),
            button_radius: b.corner_radius,
            close_side: row - 2.0 * b.space2,
        }
    }

    /// `rowCSSVariables(pageZoom:)`, sorted by key (Swift's is a dictionary).
    pub fn row_css_variables(&self, page_zoom: f64) -> Vec<(String, String)> {
        let zoom = crate::tokens::density::tokens::smax(page_zoom, 0.01);
        let mut out = vec![
            ("--cmux-sidebar-row-height".to_string(), px(self.row_height() / zoom)),
            ("--cmux-sidebar-row-radius".to_string(), px(self.list_row_corner_radius() / zoom)),
            ("--cmux-sidebar-row-inset".to_string(), px(self.content_inset() / zoom)),
            ("--cmux-sidebar-row-font-size".to_string(), px(self.title_size() / zoom)),
            ("--cmux-sidebar-row-gap".to_string(), px(self.row_gap() / zoom)),
        ];
        out.sort();
        out
    }

    /// `hoverCard`: the band's own hover card.
    pub fn hover_card(&self) -> SidebarHoverCardMetrics {
        self.band().own_hover_card()
    }

    fn own_hover_card(&self) -> SidebarHoverCardMetrics {
        let padding = (self.horizontal_inset() + self.base.space1).round();
        let title = self.title_size();
        let caption = self.caption_size();
        let row = self.row_height();
        let width = |titles: f64| ((title * titles / 2.0).round() * 2.0) + 2.0 * padding;
        SidebarHoverCardMetrics {
            padding,
            icon_side: (caption + self.base.space1).round(),
            title_size: title,
            caption_size: caption,
            width: width(TEXT_COLUMN_IN_TITLES),
            max_width: width(MAX_TEXT_COLUMN_IN_TITLES),
            min_width: width(MIN_TEXT_COLUMN_IN_TITLES),
            log_width: width(LOG_TEXT_COLUMN_IN_TITLES),
            sidebar_reach: title * SIDEBAR_REACH_IN_TITLES,
            timeline_max_height: row * TIMELINE_ROWS,
            log_max_height: row * LOG_ROWS,
            tab_row_height: row,
            tab_row_height_two_lines: row + caption.floor(),
            disclosure_height: row + self.base.space1,
        }
    }
}

/// `SidebarRowTokens.extraHeight(density:textSize:space2:)`.
pub fn extra_height(density: SidebarDensity, text_size: SidebarTextSize, space2: f64) -> f64 {
    (if density == SidebarDensity::Comfortable { space2 } else { 0.0 }) + text_size.row_step()
}

/// `SidebarRowTokens.listFillGain(isCodexDensity:density:space1:)`.
pub fn list_fill_gain(is_codex_density: bool, density: SidebarDensity, space1: f64) -> f64 {
    if is_codex_density && density == SidebarDensity::Compact { space1 } else { 0.0 }
}
