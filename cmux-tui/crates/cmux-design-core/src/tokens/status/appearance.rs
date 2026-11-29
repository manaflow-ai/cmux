//! What shapes how indicators look: `StatusIndicatorSettings` and its parse
//! (StatusIndicatorState.swift lines 93-129, CmuxNextSettings/StatusIndicatorConfigParser.swift),
//! `StatusIndicatorConfig` (StatusIndicatorAppearance.swift lines 12-93), the colors a tint draws
//! in (`StatusIndicatorLayer.Colors`, StatusIndicatorLayer.swift lines 23-89), the glyph's square
//! and shapes (StatusIndicatorLayer.swift lines 226-320, StatusGlyphGeometry.swift), the settle
//! (StatusIndicatorLayer+Settle.swift, `apply` lines 171-190) and the Debug Settings tunables
//! (StatusIndicatorTunables.swift).

use super::icon_set::{self, IconSet};
use super::mark::StatusMark;
use super::plan::{Glyph, Plan, Tint, WorkingLook};
use super::static_glyph::{PathOp, StaticStatusGlyph};
use super::{AnimationSetting, Style};
use crate::ops::{OpError, OpResult, parse, reply};
use crate::tokens::color::Color;
use crate::tokens::plus_button::Rect;
use crate::tokens::tunables::descriptor::{
    DefaultSource, TunableChoiceOption, TunableDescriptor, TunableKind, TunableSection,
    TunableUnit, TunableValue,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::f64::consts::PI;

/// `StatusIndicatorConfigParser.path`.
pub const SETTINGS_PATH: [&str; 2] = ["appearance", "statusIndicator"];

/// `StatusIndicatorSettings`: the `appearance.statusIndicator.*` keys this port reads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub style: Style,
    pub animation: AnimationSetting,
    pub scale: f64,
    pub thickness: f64,
    /// The icon set's raw value; nil takes the set's default.
    pub icon_set: Option<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            style: Style::Arc,
            animation: AnimationSetting::Animated,
            scale: 1.0,
            thickness: 1.5,
            icon_set: None,
        }
    }
}

/// `SettingsDiagnostic`: an invalid value, at its dotted path.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Diagnostic {
    pub path: String,
    pub message: String,
}

fn choices_message(raws: &[&str]) -> String {
    let list: Vec<String> = raws.iter().map(|r| format!("\"{r}\"")).collect();
    format!("expected one of {}", list.join(", "))
}

/// `ConfigFieldReader.choice`: absent gives nil, a bad value nil plus a diagnostic.
fn choice<T>(
    members: &serde_json::Map<String, Value>,
    key: &str,
    raws: &[&str],
    from_raw: impl Fn(&str) -> Option<T>,
    diagnostics: &mut Vec<Diagnostic>,
) -> Option<T> {
    let value = members.get(key)?;
    match value.as_str().and_then(&from_raw) {
        Some(v) => Some(v),
        None => {
            diagnostics.push(Diagnostic {
                path: format!("{}.{key}", SETTINGS_PATH.join(".")),
                message: choices_message(raws),
            });
            None
        }
    }
}

/// `sizeRange`, `thicknessRange` (schemas/settings/source/status-indicator.json).
pub const SIZE_RANGE: (f64, f64) = (0.5, 1.5);
pub const THICKNESS_RANGE: (f64, f64) = (0.5, 4.0);

/// `ConfigFieldReader.number`: absent gives nil, a non-number nil plus a diagnostic, out of
/// range the clamped value plus a diagnostic.
fn read_number(
    members: &serde_json::Map<String, Value>,
    key: &str,
    range: (f64, f64),
    diagnostics: &mut Vec<Diagnostic>,
) -> Option<f64> {
    let value = members.get(key)?;
    let path = format!("{}.{key}", SETTINGS_PATH.join("."));
    let Some(number) = value.as_f64().filter(|n| n.is_finite()) else {
        diagnostics.push(Diagnostic { path, message: "expected a number".into() });
        return None;
    };
    if !(range.0..=range.1).contains(&number) {
        // Swift prints a Double range as `0.5...4.0`.
        diagnostics.push(Diagnostic {
            path,
            message: format!("clamped to {:?}...{:?}", range.0, range.1),
        });
    }
    Some(number.max(range.0).min(range.1))
}

/// `StatusIndicatorConfigParser.parse` (lines 22-51) for `style`, `animation`, `iconSet`, `size`
/// and `thickness`: the settings from a cmux.json root and what was wrong with them. A
/// Debug-only icon set is the Debug switch's, not the setting's. As in Swift, the reader's own
/// diagnostics follow the Debug-set one.
pub fn parse_settings(root: &Value) -> (Settings, Vec<Diagnostic>) {
    let mut settings = Settings::default();
    let mut diagnostics = Vec::new();
    let Some(members) =
        root.get(SETTINGS_PATH[0]).and_then(|v| v.get(SETTINGS_PATH[1])).and_then(Value::as_object)
    else {
        return (settings, diagnostics);
    };
    let mut reader = Vec::new();
    let styles: Vec<&str> = Style::ALL.iter().map(|s| s.raw()).collect();
    if let Some(v) = choice(members, "style", &styles, Style::from_raw, &mut reader) {
        settings.style = v;
    }
    let animations: Vec<&str> = AnimationSetting::ALL.iter().map(|s| s.raw()).collect();
    if let Some(v) =
        choice(members, "animation", &animations, AnimationSetting::from_raw, &mut reader)
    {
        settings.animation = v;
    }
    let sets: Vec<&str> = IconSet::ALL.iter().map(|s| s.raw()).collect();
    if let Some(v) = choice(members, "iconSet", &sets, IconSet::from_raw, &mut reader) {
        if v.is_debug_only() {
            diagnostics.push(Diagnostic {
                path: format!("{}.iconSet", SETTINGS_PATH.join(".")),
                message: format!("\"{}\" is a Debug Settings set", v.raw()),
            });
        } else {
            settings.icon_set = Some(v.raw().into());
        }
    }
    if let Some(v) = read_number(members, "size", SIZE_RANGE, &mut reader) {
        settings.scale = v;
    }
    if let Some(v) = read_number(members, "thickness", THICKNESS_RANGE, &mut reader) {
        settings.thickness = v;
    }
    diagnostics.extend(reader);
    (settings, diagnostics)
}

/// `StatusIndicatorConfig`: every input that shapes how indicators look.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    pub settings: Settings,
    pub style_override: Option<Style>,
    pub arc_length: f64,
    pub track_opacity: f64,
    pub dot_scale: f64,
    pub pulse_low: f64,
    pub native_steps: i64,
    pub animates_loops: bool,
    pub spinner_period: Option<f64>,
    pub pulse_period: Option<f64>,
    pub terminal_font_family: Option<String>,
    pub icon_set: IconSet,
    pub reduce_motion: bool,
    pub static_shapes: bool,
    pub working_look: WorkingLook,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            settings: Settings::default(),
            style_override: None,
            arc_length: 0.72,
            track_opacity: 0.22,
            dot_scale: 0.5,
            pulse_low: 0.35,
            native_steps: 8,
            animates_loops: true,
            spinner_period: None,
            pulse_period: None,
            terminal_font_family: None,
            icon_set: IconSet::Current,
            reduce_motion: false,
            static_shapes: false,
            working_look: WorkingLook::Spinner,
        }
    }
}

impl Config {
    /// `breathLow`: the working dot's lowest opacity.
    pub const BREATH_LOW: f64 = 0.3;

    /// `isStatic`: the setting says static, or Reduce Motion is on.
    pub fn is_static(&self) -> bool {
        self.settings.animation == AnimationSetting::Static || self.reduce_motion
    }

    /// `style(hint:)`: the Debug override, else the hint, else the setting.
    pub fn style(&self, hint: Option<Style>) -> Style {
        self.style_override.or(hint).unwrap_or(self.settings.style)
    }

    /// `current`'s `nativeSteps`: the tunable's value rounded.
    pub fn native_steps_from(value: f64) -> i64 {
        value.round() as i64
    }
}

/// `StatusIndicatorLayer.Colors`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Colors {
    pub loading: Color,
    pub attention: Color,
    pub danger: Color,
    pub success: Color,
    #[serde(default)]
    pub accent: Option<Color>,
    #[serde(default)]
    pub working: Option<Color>,
    #[serde(default)]
    pub unread: Option<Color>,
    #[serde(default)]
    pub spinner: Option<Color>,
}

/// `Palette.notificationBlue`, the default unread dot.
pub const NOTIFICATION_BLUE: Color =
    Color { r: 57.0 / 255.0, g: 130.0 / 255.0, b: 245.0 / 255.0, a: 1.0 };

impl Colors {
    /// `color(for:)`: the color a plan's tint draws in.
    pub fn color_for(&self, tint: Tint) -> Color {
        let accent_or_loading = self.accent.unwrap_or(self.loading);
        match tint {
            Tint::Loading => self.loading,
            Tint::Attention => self.attention,
            Tint::Danger => self.danger,
            Tint::Success => self.success,
            Tint::Accent => accent_or_loading,
            Tint::Spinner => {
                self.spinner.unwrap_or(Color { a: accent_or_loading.a * 0.66, ..accent_or_loading })
            }
            Tint::Unread => self.unread.unwrap_or(NOTIFICATION_BLUE),
            Tint::Working => self.working.or(self.accent).unwrap_or(self.loading),
        }
    }
}

/// `dotArtShare`: the share of its square the Dot glyph's art fills (its path's bounding box
/// in a unit rect).
pub fn dot_art_share() -> f64 {
    StaticStatusGlyph::Dot.path(Rect::new(0.0, 0.0, 1.0, 1.0)).bounding_box().width
}

/// `glyphRect`: the square the glyph fills in `bounds`, the bounds scaled by the setting, or
/// for a dot with a `dot_diameter` the square in which the dot paints that diameter.
pub fn glyph_rect(bounds: Rect, glyph: &Glyph, config: &Config, dot_diameter: Option<f64>) -> Rect {
    let mut side = bounds.width.min(bounds.height) * config.settings.scale;
    if let Some(diameter) = dot_diameter {
        match glyph {
            Glyph::Dot if config.dot_scale > 0.0 => side = diameter / config.dot_scale,
            Glyph::Mark { mark: StatusMark::Vector { glyph: StaticStatusGlyph::Dot } } => {
                let share = dot_art_share();
                if share > 0.0 {
                    side = diameter / share;
                }
            }
            _ => {}
        }
    }
    Rect::new(bounds.mid_x() - side / 2.0, bounds.mid_y() - side / 2.0, side, side)
}

/// `StatusGlyphGeometry.ringPath`: from 12 o'clock, clockwise, so `strokeEnd` reads as progress.
pub fn ring_path(rect: Rect, thickness: f64) -> PathOp {
    PathOp::Arc {
        cx: rect.mid_x(),
        cy: rect.mid_y(),
        radius: (rect.width.min(rect.height) / 2.0 - thickness / 2.0).max(0.0),
        start: PI / 2.0,
        end: PI / 2.0 - 2.0 * PI,
        clockwise: true,
    }
}

/// `StatusGlyphGeometry.checkRect`.
pub fn check_rect(rect: Rect) -> Rect {
    rect.inset_by(rect.width * 0.16, rect.height * 0.2)
}

/// `StatusGlyphGeometry.dotRect`.
pub fn dot_rect(rect: Rect, scale: f64) -> Rect {
    let side = rect.width * scale;
    Rect::new(rect.mid_x() - side / 2.0, rect.mid_y() - side / 2.0, side, side)
}

/// `StatusGlyphGeometry.dotsDiameterShare`.
pub const DOTS_DIAMETER_SHARE: f64 = 0.25;

/// `StatusGlyphGeometry.repeatedElement`: one working dot or bar's frame in a `width` x
/// `height` square, and the step between copies.
pub fn repeated_element(width: f64, height: f64, bars: bool) -> (Rect, f64) {
    if bars {
        let w = width * 0.18;
        let step = w * 1.7;
        let h = height * 0.7;
        let total = w * 3.0 + (step - w) * 2.0;
        return (Rect::new((width - total) / 2.0, (height - h) / 2.0, w, h), step);
    }
    let side = width * DOTS_DIAMETER_SHARE;
    (Rect::new(0.0, (height - side) / 2.0, side, side), side * 1.5)
}

/// The shape layer a stroked or filled glyph builds (`rebuild`, StatusIndicatorLayer.swift
/// lines 256-297), in the layer's own bounds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Shape {
    pub path: Vec<PathOp>,
    pub filled: bool,
    pub line_width: f64,
    pub stroke_start: f64,
    pub stroke_end: f64,
    /// A ring's track: its path is the ring's, at this opacity.
    pub track_opacity: Option<f64>,
}

/// The arc, ring, dot or check's shape in a `rect`-sized layer; nil for the others (masks,
/// replicated dots, marks).
pub fn glyph_shape(glyph: &Glyph, rect: Rect, config: &Config) -> Option<Shape> {
    let bounds = Rect::new(0.0, 0.0, rect.width, rect.height);
    let thickness = config.settings.thickness;
    Some(match glyph {
        Glyph::Arc => {
            let r = bounds.inset_by(thickness / 2.0, thickness / 2.0);
            Shape {
                path: vec![PathOp::Ellipse { x: r.x, y: r.y, width: r.width, height: r.height }],
                filled: false,
                line_width: thickness,
                stroke_start: 0.0,
                stroke_end: config.arc_length,
                track_opacity: None,
            }
        }
        Glyph::Ring { progress } => Shape {
            path: vec![ring_path(bounds, thickness)],
            filled: false,
            line_width: thickness,
            stroke_start: 0.0,
            stroke_end: *progress,
            track_opacity: Some(config.track_opacity),
        },
        Glyph::Dot => {
            let side = rect.width * config.dot_scale;
            Shape {
                path: vec![PathOp::Ellipse {
                    x: (rect.width - side) / 2.0,
                    y: (rect.height - side) / 2.0,
                    width: side,
                    height: side,
                }],
                filled: true,
                line_width: 0.0,
                stroke_start: 0.0,
                stroke_end: 1.0,
                track_opacity: None,
            }
        }
        Glyph::Check => Shape {
            path: super::mark_art::check_path(check_rect(bounds)),
            filled: false,
            line_width: thickness.max(1.25),
            stroke_start: 0.0,
            stroke_end: 1.0,
            track_opacity: None,
        },
        _ => return None,
    })
}

/// `settleScaleKey`, `settleTintKey`, `settleScale`.
pub const SETTLE_SCALE_KEY: &str = "settle.scale";
pub const SETTLE_TINT_KEY: &str = "settle.tint";
pub const SETTLE_SCALE: f64 = 0.6;

/// `tintTarget`: which layer and color key the glyph's tint draws in (a settle eases it); nil for
/// spinner masks and the dots.
pub fn tint_target(glyph: &Glyph) -> Option<(&'static str, &'static str)> {
    match glyph {
        Glyph::Mark { .. } => Some(("mark", "backgroundColor")),
        Glyph::Dot => Some(("glyph", "fillColor")),
        Glyph::Arc | Glyph::Ring { .. } | Glyph::Check => Some(("glyph", "strokeColor")),
        _ => None,
    }
}

/// The settle part of a `StatusIndicatorLayer`: what it shows and whether a settle is playing.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SettleState {
    pub plan: Plan,
    #[serde(default)]
    pub config: Config,
    /// The scale settle is on the layer.
    #[serde(default)]
    pub scale: bool,
    /// The tint settle is on the tint target.
    #[serde(default)]
    pub tint: bool,
}

impl Default for SettleState {
    fn default() -> Self {
        SettleState { plan: Plan::hidden(), config: Config::default(), scale: false, tint: false }
    }
}

impl SettleState {
    /// `playSettle`: with movement on (`moves`) and a glyph showing, the scale settle; the tint
    /// settle too when there is an accent (`working ?? accent`) and a tint target.
    pub fn play(&mut self, moves: bool, colors: Option<&Colors>) {
        if self.plan.glyph == Glyph::None || !moves {
            return;
        }
        self.scale = true;
        let accent = colors.and_then(|c| c.working.or(c.accent));
        if accent.is_some() && tint_target(&self.plan.glyph).is_some() {
            self.tint = true;
        }
    }

    /// `apply(_:config:)`'s settle: a new glyph (or config) ends a settle still playing; a tint
    /// change on the same glyph keeps it. Returns whether the glyph was rebuilt.
    pub fn apply(&mut self, plan: Plan, config: Config) -> bool {
        if plan == self.plan && config == self.config {
            return false;
        }
        let glyph_changed = plan.glyph != self.plan.glyph || config != self.config;
        self.plan = plan;
        self.config = config;
        if glyph_changed {
            self.scale = false;
            self.tint = false;
        }
        glyph_changed
    }
}

/// `TunableSection.status`.
pub fn section() -> TunableSection {
    TunableSection::new("status", "Status Indicators", "progress.indicator", 12)
}

fn descriptor(
    key: &str,
    label: &str,
    help: &str,
    kind: TunableKind,
    default: TunableValue,
    code: &str,
) -> TunableDescriptor {
    TunableDescriptor {
        key: key.into(),
        section: section(),
        label: label.into(),
        help: help.into(),
        kind,
        default_source: DefaultSource::Fixed(default),
        code_name: Some(code.into()),
        read_cadence: Default::default(),
    }
}

fn number(
    name: &str,
    label: &str,
    help: &str,
    default: f64,
    range: (f64, f64),
    step: f64,
    unit: TunableUnit,
) -> TunableDescriptor {
    descriptor(
        &format!("status.indicator.{name}"),
        label,
        help,
        TunableKind::number(range, step, unit),
        TunableValue::Number(default),
        &format!("StatusIndicatorTunables.{name}"),
    )
}

/// `StatusIndicatorTunables.all`: the nine knobs' descriptors, in order.
pub fn descriptors() -> Vec<TunableDescriptor> {
    use TunableUnit::{Count, Fraction};
    let styles = Style::ALL.iter().map(|s| TunableChoiceOption::new(s.raw(), s.raw())).collect();
    let sets = IconSet::ALL.iter().map(|s| TunableChoiceOption::new(s.raw(), s.title())).collect();
    let looks =
        WorkingLook::ALL.iter().map(|l| TunableChoiceOption::new(l.raw(), l.title())).collect();
    vec![
        descriptor(
            "status.indicator.style",
            "Style override",
            "Overrides appearance.statusIndicator.style everywhere: arc, native (NSProgressIndicator), dot, braille, none.",
            TunableKind::Choice(styles),
            TunableValue::Choice("arc".into()),
            "StatusIndicatorSettings.style",
        ),
        number(
            "arcLength",
            "Arc length",
            "Share of the circle the indeterminate arc covers.",
            0.72,
            (0.2, 0.95),
            0.01,
            Fraction,
        ),
        number(
            "trackOpacity",
            "Ring track opacity",
            "Opacity of the full circle behind determinate progress.",
            0.22,
            (0.0, 1.0),
            0.01,
            Fraction,
        ),
        number(
            "dotScale",
            "Dot size",
            "Dot diameter as a share of the indicator slot (busy dot, waiting, error).",
            0.5,
            (0.2, 1.0),
            0.05,
            Fraction,
        ),
        number(
            "pulseLow",
            "Pulse low opacity",
            "Lowest opacity of the pulsing dot.",
            0.35,
            (0.0, 1.0),
            0.05,
            Fraction,
        ),
        number(
            "nativeSteps",
            "Native spinner steps",
            "Discrete rotation steps per turn of the native spinner (its spoke count).",
            8.0,
            (4.0, 24.0),
            1.0,
            Count,
        ),
        descriptor(
            icon_set::TUNABLE_KEY,
            "Status icons",
            "The marks for agent working, blocked (permission, question, auth), done and error everywhere. Overrides the Status Icons setting; Dots is the original drawing.",
            TunableKind::Choice(sets),
            TunableValue::Choice(icon_set::DEFAULT.raw().into()),
            "StatusIconSet.tunable",
        ),
        descriptor(
            "status.working",
            "Working look",
            "How agent work shows on rows, tabs and transcript lines: the spinner (default), a breathing accent dot, or a still dot with the row's words shimmering (web pages).",
            TunableKind::Choice(looks),
            TunableValue::Choice(WorkingLook::Spinner.raw().into()),
            "StatusWorkingLook.tunable",
        ),
        descriptor(
            "status.static.shapes",
            "Static look: shapes",
            "The static look (Static status indicators or Reduce Motion) draws a dot, hand, ? bubble, key, ! , ring, check and x in a ring instead of the Static set's glyphs.",
            TunableKind::Bool,
            TunableValue::Bool(false),
            "StatusIndicatorPlan.staticShapes",
        ),
    ]
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppearanceRequest {
    #[serde(default)]
    config: Option<Config>,
    /// A cmux.json root to parse `appearance.statusIndicator` from.
    #[serde(default)]
    root: Option<Value>,
    #[serde(default)]
    hint: Option<Style>,
    #[serde(default)]
    colors: Option<Colors>,
    #[serde(default)]
    bounds: Option<Rect>,
    #[serde(default)]
    glyph: Option<Glyph>,
    #[serde(default)]
    dot_diameter: Option<f64>,
    /// A settle sequence: `{"state":{..},"steps":[{"apply":plan,"config"?},{"play":true}]}`.
    #[serde(default)]
    settle: Option<SettleRequest>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SettleRequest {
    #[serde(default)]
    state: Option<SettleState>,
    #[serde(default = "yes")]
    moves: bool,
    steps: Vec<SettleStep>,
}

fn yes() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SettleStep {
    #[serde(default)]
    apply: Option<Plan>,
    #[serde(default)]
    config: Option<Config>,
    #[serde(default)]
    play: bool,
}

/// `status.appearance`: the config's derived values (isStatic, style for `hint`), with `root`
/// the parsed settings and diagnostics, with `colors` every tint's color, with `bounds` and
/// `glyph` the glyph's square and shape, with `settle` a settle run; always the tunables.
pub(super) fn op(request: &Value) -> OpResult {
    let r: AppearanceRequest = parse(request)?;
    let config = r.config.unwrap_or_default();
    let mut out = match json!({
        "config": config,
        "isStatic": config.is_static(),
        "style": config.style(r.hint),
        "breathLow": Config::BREATH_LOW,
        "dotArtShare": dot_art_share(),
        "settleScale": SETTLE_SCALE,
        "settleKeys": [SETTLE_SCALE_KEY, SETTLE_TINT_KEY],
        "tunables": descriptors(),
    }) {
        Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    if let Some(root) = &r.root {
        let (settings, diagnostics) = parse_settings(root);
        out.insert("settings".into(), json!(settings));
        out.insert("diagnostics".into(), json!(diagnostics));
        let icon_set = IconSet::resolved(settings.icon_set.as_deref(), None);
        out.insert("iconSet".into(), json!(icon_set));
    }
    if let Some(colors) = &r.colors {
        let tints: serde_json::Map<String, Value> = Tint::ALL
            .iter()
            .map(|t| {
                let key = serde_json::to_value(t).ok().and_then(|v| v.as_str().map(str::to_owned));
                (key.unwrap_or_default(), json!(colors.color_for(*t)))
            })
            .collect();
        out.insert("colors".into(), Value::Object(tints));
    }
    if let Some(glyph) = &r.glyph {
        let target = tint_target(glyph).map(|(l, k)| json!({"layer": l, "keyPath": k}));
        out.insert("tintTarget".into(), json!(target));
        if let Some(bounds) = r.bounds {
            let rect = glyph_rect(bounds, glyph, &config, r.dot_diameter);
            out.insert("glyphRect".into(), json!(rect));
            out.insert("shape".into(), json!(glyph_shape(glyph, rect, &config)));
        }
    }
    if let Some(settle) = r.settle {
        let mut state = settle.state.unwrap_or_default();
        let mut trace = Vec::new();
        for step in settle.steps {
            if let Some(plan) = step.apply {
                let rebuilt = state.apply(plan, step.config.unwrap_or_else(|| config.clone()));
                trace.push(json!({"rebuilt": rebuilt, "scale": state.scale, "tint": state.tint}));
            } else if step.play {
                state.play(settle.moves, r.colors.as_ref());
                trace.push(json!({"scale": state.scale, "tint": state.tint}));
            } else {
                return Err(OpError::Invalid("a settle step needs apply or play".into()));
            }
        }
        out.insert("settle".into(), json!({"state": state, "trace": trace}));
    }
    reply(&out)
}
