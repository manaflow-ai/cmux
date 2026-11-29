//! Status indicators: ports the logic of CmuxNextDesign/StatusIndicator and
//! CmuxNextDesignTokens/StatusIndicator. The state a row, tab or line shows, the plan it draws
//! (glyph, loop, tint) in every icon set, the static glyphs, the spinner clock and braille cell
//! math, the marks' drawing commands, the config and colors a layer reads, and the labels.
//! Layers, relayout and activation cost stay in Swift.

pub mod appearance;
pub mod icon_set;
pub mod mark;
pub mod mark_art;
pub mod plan;
pub mod spinner;
pub mod static_glyph;
pub mod static_glyph_table;

use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// `StatusBlockedKind` (StatusBlockedKind.swift): why a wait needs you.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BlockedKind {
    Permission,
    Question,
    Auth,
}

impl BlockedKind {
    pub const ALL: [BlockedKind; 3] =
        [BlockedKind::Permission, BlockedKind::Question, BlockedKind::Auth];
}

/// `StatusIndicatorState` (StatusIndicatorState.swift lines 3-50). On the wire
/// `{"state":"busy","progress":0.5}`, `{"state":"waiting","kind":"permission"}`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "camelCase")]
pub enum State {
    Idle,
    Busy {
        #[serde(default)]
        progress: Option<f64>,
    },
    Paused {
        #[serde(default)]
        progress: Option<f64>,
    },
    Working {
        #[serde(default)]
        progress: Option<f64>,
    },
    Waiting {
        #[serde(default)]
        kind: Option<BlockedKind>,
    },
    Error,
    Success,
}

impl State {
    /// `.busy`, `.working`, `.waiting`: no progress, no kind.
    pub const BUSY: State = State::Busy { progress: None };
    pub const WORKING: State = State::Working { progress: None };
    pub const WAITING: State = State::Waiting { kind: None };

    /// `blockedKind`.
    pub fn blocked_kind(&self) -> Option<BlockedKind> {
        match self {
            State::Waiting { kind } => *kind,
            _ => None,
        }
    }

    /// `isVisible`: anything but idle.
    pub fn is_visible(&self) -> bool {
        *self != State::Idle
    }

    /// `isLoading`: busy or paused.
    pub fn is_loading(&self) -> bool {
        matches!(self, State::Busy { .. } | State::Paused { .. })
    }

    /// `isWorking`.
    pub fn is_working(&self) -> bool {
        matches!(self, State::Working { .. })
    }

    /// `replacesTabIcon`.
    pub fn replaces_tab_icon(&self) -> bool {
        self.is_loading() || self.is_working()
    }

    /// `progress`: busy, paused or working's progress clamped to 0...1; nil when unset or not
    /// finite.
    pub fn progress(&self) -> Option<f64> {
        match self {
            State::Busy { progress } | State::Paused { progress } | State::Working { progress } => {
                let value = (*progress)?;
                if !value.is_finite() {
                    return None;
                }
                Some(value.max(0.0).min(1.0))
            }
            _ => None,
        }
    }

    /// `shortLabel` (StatusIndicatorState+Label.swift lines 5-23): the words beside the mark;
    /// nil for idle.
    pub fn short_label(&self) -> Option<&'static str> {
        Some(match self {
            State::Idle => return None,
            State::Working { .. } => "Working",
            State::Busy { .. } => "Loading",
            State::Paused { .. } => "Paused",
            State::Waiting { kind } => match kind {
                Some(BlockedKind::Permission) => "Needs permission",
                Some(BlockedKind::Question) => "Question",
                Some(BlockedKind::Auth) => "Sign-in needed",
                None => "Waiting",
            },
            State::Error => "Error",
            State::Success => "Done",
        })
    }
}

/// `StatusIndicatorStyle` (StatusIndicatorState.swift lines 52-58): loading's look.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Style {
    #[default]
    Arc,
    Native,
    Dot,
    Braille,
    None,
}

impl Style {
    pub const ALL: [Style; 5] =
        [Style::Arc, Style::Native, Style::Dot, Style::Braille, Style::None];

    pub fn raw(self) -> &'static str {
        match self {
            Style::Arc => "arc",
            Style::Native => "native",
            Style::Dot => "dot",
            Style::Braille => "braille",
            Style::None => "none",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Style> {
        Style::ALL.into_iter().find(|s| s.raw() == raw)
    }
}

/// `StatusIndicatorAnimation` (StatusIndicatorAnimation.swift): the Animated or Static setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AnimationSetting {
    #[default]
    Animated,
    Static,
}

impl AnimationSetting {
    pub const ALL: [AnimationSetting; 2] = [AnimationSetting::Animated, AnimationSetting::Static];

    pub fn raw(self) -> &'static str {
        match self {
            AnimationSetting::Animated => "animated",
            AnimationSetting::Static => "static",
        }
    }

    pub fn from_raw(raw: &str) -> Option<AnimationSetting> {
        AnimationSetting::ALL.into_iter().find(|s| s.raw() == raw)
    }
}

/// Runs `status.NAME`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "plan" => plan::op_plan(request),
        "plan_still" => plan::op_plan_still(request),
        "working_look" => plan::op_working_look(request),
        "icon_set" => icon_set::op(request),
        "static_glyph" => static_glyph::op(request),
        "label" => op_label(request),
        "spinner_frame" => spinner::op(request),
        "mark_art" => mark_art::op(request),
        "appearance" => appearance::op(request),
        _ => Err(OpError::Unknown),
    }
}

#[derive(Deserialize)]
struct LabelRequest {
    state: State,
}

/// `status.label`: `{"state":{..}}` gives the state's short label and its flags.
fn op_label(request: &Value) -> OpResult {
    let LabelRequest { state } = parse(request)?;
    reply(&json!({
        "label": state.short_label(),
        "isVisible": state.is_visible(),
        "isLoading": state.is_loading(),
        "isWorking": state.is_working(),
        "replacesTabIcon": state.replaces_tab_icon(),
        "progress": state.progress(),
        "blockedKind": state.blocked_kind(),
    }))
}
