//! Small looks: the sign-in button (SignInButtonMetrics.swift), the thin scroller's track
//! (ThinScrollerTrack.swift) and the chrome look enums (GooeyTabs, HomeCardStyle, TitleAreaTone,
//! ToolbarButtonStyle).

use crate::tokens::density::DensityTokens;
use crate::tokens::density::tokens::{smax, smin};
use serde::{Deserialize, Serialize};

/// `SignInButtonMetrics`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SignInButtonMetrics {
    /// `height`.
    pub height: f64,
    /// `paddingX`.
    pub padding_x: f64,
    /// `cornerRadius`.
    pub corner_radius: f64,
    /// `textSize`.
    pub text_size: f64,
}

impl SignInButtonMetrics {
    /// `init(density:cornerRadius:scale:)`.
    pub fn new(density: &DensityTokens, corner_radius: f64, scale: f64) -> Self {
        SignInButtonMetrics {
            height: (density.resolve(24.0, 30.0, Some("controlHeight")) * scale).round(),
            padding_x: (density.space(10.0) * scale).round(),
            corner_radius,
            text_size: density.text_size(12.0, 13.0) * scale,
        }
    }
}

/// `ThinScrollerTrack.Part`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TrackPart {
    /// Before the knob.
    Before,
    /// On the knob.
    Knob,
    /// After the knob.
    After,
}

/// `ThinScrollerTrack`: a scroller's slot and knob on one axis.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThinScrollerTrack {
    /// `slotStart`.
    pub slot_start: f64,
    /// `slotLength`.
    pub slot_length: f64,
    /// `knobStart`.
    pub knob_start: f64,
    /// `knobLength`.
    pub knob_length: f64,
}

impl ThinScrollerTrack {
    /// `travel`: how far the knob can move.
    pub fn travel(&self) -> f64 {
        smax(0.0, self.slot_length - self.knob_length)
    }

    /// `part(at:)`.
    pub fn part(&self, position: f64) -> TrackPart {
        if position < self.knob_start {
            return TrackPart::Before;
        }
        if position < self.knob_start + self.knob_length {
            TrackPart::Knob
        } else {
            TrackPart::After
        }
    }

    /// `value(knobStart:)`: the scroll fraction with the knob starting at `knob_start`.
    pub fn value(&self, knob_start: f64) -> f64 {
        let travel = self.travel();
        if travel <= 0.0 {
            return 0.0;
        }
        smin(smax((knob_start - self.slot_start) / travel, 0.0), 1.0)
    }

    /// `value(centeredAt:)`: the fraction with the knob centered on `position`.
    pub fn value_centered(&self, position: f64) -> f64 {
        self.value(position - self.knob_length / 2.0)
    }
}

/// `GooeyTabs`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GooeyTabs {
    /// `off`.
    #[default]
    Off,
    /// `subtle`.
    Subtle,
    /// `full`.
    Full,
}

impl GooeyTabs {
    /// Every case.
    pub const ALL: [GooeyTabs; 3] = [Self::Off, Self::Subtle, Self::Full];

    /// `isOn`.
    pub fn is_on(self) -> bool {
        self != Self::Off
    }
}

/// `HomeCardStyle`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HomeCardStyle {
    /// `standard`.
    #[default]
    Standard,
    /// `flat`.
    Flat,
    /// `raised`.
    Raised,
    /// `glass`.
    Glass,
}

impl HomeCardStyle {
    /// Every case.
    pub const ALL: [HomeCardStyle; 4] = [Self::Standard, Self::Flat, Self::Raised, Self::Glass];
}

/// `TitleAreaTone`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TitleAreaTone {
    /// `oneColor`.
    #[default]
    OneColor,
    /// `subtleTone`.
    SubtleTone,
}

impl TitleAreaTone {
    /// Every case.
    pub const ALL: [TitleAreaTone; 2] = [Self::OneColor, Self::SubtleTone];
    /// `subtleShare`.
    pub const SUBTLE_SHARE: f64 = 0.5;
}

/// `DesignSettings.effectiveTitleAreaTone`: the subtle tone under gooey tabs, else the setting.
pub fn effective_title_area_tone(tone: TitleAreaTone, gooey: GooeyTabs) -> TitleAreaTone {
    if gooey.is_on() { TitleAreaTone::SubtleTone } else { tone }
}

/// `ToolbarButtonStyle`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ToolbarButtonStyle {
    /// `standard`.
    #[default]
    Standard,
    /// `plain`.
    Plain,
    /// `grouped`.
    Grouped,
    /// `glass`.
    Glass,
}

impl ToolbarButtonStyle {
    /// Every case.
    pub const ALL: [ToolbarButtonStyle; 4] =
        [Self::Standard, Self::Plain, Self::Grouped, Self::Glass];

    /// `drawsGroup`.
    pub fn draws_group(self) -> bool {
        matches!(self, Self::Grouped | Self::Glass)
    }

    /// `hoverStyle`: none for standard, else `glyph` (`ChromeHoverStyle.glyph`).
    pub fn hover_style(self) -> Option<&'static str> {
        if self == Self::Standard { None } else { Some("glyph") }
    }
}
