//! `StatusIndicatorPlan` (StatusIndicatorPlan.swift, StatusIndicatorPlan+Still.swift) and
//! `StatusWorkingLook` (StatusWorkingLook.swift): what a state draws, whether it loops, and in
//! which tint.

use super::icon_set::IconSet;
use super::mark::{Container, Figure, StatusMark};
use super::static_glyph_table::StaticStatusGlyph;
use super::{BlockedKind, State, Style};
use crate::ops::{OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// `StatusIndicatorPlan.Glyph`. Tagged by `kind`: `{"kind":"ring","progress":0.5}`,
/// `{"kind":"mark","mark":{..}}`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Glyph {
    None,
    Arc,
    Ring { progress: f64 },
    Native,
    Dot,
    Check,
    Braille,
    Dots,
    Bars,
    Mark { mark: StatusMark },
}

impl Glyph {
    pub fn mark(mark: StatusMark) -> Glyph {
        Glyph::Mark { mark }
    }

    pub fn ring(progress: f64) -> Glyph {
        Glyph::Ring { progress }
    }
}

/// `StatusIndicatorPlan.Animation`; `key` and `init(key:)` are StatusIndicatorAnimationKey.swift.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Animation {
    Spin,
    Step,
    Pulse,
    Frames,
    Wave,
    Breathe,
}

impl Animation {
    pub const ALL: [Animation; 6] = [
        Animation::Spin,
        Animation::Step,
        Animation::Pulse,
        Animation::Frames,
        Animation::Wave,
        Animation::Breathe,
    ];

    /// The layer animation key.
    pub fn key(self) -> &'static str {
        match self {
            Animation::Spin => "spin",
            Animation::Step => "step",
            Animation::Pulse => "pulse",
            Animation::Frames => "frames",
            Animation::Wave => "wave",
            Animation::Breathe => "breathe",
        }
    }

    /// `init?(key:)`.
    pub fn from_key(key: &str) -> Option<Animation> {
        Animation::ALL.into_iter().find(|a| a.key() == key)
    }
}

/// `StatusIndicatorPlan.Tint`: the theme role a plan draws in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Tint {
    Loading,
    Attention,
    Danger,
    Success,
    Accent,
    Spinner,
    Unread,
    Working,
}

impl Tint {
    pub const ALL: [Tint; 8] = [
        Tint::Loading,
        Tint::Attention,
        Tint::Danger,
        Tint::Success,
        Tint::Accent,
        Tint::Spinner,
        Tint::Unread,
        Tint::Working,
    ];

    /// The camelCase wire key matching serde serialization.
    pub const fn as_str(self) -> &'static str {
        match self {
            Tint::Loading => "loading",
            Tint::Attention => "attention",
            Tint::Danger => "danger",
            Tint::Success => "success",
            Tint::Accent => "accent",
            Tint::Spinner => "spinner",
            Tint::Unread => "unread",
            Tint::Working => "working",
        }
    }
}

/// `StatusIndicatorPlan`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    pub glyph: Glyph,
    pub animation: Option<Animation>,
    pub tint: Tint,
}

/// `StatusIndicatorPlan.workingGlyph`: the working mark's arc.
pub const WORKING_GLYPH: Glyph = Glyph::Arc;

impl Plan {
    pub fn new(glyph: Glyph, animation: Option<Animation>, tint: Tint) -> Plan {
        Plan { glyph, animation, tint }
    }

    /// `.hidden`.
    pub fn hidden() -> Plan {
        Plan::new(Glyph::None, None, Tint::Loading)
    }

    /// `working(tint:)`: the spinning arc.
    pub fn working(tint: Tint) -> Plan {
        Plan::new(WORKING_GLYPH, Some(Animation::Spin), tint)
    }
}

/// The inputs of `StatusIndicatorPlan.make` (lines 106-120). Unset fields take Swift's defaults.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MakeInput {
    pub state: State,
    #[serde(default)]
    pub style: Style,
    #[serde(default = "yes")]
    pub animates: bool,
    #[serde(default)]
    pub set: IconSet,
    #[serde(default)]
    pub is_static: bool,
    #[serde(default)]
    pub static_shapes: bool,
    #[serde(default)]
    pub working: WorkingLook,
}

fn yes() -> bool {
    true
}

impl MakeInput {
    pub fn new(state: State, style: Style, animates: bool) -> MakeInput {
        MakeInput {
            state,
            style,
            animates,
            set: IconSet::Current,
            is_static: false,
            static_shapes: false,
            working: WorkingLook::Spinner,
        }
    }
}

/// `StatusIndicatorPlan.make` (StatusIndicatorPlan.swift lines 106-120).
pub fn make(input: &MakeInput) -> Plan {
    let state = input.state;
    if input.is_static {
        return static_look_plan(state, input.style, input.static_shapes);
    }
    let base = input.set.plan(state).unwrap_or_else(|| static_plan(state, input.style));
    let mut plan = input.working.restyle(base, state);
    if !input.animates {
        plan.animation = None;
        // The Codex-like set's still work mark is a whole ring, not a stopped arc.
        if input.set == IconSet::Codex
            && state.is_working()
            && state.progress().is_none()
            && plan.glyph == WORKING_GLYPH
        {
            plan.glyph = Glyph::mark(StatusMark::vector(StaticStatusGlyph::Idle));
        }
    }
    plan
}

/// `staticPlan` (StatusIndicatorPlan.swift lines 122-162): the Dots (original) set.
pub fn static_plan(state: State, style: Style) -> Plan {
    match state {
        State::Idle => Plan::hidden(),
        State::Waiting { .. } => Plan::new(Glyph::Dot, None, Tint::Attention),
        State::Working { .. } => match state.progress() {
            Some(p) => Plan::new(Glyph::ring(p), None, Tint::Accent),
            None => Plan::new(Glyph::Dots, Some(Animation::Wave), Tint::Accent),
        },
        State::Error => Plan::new(Glyph::Dot, None, Tint::Danger),
        State::Success => Plan::new(Glyph::Check, None, Tint::Success),
        State::Paused { .. } => {
            if style == Style::None {
                return Plan::hidden();
            }
            match state.progress() {
                Some(p) => Plan::new(Glyph::ring(p), None, Tint::Attention),
                None => Plan::new(Glyph::Dot, None, Tint::Attention),
            }
        }
        State::Busy { .. } => {
            if let Some(p) = state.progress() {
                if style == Style::None {
                    return Plan::hidden();
                }
                return Plan::new(Glyph::ring(p), None, Tint::Loading);
            }
            match style {
                Style::None => Plan::hidden(),
                Style::Arc => Plan::new(WORKING_GLYPH, Some(Animation::Spin), Tint::Loading),
                Style::Native => Plan::new(Glyph::Native, Some(Animation::Step), Tint::Loading),
                Style::Dot => Plan::new(Glyph::Dot, Some(Animation::Pulse), Tint::Loading),
                Style::Braille => Plan::new(Glyph::Braille, Some(Animation::Frames), Tint::Loading),
            }
        }
    }
}

/// `staticLookPlan` (StatusIndicatorPlan+Still.swift lines 14-20): the Static mode or Reduce
/// Motion. Shapes off draws the Static set, every loop stopped.
pub fn static_look_plan(state: State, style: Style, shapes: bool) -> Plan {
    if shapes {
        return still_plan(state, style);
    }
    let mut plan = IconSet::Still.plan(state).unwrap_or_else(|| static_plan(state, style));
    plan.animation = None;
    plan
}

/// `stillPlan` (StatusIndicatorPlan+Still.swift lines 22-61): the static look's shapes.
pub fn still_plan(state: State, style: Style) -> Plan {
    match state {
        State::Idle => Plan::hidden(),
        State::Working { .. } => {
            let glyph = state.progress().map(Glyph::ring).unwrap_or(Glyph::Dot);
            Plan::new(glyph, None, Tint::Accent)
        }
        State::Waiting { kind } => {
            let figure = match kind {
                Some(BlockedKind::Permission) => Figure::Hand,
                Some(BlockedKind::Question) => Figure::BubbleQuestion,
                Some(BlockedKind::Auth) => Figure::Key,
                None => Figure::Exclamation,
            };
            Plan::new(Glyph::mark(StatusMark::glyph(figure)), None, Tint::Attention)
        }
        State::Error => Plan::new(
            Glyph::mark(StatusMark::outline(Container::Circle, Some(Figure::Cross))),
            None,
            Tint::Danger,
        ),
        State::Success => Plan::new(Glyph::Check, None, Tint::Success),
        State::Paused { .. } => {
            if style == Style::None {
                return Plan::hidden();
            }
            let glyph = state
                .progress()
                .map(Glyph::ring)
                .unwrap_or_else(|| Glyph::mark(StatusMark::outline(Container::Circle, None)));
            Plan::new(glyph, None, Tint::Attention)
        }
        State::Busy { .. } => {
            if let Some(p) = state.progress() {
                if style == Style::None {
                    return Plan::hidden();
                }
                return Plan::new(Glyph::ring(p), None, Tint::Loading);
            }
            match style {
                Style::None => Plan::hidden(),
                Style::Arc | Style::Dot => Plan::new(Glyph::Arc, None, Tint::Loading),
                Style::Native => Plan::new(Glyph::Native, None, Tint::Loading),
                Style::Braille => Plan::new(Glyph::Braille, None, Tint::Loading),
            }
        }
    }
}

/// `StatusWorkingLook` (StatusWorkingLook.swift): how agent work shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WorkingLook {
    Breathe,
    Shimmer,
    #[default]
    Spinner,
}

impl WorkingLook {
    pub const ALL: [WorkingLook; 3] =
        [WorkingLook::Breathe, WorkingLook::Shimmer, WorkingLook::Spinner];

    pub fn raw(self) -> &'static str {
        match self {
            WorkingLook::Breathe => "breathe",
            WorkingLook::Shimmer => "shimmer",
            WorkingLook::Spinner => "spinner",
        }
    }

    /// `tunableTitle`.
    pub fn title(self) -> &'static str {
        match self {
            WorkingLook::Breathe => "Breathing Dot",
            WorkingLook::Shimmer => "Shimmer",
            WorkingLook::Spinner => "Spinner",
        }
    }

    /// `restyle(_:for:)` (StatusWorkingLook.swift line 35): breathe and shimmer turn the
    /// indeterminate working arc into the working dot.
    pub fn restyle(self, plan: Plan, state: State) -> Plan {
        if self == WorkingLook::Spinner
            || !state.is_working()
            || state.progress().is_some()
            || plan.glyph != WORKING_GLYPH
        {
            return plan;
        }
        let animation = (self == WorkingLook::Breathe).then_some(Animation::Breathe);
        Plan::new(Glyph::Dot, animation, Tint::Working)
    }
}

/// `status.plan`: `StatusIndicatorPlan.make`.
pub(super) fn op_plan(request: &Value) -> OpResult {
    let input: MakeInput = parse(request)?;
    reply(&make(&input))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StillRequest {
    state: State,
    #[serde(default)]
    style: Style,
    #[serde(default)]
    shapes: bool,
}

/// `status.plan_still`: the static look (`staticLookPlan`), with `stillPlan` and the Dots
/// set's `staticPlan` beside it.
pub(super) fn op_plan_still(request: &Value) -> OpResult {
    let r: StillRequest = parse(request)?;
    Ok(serde_json::json!({
        "plan": static_look_plan(r.state, r.style, r.shapes),
        "still": still_plan(r.state, r.style),
        "dots": static_plan(r.state, r.style),
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WorkingLookRequest {
    #[serde(default)]
    look: WorkingLook,
    state: State,
    plan: Plan,
}

/// `status.working_look`: `restyle(_:for:)`, plus the look's title.
pub(super) fn op_working_look(request: &Value) -> OpResult {
    let r: WorkingLookRequest = parse(request)?;
    Ok(serde_json::json!({
        "plan": r.look.restyle(r.plan, r.state),
        "look": r.look,
        "title": r.look.title(),
    }))
}
