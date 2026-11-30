//! `StatusIconSet` (CmuxNextDesign/StatusIndicator/StatusIconSet.swift): the marks for agent
//! working, blocked, done and error everywhere.

use super::mark::{Container, Figure, StatusMark};
use super::plan::{Glyph, Plan, Tint};
use super::static_glyph_table::StaticStatusGlyph;
use super::{BlockedKind, State};
use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The icon sets, in `allCases` order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum IconSet {
    #[default]
    Current,
    Shapes,
    Rings,
    Badges,
    Bars,
    Pips,
    Signs,
    Letters,
    Symbols,
    SymbolsOutline,
    Still,
    Codex,
    StillDots,
    StillPictograms,
}

/// `StatusIconSet.tunable`'s key (line 56).
pub const TUNABLE_KEY: &str = "status.iconSet";
/// `StatusIconSet.tunable`'s default (line 58).
pub const DEFAULT: IconSet = IconSet::Codex;

impl IconSet {
    pub const ALL: [IconSet; 14] = [
        IconSet::Current,
        IconSet::Shapes,
        IconSet::Rings,
        IconSet::Badges,
        IconSet::Bars,
        IconSet::Pips,
        IconSet::Signs,
        IconSet::Letters,
        IconSet::Symbols,
        IconSet::SymbolsOutline,
        IconSet::Still,
        IconSet::Codex,
        IconSet::StillDots,
        IconSet::StillPictograms,
    ];

    /// The raw value.
    pub fn raw(self) -> &'static str {
        match self {
            IconSet::Current => "current",
            IconSet::Shapes => "shapes",
            IconSet::Rings => "rings",
            IconSet::Badges => "badges",
            IconSet::Bars => "bars",
            IconSet::Pips => "pips",
            IconSet::Signs => "signs",
            IconSet::Letters => "letters",
            IconSet::Symbols => "symbols",
            IconSet::SymbolsOutline => "symbolsOutline",
            IconSet::Still => "still",
            IconSet::Codex => "codex",
            IconSet::StillDots => "stillDots",
            IconSet::StillPictograms => "stillPictograms",
        }
    }

    /// `init?(rawValue:)`.
    pub fn from_raw(raw: &str) -> Option<IconSet> {
        IconSet::ALL.into_iter().find(|s| s.raw() == raw)
    }

    /// `resolved(setting:in:)` (lines 62-64): the debug override, else the setting, else codex.
    pub fn resolved(setting: Option<&str>, debug_override: Option<IconSet>) -> IconSet {
        debug_override.or_else(|| setting.and_then(IconSet::from_raw)).unwrap_or(DEFAULT)
    }

    /// `isDebugOnly` (line 68): offered in Debug Settings only, never in the settings file.
    pub fn is_debug_only(self) -> bool {
        matches!(self, IconSet::StillDots | IconSet::StillPictograms)
    }

    /// `isStatic` (line 228): the sets that never animate.
    pub fn is_static(self) -> bool {
        matches!(self, IconSet::Still | IconSet::StillDots | IconSet::StillPictograms)
    }

    /// `tunableTitle` (lines 70-87).
    pub fn title(self) -> &'static str {
        match self {
            IconSet::Current => "Dots (original)",
            IconSet::Shapes => "Shapes",
            IconSet::Rings => "Rings",
            IconSet::Badges => "Badges",
            IconSet::Bars => "Pulse Bars",
            IconSet::Pips => "Minimal Pips",
            IconSet::Signs => "Signs",
            IconSet::Letters => "Letters",
            IconSet::Symbols => "Symbols",
            IconSet::SymbolsOutline => "Outlined Symbols",
            IconSet::Still => "Static",
            IconSet::Codex => "Codex-like",
            IconSet::StillDots => "Static Dots",
            IconSet::StillPictograms => "Static Pictograms",
        }
    }

    /// `summary` (lines 90-107).
    pub fn summary(self) -> &'static str {
        match self {
            IconSet::Current => {
                "Working dots, still attention dot for every blocked kind, danger dot, check."
            }
            IconSet::Shapes => {
                "Raised hand, ? bubble, key, ! for plain blocked, check, x in a ring; a spinner for work."
            }
            IconSet::Rings => {
                "Outlined rings with !, ?, key inside; empty ring for plain blocked; filled disc for done."
            }
            IconSet::Badges => "Filled discs with !, ?, key, check, x cut out; a spinner for work.",
            IconSet::Bars => "Three waving bars for work; bare !, ?, key, dot, check, x.",
            IconSet::Pips => {
                "Small pips: filled for permission, hollow for question, a diamond for auth; a spinner for work."
            }
            IconSet::Signs => {
                "Warning triangles with !, ?, key; outlined for plain blocked; an x octagon for error."
            }
            IconSet::Letters => "P, Q, A and ! cut out of rounded squares; check and x squares.",
            IconSet::Symbols => {
                "SF Symbols, filled: hand.raised, questionmark.bubble, key, exclamationmark.circle, checkmark.circle, xmark.octagon; a spinner for work."
            }
            IconSet::SymbolsOutline => "SF Symbols, outlined, and a spinner for work.",
            IconSet::Still => {
                "Static glyphs, never animated: half-filled ring, attention dot, shield, check disc, ! diamond."
            }
            IconSet::Codex => {
                "Codex's sidebar: a grey spinner (a still ring under Reduce Motion), blue done dot, attention dot for a wait, muted line shield for permission, red line i."
            }
            IconSet::StillDots => {
                "Static dots, never animated: half-filled dot, ringed dot, dot with a bar, check or x cut out."
            }
            IconSet::StillPictograms => {
                "Static pictograms, never animated: hourglass, chat bubble, padlock, check, warning triangle."
            }
        }
    }

    /// `plan(for:)` (lines 111-140): the set's plan for a state; nil falls back to the style's
    /// plan (`StatusIndicatorPlan.staticPlan`).
    pub fn plan(self, state: State) -> Option<Plan> {
        if self == IconSet::Current {
            return None;
        }
        if self.is_static() {
            if state == State::Idle || (state.is_working() && state.progress().is_some()) {
                return None;
            }
            return self.static_glyph(state).map(StaticStatusGlyph::plan);
        }
        if self == IconSet::Codex {
            return self.codex_plan(state);
        }
        match state {
            State::Working { .. } if state.progress().is_none() => {
                if self == IconSet::Bars {
                    return Some(Plan::new(
                        Glyph::Bars,
                        Some(super::plan::Animation::Wave),
                        Tint::Accent,
                    ));
                }
                if self == IconSet::Signs {
                    return Some(Plan::new(
                        Glyph::Dots,
                        Some(super::plan::Animation::Wave),
                        Tint::Accent,
                    ));
                }
                Some(Plan::working(Tint::Loading))
            }
            State::Waiting { kind } => {
                if self == IconSet::Bars && kind.is_none() {
                    return Some(Plan::new(Glyph::Dot, None, Tint::Attention));
                }
                Some(Plan::new(Glyph::mark(self.blocked_mark(kind)), None, Tint::Attention))
            }
            State::Success => {
                if self == IconSet::Bars || self == IconSet::Signs {
                    return Some(Plan::new(Glyph::Check, None, Tint::Success));
                }
                Some(Plan::new(Glyph::mark(self.done_mark()), None, Tint::Success))
            }
            State::Error => Some(Plan::new(Glyph::mark(self.error_mark()), None, Tint::Danger)),
            State::Idle | State::Busy { .. } | State::Paused { .. } | State::Working { .. } => None,
        }
    }

    /// `blockedMark` (lines 142-186).
    pub fn blocked_mark(self, kind: Option<BlockedKind>) -> StatusMark {
        use BlockedKind::*;
        match self {
            IconSet::Current | IconSet::Shapes => StatusMark::glyph(match kind {
                Some(Permission) => Figure::Hand,
                Some(Question) => Figure::BubbleQuestion,
                Some(Auth) => Figure::Key,
                None => Figure::Exclamation,
            }),
            IconSet::Rings => StatusMark::outline(Container::Circle, figure(kind)),
            IconSet::Badges => {
                StatusMark::badge(Container::Circle, Some(figure(kind).unwrap_or(Figure::Dot)))
            }
            IconSet::Bars => StatusMark::glyph(figure(kind).unwrap_or(Figure::Dot)),
            IconSet::Pips => StatusMark::glyph(match kind {
                Some(Permission) | None => Figure::Pip,
                Some(Question) => Figure::HollowPip,
                Some(Auth) => Figure::Diamond,
            }),
            IconSet::Signs => match kind {
                None => StatusMark::outline(Container::Triangle, Some(Figure::Exclamation)),
                Some(_) => StatusMark::badge(Container::Triangle, figure(kind)),
            },
            IconSet::Letters => StatusMark::letter(match kind {
                Some(Permission) => "P",
                Some(Question) => "Q",
                Some(Auth) => "A",
                None => "!",
            }),
            IconSet::Symbols => StatusMark::symbol(match kind {
                Some(Permission) => "hand.raised.fill",
                Some(Question) => "questionmark.bubble.fill",
                Some(Auth) => "key.fill",
                None => "exclamationmark.circle.fill",
            }),
            IconSet::SymbolsOutline => StatusMark::symbol(match kind {
                Some(Permission) => "hand.raised",
                Some(Question) => "questionmark.bubble",
                Some(Auth) => "key",
                None => "exclamationmark.circle",
            }),
            IconSet::Still | IconSet::StillDots | IconSet::StillPictograms => StatusMark::vector(
                self.static_glyph(State::Waiting { kind }).unwrap_or(StaticStatusGlyph::Waiting),
            ),
            IconSet::Codex => {
                StatusMark::vector(if matches!(kind, Some(Permission) | Some(Auth)) {
                    StaticStatusGlyph::ShieldLine
                } else {
                    StaticStatusGlyph::Dot
                })
            }
        }
    }

    /// `doneMark` (lines 198-210).
    pub fn done_mark(self) -> StatusMark {
        match self {
            IconSet::Current | IconSet::Shapes | IconSet::Bars | IconSet::Signs => {
                StatusMark::glyph(Figure::Check)
            }
            IconSet::Rings => StatusMark::badge(Container::Circle, None),
            IconSet::Badges => StatusMark::badge(Container::Circle, Some(Figure::Check)),
            IconSet::Pips => StatusMark::glyph(Figure::Pip),
            IconSet::Letters => StatusMark::badge(Container::RoundedSquare, Some(Figure::Check)),
            IconSet::Symbols => StatusMark::symbol("checkmark.circle.fill"),
            IconSet::SymbolsOutline => StatusMark::symbol("checkmark.circle"),
            IconSet::Still | IconSet::StillDots | IconSet::StillPictograms => StatusMark::vector(
                self.static_glyph(State::Success).unwrap_or(StaticStatusGlyph::Done),
            ),
            IconSet::Codex => StatusMark::vector(StaticStatusGlyph::Dot),
        }
    }

    /// `errorMark` (lines 212-225).
    pub fn error_mark(self) -> StatusMark {
        match self {
            IconSet::Current | IconSet::Shapes | IconSet::Rings => {
                StatusMark::outline(Container::Circle, Some(Figure::Cross))
            }
            IconSet::Badges => StatusMark::badge(Container::Circle, Some(Figure::Cross)),
            IconSet::Bars => StatusMark::glyph(Figure::Cross),
            IconSet::Pips => StatusMark::glyph(Figure::Pip),
            IconSet::Signs => StatusMark::badge(Container::Octagon, Some(Figure::Cross)),
            IconSet::Letters => StatusMark::badge(Container::RoundedSquare, Some(Figure::Cross)),
            IconSet::Symbols => StatusMark::symbol("xmark.octagon.fill"),
            IconSet::SymbolsOutline => StatusMark::symbol("xmark.octagon"),
            IconSet::Still | IconSet::StillDots | IconSet::StillPictograms => StatusMark::vector(
                self.static_glyph(State::Error).unwrap_or(StaticStatusGlyph::Error),
            ),
            IconSet::Codex => StatusMark::vector(StaticStatusGlyph::Info),
        }
    }

    /// `staticGlyph(for:)` (lines 233-242): a static set's glyph for a state; nil for the
    /// animated sets and for busy or paused.
    pub fn static_glyph(self, state: State) -> Option<StaticStatusGlyph> {
        let glyph = StaticStatusGlyph::from_state(state)?;
        match self {
            IconSet::Still => Some(glyph),
            IconSet::StillDots => Some(glyph.dots()),
            IconSet::StillPictograms => Some(glyph.pictograms()),
            _ => None,
        }
    }

    /// `codexPlan(for:)` (lines 246-263).
    fn codex_plan(self, state: State) -> Option<Plan> {
        match state {
            State::Working { .. } if state.progress().is_none() => {
                Some(Plan::working(Tint::Spinner))
            }
            State::Waiting {
                kind: kind @ (Some(BlockedKind::Permission) | Some(BlockedKind::Auth)),
            } => Some(Plan::new(Glyph::mark(self.blocked_mark(kind)), None, Tint::Loading)),
            State::Waiting { .. } => Some(Plan::new(
                Glyph::mark(StatusMark::vector(StaticStatusGlyph::Dot)),
                None,
                Tint::Attention,
            )),
            State::Success => Some(Plan::new(Glyph::mark(self.done_mark()), None, Tint::Unread)),
            State::Error => Some(Plan::new(Glyph::mark(self.error_mark()), None, Tint::Danger)),
            State::Idle | State::Busy { .. } | State::Paused { .. } | State::Working { .. } => None,
        }
    }
}

/// `figure(_:)` (lines 189-196).
fn figure(kind: Option<BlockedKind>) -> Option<Figure> {
    match kind {
        Some(BlockedKind::Permission) => Some(Figure::Exclamation),
        Some(BlockedKind::Question) => Some(Figure::Question),
        Some(BlockedKind::Auth) => Some(Figure::Key),
        None => None,
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct IconSetRequest {
    /// The settings file's `appearance.statusIndicator.iconSet`.
    #[serde(default)]
    setting: Option<String>,
    /// The `status.iconSet` debug override.
    #[serde(default, rename = "override")]
    debug_override: Option<String>,
    /// A state to plan in the resolved set.
    #[serde(default)]
    state: Option<State>,
}

/// `status.icon_set`: resolves the set (`resolved(setting:in:)`) and describes it; with a
/// `state`, also its plan, static glyph and marks. `sets` lists every set.
pub(super) fn op(request: &Value) -> OpResult {
    let r: IconSetRequest = parse(request)?;
    let debug_override = match r.debug_override.as_deref() {
        Some(raw) => Some(
            IconSet::from_raw(raw)
                .ok_or_else(|| OpError::Invalid(format!("unknown icon set {raw}")))?,
        ),
        None => None,
    };
    let set = IconSet::resolved(r.setting.as_deref(), debug_override);
    let sets: Vec<Value> = IconSet::ALL
        .into_iter()
        .map(|s| {
            json!({
                "set": s,
                "title": s.title(),
                "summary": s.summary(),
                "isStatic": s.is_static(),
                "isDebugOnly": s.is_debug_only(),
            })
        })
        .collect();
    let mut out = match json!({
        "set": set,
        "title": set.title(),
        "summary": set.summary(),
        "isStatic": set.is_static(),
        "isDebugOnly": set.is_debug_only(),
        "tunableKey": TUNABLE_KEY,
        "default": DEFAULT,
        "sets": sets,
    }) {
        Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    if let Some(state) = r.state {
        out.insert("plan".into(), json!(set.plan(state)));
        out.insert("staticGlyph".into(), json!(set.static_glyph(state)));
        out.insert("blockedMark".into(), json!(set.blocked_mark(state.blocked_kind())));
        out.insert("doneMark".into(), json!(set.done_mark()));
        out.insert("errorMark".into(), json!(set.error_mark()));
    }
    reply(&out)
}
