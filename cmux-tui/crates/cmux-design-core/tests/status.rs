//! Parity tests for the status indicators, ported case by case from the Swift suites
//! (Packages/macOS/CmuxNext/Tests): CodexStatusIconSetTests, StaticStatusGlyphStyleTests,
//! StaticStatusGlyphScaleTests, StaticStatusLookTests, StatusWorkingLookTests,
//! StatusIndicatorSettleTests (CmuxNextDesignTests); StaticStatusIndicatorTests (CmuxNextAppTests);
//! StatusIconSetSettingTests, StatusIndicatorAnimationSettingTests,
//! StatusIndicatorStyleDefaultTests (CmuxNextSettingsTests). Where Swift has no test, golden
//! cases cite the Swift source and line. The glyph table is checked op for op against
//! StaticStatusGlyph.generated.swift, the same generator's output. Layer, relayout and
//! activation-cost tests stay in Swift.

use cmux_design_core::ffi::*;
use cmux_design_core::tokens::color::Color;
use cmux_design_core::tokens::plus_button::Rect;
use cmux_design_core::tokens::status::appearance::*;
use cmux_design_core::tokens::status::icon_set::{self, IconSet};
use cmux_design_core::tokens::status::mark::{Container, Figure, StatusMark};
use cmux_design_core::tokens::status::mark_art::{self, Blend, Draw};
use cmux_design_core::tokens::status::plan::{self, *};
use cmux_design_core::tokens::status::spinner;
use cmux_design_core::tokens::status::static_glyph::{Op, PathOp, op_counts};
use cmux_design_core::tokens::status::static_glyph_table::StaticStatusGlyph;
use cmux_design_core::tokens::status::{AnimationSetting, BlockedKind, State, Style};
use cmux_design_core::tokens::tunables::descriptor::{DefaultSource, TunableKind, TunableValue};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::ptr::null_mut;

fn call(op: &str, request: &str) -> (i32, Option<Value>) {
    let op = CString::new(op).unwrap();
    let mut out = CmuxDesignBytes { ptr: null_mut(), len: 0 };
    let status =
        unsafe { cmux_design_call(op.as_ptr(), request.as_ptr(), request.len(), &mut out) };
    if status != CMUX_DESIGN_OK {
        return (status, None);
    }
    let reply = unsafe { std::slice::from_raw_parts(out.ptr, out.len) };
    let value = serde_json::from_slice(reply).ok();
    unsafe { cmux_design_bytes_free(out) };
    (status, value)
}

fn ok(op: &str, request: Value) -> Value {
    let (status, value) = call(op, &request.to_string());
    assert_eq!(status, CMUX_DESIGN_OK, "{op} {request}");
    value.expect("reply")
}

fn make(state: State, animates: bool, set: IconSet) -> Plan {
    make_full(state, animates, set, false, false, WorkingLook::Spinner)
}

fn make_full(
    state: State,
    animates: bool,
    set: IconSet,
    is_static: bool,
    static_shapes: bool,
    working: WorkingLook,
) -> Plan {
    let mut input = MakeInput::new(state, Style::Arc, animates);
    input.set = set;
    input.is_static = is_static;
    input.static_shapes = static_shapes;
    input.working = working;
    plan::make(&input)
}

fn gray(white: f64) -> Color {
    rgb(white, white, white)
}

fn rgb(r: f64, g: f64, b: f64) -> Color {
    Color { r, g, b, a: 1.0 } // struct-literal-ok: opaque color helper; a new Color field must be set here on purpose
}

fn vector(glyph: StaticStatusGlyph) -> Glyph {
    Glyph::mark(StatusMark::vector(glyph))
}

const WAITING_NONE: State = State::Waiting { kind: None };
const PERMISSION: State = State::Waiting { kind: Some(BlockedKind::Permission) };
const QUESTION: State = State::Waiting { kind: Some(BlockedKind::Question) };
const AUTH: State = State::Waiting { kind: Some(BlockedKind::Auth) };

// MARK: CodexStatusIconSetTests (CmuxNextDesignTests/CodexStatusIconSetTests.swift)

/// CodexStatusIconSetTests.swift lines 9-12.
fn codex_colors() -> Colors {
    // struct-literal-ok: parity golden, every color from the Swift test spelled out
    Colors {
        loading: gray(0.6),
        attention: gray(0.7),
        danger: rgb(1.0, 0.4, 0.39),
        success: gray(0.8),
        accent: Some(gray(1.0)),
        working: None,
        unread: None,
        spinner: None,
    }
}

/// Line 19, `codexIsTheDefaultSetForEveryone`.
#[test]
fn codex_is_the_default_set_for_everyone() {
    assert_eq!(icon_set::DEFAULT, IconSet::Codex);
    let tunable = descriptors().into_iter().find(|d| d.key == icon_set::TUNABLE_KEY).unwrap();
    assert_eq!(tunable.default_source, DefaultSource::Fixed(TunableValue::Choice("codex".into())));
}

/// Line 24, `workSpinsInAGreyAndStandsStillAsARing`.
#[test]
fn work_spins_in_a_grey_and_stands_still_as_a_ring() {
    let spinning = make(State::WORKING, true, IconSet::Codex);
    assert_eq!(spinning, Plan::new(Glyph::Arc, Some(Animation::Spin), Tint::Spinner));
    let still = make(State::WORKING, false, IconSet::Codex);
    assert_eq!(still, Plan::new(vector(StaticStatusGlyph::Idle), None, Tint::Spinner));
    let grey = codex_colors().color_for(Tint::Spinner);
    assert!((grey.a - 0.66).abs() < 0.001 && grey.r == 1.0);
}

/// Line 34, `aStillLoaderStaysAStoppedArcNotTheWorkRing`.
#[test]
fn a_still_loader_stays_a_stopped_arc_not_the_work_ring() {
    let loader = make(State::BUSY, false, IconSet::Codex);
    assert_eq!(loader, Plan::new(Glyph::Arc, None, Tint::Loading));
}

/// Line 40, `doneIsCodexsBlueDotAndOnlyAnErrorIsRed`.
#[test]
fn done_is_codexs_blue_dot_and_only_an_error_is_red() {
    let plan = |s| make(s, true, IconSet::Codex);
    assert_eq!(plan(State::Success), Plan::new(vector(StaticStatusGlyph::Dot), None, Tint::Unread));
    let blue = codex_colors().color_for(Tint::Unread);
    let bytes: Vec<f64> =
        [blue.r, blue.g, blue.b, blue.a].iter().map(|c| (c * 255.0).round()).collect();
    assert_eq!(bytes, [57.0, 130.0, 245.0, 255.0]);
    assert_eq!(plan(State::Error), Plan::new(vector(StaticStatusGlyph::Info), None, Tint::Danger));
    assert_eq!(
        plan(PERMISSION),
        Plan::new(vector(StaticStatusGlyph::ShieldLine), None, Tint::Loading)
    );
    assert_eq!(plan(State::Idle), Plan::hidden());
}

/// Line 49, `waitingOnYouDrawsTheSharedDotNotATalkBubble` (arguments nil and .question).
#[test]
fn waiting_on_you_draws_the_shared_dot_not_a_talk_bubble() {
    for state in [WAITING_NONE, QUESTION] {
        let plan = make(state, true, IconSet::Codex);
        assert_ne!(plan.glyph, vector(StaticStatusGlyph::Waiting), "the talk bubble is back");
        assert_eq!(plan, Plan::new(vector(StaticStatusGlyph::Dot), None, Tint::Attention));
        assert_eq!(make(state, false, IconSet::Codex), plan);
    }
}

// MARK: StaticStatusGlyphStyleTests, StaticStatusGlyphScaleTests

const STATIC_GLYPHS: [StaticStatusGlyph; 6] = [
    StaticStatusGlyph::Idle,
    StaticStatusGlyph::Working,
    StaticStatusGlyph::Waiting,
    StaticStatusGlyph::Permission,
    StaticStatusGlyph::Done,
    StaticStatusGlyph::Error,
];

type GlyphMap = fn(StaticStatusGlyph) -> StaticStatusGlyph;

fn static_sets() -> [(IconSet, GlyphMap); 3] {
    [
        (IconSet::Still, |g| g),
        (IconSet::StillDots, StaticStatusGlyph::dots),
        (IconSet::StillPictograms, StaticStatusGlyph::pictograms),
    ]
}

/// StaticStatusGlyphStyleTests.swift line 29, `eachSetDrawsTheSixStatesApartByShape`: the
/// distinctness half (the coverage half rasterizes with CoreGraphics and stays in Swift).
#[test]
fn each_set_draws_the_six_states_apart() {
    for (set, pick) in static_sets() {
        let glyphs: Vec<_> = STATIC_GLYPHS.iter().map(|g| pick(*g)).collect();
        assert_eq!(glyphs.iter().collect::<HashSet<_>>().len(), glyphs.len(), "{set:?} repeats");
        let arts: HashSet<String> = glyphs
            .iter()
            .map(|g| format!("{:?}", g.path(Rect::new(0.0, 0.0, 20.0, 20.0)).ops))
            .collect();
        assert_eq!(arts.len(), glyphs.len(), "{set:?} draws two states alike");
    }
}

/// StaticStatusGlyphStyleTests.swift line 53, `everySetGlyphStaysInsideItsSquare`.
#[test]
fn every_set_glyph_stays_inside_its_square() {
    for (_, pick) in static_sets() {
        for glyph in STATIC_GLYPHS.map(pick) {
            for side in [10.0, 20.0, 30.0] {
                let rect = Rect::new(3.0, 5.0, side, side);
                let b = glyph.path(rect).bounding_box();
                let outer = rect.inset_by(-0.01, -0.01);
                assert!(b.width > 0.0 && b.height > 0.0, "{glyph:?} at {side}: empty");
                assert!(
                    b.min_x() >= outer.min_x()
                        && b.min_y() >= outer.min_y()
                        && b.max_x() <= outer.max_x()
                        && b.max_y() <= outer.max_y(),
                    "{glyph:?} at {side}: {b:?}"
                );
            }
        }
    }
}

/// StaticStatusGlyphStyleTests.swift line 63, `theSetsDrawDifferentShapesInTheSameThemeRole`.
#[test]
fn the_sets_draw_different_shapes_in_the_same_theme_role() {
    for glyph in STATIC_GLYPHS {
        let picks: Vec<_> = static_sets().iter().map(|(_, pick)| pick(glyph)).collect();
        let arts: HashSet<String> = picks
            .iter()
            .map(|g| format!("{:?}", g.path(Rect::new(0.0, 0.0, 20.0, 20.0)).ops))
            .collect();
        assert_eq!(arts.len(), picks.len(), "{glyph:?} is the same in two sets");
        assert!(picks.iter().all(|p| p.tint() == glyph.tint()), "{glyph:?} changes its role");
    }
}

/// StaticStatusGlyphStyleTests.swift line 72, `theDebugSwitchSelectsEachSetStillAndTheDefaultStaysCodex`.
#[test]
fn the_debug_switch_selects_each_set_still_and_the_default_stays_codex() {
    assert_eq!(icon_set::DEFAULT, IconSet::Codex);
    let states =
        [State::WORKING, WAITING_NONE, QUESTION, PERMISSION, AUTH, State::Success, State::Error];
    for (set, pick) in static_sets() {
        assert!(set.is_static() && !set.title().is_empty());
        for state in states {
            let glyph = pick(StaticStatusGlyph::from_state(state).unwrap());
            for animates in [true, false] {
                let plan = make(state, animates, set);
                assert_eq!(plan, Plan::new(vector(glyph), None, glyph.tint()), "{set:?} {state:?}");
            }
        }
        assert_eq!(make(State::Idle, true, set), Plan::hidden());
        let ring = make(State::Working { progress: Some(0.5) }, true, set);
        assert_eq!(ring.glyph, Glyph::ring(0.5));
    }
    assert!(!IconSet::Codex.is_static() && IconSet::Codex.static_glyph(State::Success).is_none());
}

/// StaticStatusGlyphScaleTests.swift line 20, `onlyTenDevicePixelsTakeThePixelArt`.
#[test]
fn only_ten_device_pixels_take_the_pixel_art() {
    for side in [10.0, 20.0, 30.0, 40.0, 50.0] {
        let path = StaticStatusGlyph::Idle.path(Rect::new(0.0, 0.0, side, side));
        // CG stores an ellipse as curves.
        let curves = path
            .ops
            .iter()
            .filter(|op| {
                matches!(op, PathOp::Curve { .. } | PathOp::Quad { .. } | PathOp::Ellipse { .. })
            })
            .count();
        if side == 10.0 {
            assert_eq!(curves, 0, "10 px: the pixel art");
            assert!(path.hinted && path.grid == 10.0);
        } else {
            assert!(curves > 0, "{side} px: the master's ring");
            assert!(!path.hinted && path.grid == 20.0);
        }
    }
}

/// StaticStatusGlyph.generated.swift `path(in:)`: the grid runs y-down from the top-left corner.
#[test]
fn a_glyph_path_places_the_grid_y_down() {
    let path = StaticStatusGlyph::Idle.path(Rect::new(3.0, 5.0, 20.0, 20.0));
    let t = path.transform;
    assert_eq!((t.a, t.b, t.c, t.d, t.tx, t.ty), (1.0, 0.0, 0.0, -1.0, 3.0, 25.0));
    let x1 = StaticStatusGlyph::Idle.path(Rect::new(0.0, 0.0, 10.0, 10.0)).transform;
    assert_eq!((x1.a, x1.d, x1.ty), (1.0, -1.0, 10.0));
}

// MARK: The glyph table against StaticStatusGlyph.generated.swift

const SWIFT_GLYPHS: &str = include_str!(
    "../../../../Packages/macOS/CmuxNext/Sources/CmuxNextDesign/StatusIndicator/StaticStatusGlyph.generated.swift"
);

/// The generator's `num` (gen-status-glyphs.py line 72).
fn num(value: f64) -> String {
    if value == value.trunc() {
        return format!("{}", value as i64);
    }
    let text = format!("{value:.3}");
    text.trim_end_matches('0').trim_end_matches('.').to_owned()
}

/// The generator's `angle` (line 137).
fn angle(degrees: f64) -> String {
    if degrees == 0.0 {
        return "0".into();
    }
    let sign = if degrees < 0.0 { "-" } else { "" };
    let share = degrees.abs() / 180.0;
    if degrees.abs() == 180.0 {
        format!("{sign}.pi")
    } else {
        format!("{sign}.pi * {}", num(share))
    }
}

/// The generator's `swift_ops` (line 109): one Rust op as the Swift line it generated.
fn swift_line(op: &Op) -> String {
    match *op {
        Op::Move(x, y) => format!("path.move(to: CGPoint(x: {}, y: {}))", num(x), num(y)),
        Op::Line(x, y) => format!("path.addLine(to: CGPoint(x: {}, y: {}))", num(x), num(y)),
        Op::Curve(c1x, c1y, c2x, c2y, x, y) => format!(
            "path.addCurve(to: CGPoint(x: {}, y: {}), control1: CGPoint(x: {}, y: {}), control2: CGPoint(x: {}, y: {}))",
            num(x),
            num(y),
            num(c1x),
            num(c1y),
            num(c2x),
            num(c2y)
        ),
        Op::Close => "path.closeSubpath()".into(),
        Op::Rect(x, y, w, h) => {
            format!(
                "path.addRect(CGRect(x: {}, y: {}, width: {}, height: {}))",
                num(x),
                num(y),
                num(w),
                num(h)
            )
        }
        Op::Circle(cx, cy, r) => format!(
            "path.addEllipse(in: CGRect(x: {}, y: {}, width: {}, height: {}))",
            num(cx - r),
            num(cy - r),
            num(2.0 * r),
            num(2.0 * r)
        ),
        Op::Arc(cx, cy, r, start, end) => format!(
            "path.addArc(center: CGPoint(x: {}, y: {}), radius: {}, startAngle: {}, endAngle: {}, clockwise: {})",
            num(cx),
            num(cy),
            num(r),
            angle(start),
            angle(end),
            end < start
        ),
    }
}

/// The Swift `path(in:)` cases: `(name, hinted)` to their lines.
fn swift_cases() -> HashMap<(String, bool), Vec<String>> {
    let mut cases = HashMap::new();
    let mut current: Option<(String, bool)> = None;
    for line in SWIFT_GLYPHS.lines() {
        let line = line.trim();
        if let Some(rest) = line.strip_prefix("case (.") {
            let (name, hinted) = rest.trim_end_matches("):").split_once(", ").unwrap();
            let key = (name.to_owned(), hinted == "true");
            cases.insert(key.clone(), Vec::new());
            current = Some(key);
        } else if let (true, Some(key)) = (line.starts_with("path."), current.as_ref()) {
            cases.get_mut(key).unwrap().push(line.to_owned());
        } else if line == "}" {
            current = None;
        }
    }
    cases
}

#[test]
fn every_glyph_op_matches_the_generated_swift() {
    let cases = swift_cases();
    assert_eq!(cases.len(), StaticStatusGlyph::ALL.len() * 2, "Swift has other cases");
    for glyph in StaticStatusGlyph::ALL {
        let (master, x1) = glyph.art();
        for (hinted, ops) in [(false, master), (true, x1)] {
            let swift = &cases[&(glyph.raw().to_owned(), hinted)];
            let rust: Vec<String> = ops.iter().map(swift_line).collect();
            assert_eq!(&rust, swift, "{} hinted={hinted}", glyph.raw());
        }
        let (m, x) = op_counts(glyph);
        assert_eq!(m, cases[&(glyph.raw().to_owned(), false)].len(), "{}", glyph.raw());
        assert_eq!(x, cases[&(glyph.raw().to_owned(), true)].len(), "{}", glyph.raw());
    }
}

#[test]
fn every_glyph_id_round_trips_and_keeps_the_swift_tint() {
    let swift_tints: HashMap<String, String> = SWIFT_GLYPHS
        .lines()
        .filter_map(|l| {
            let l = l.trim().strip_prefix("case .")?;
            let (name, tint) = l.split_once(": .")?;
            Some((name.to_owned(), tint.to_owned()))
        })
        .collect();
    let swift_names: Vec<&str> = SWIFT_GLYPHS
        .lines()
        .filter_map(|l| l.strip_prefix("    case "))
        .filter(|n| !n.contains(['.', '(', ' ']))
        .collect();
    let rust_names: Vec<&str> = StaticStatusGlyph::ALL.iter().map(|g| g.raw()).collect();
    assert_eq!(rust_names, swift_names, "allCases order");
    for glyph in StaticStatusGlyph::ALL {
        assert_eq!(StaticStatusGlyph::from_raw(glyph.raw()), Some(glyph));
        let wire = serde_json::to_value(glyph).unwrap();
        assert_eq!(wire, json!(glyph.raw()));
        assert_eq!(serde_json::from_value::<StaticStatusGlyph>(wire).unwrap(), glyph);
        assert_eq!(json!(glyph.tint()), json!(swift_tints[glyph.raw()]), "{}", glyph.raw());
        let reply = ok("status.static_glyph", json!({"glyph": glyph.raw()}));
        assert_eq!(reply["glyph"], json!(glyph.raw()));
        let (m, x) = op_counts(glyph);
        assert_eq!(reply["opCounts"], json!([m, x]));
    }
    assert_eq!(StaticStatusGlyph::from_raw("sparkle"), None);
    let all = ok("status.static_glyph", json!({}));
    assert_eq!(all["glyphs"].as_array().unwrap().len(), StaticStatusGlyph::ALL.len());
}

/// StaticStatusGlyph.swift lines 7-16: busy and paused have no glyph; auth draws permission's.
#[test]
fn glyph_for_state_golden() {
    assert_eq!(StaticStatusGlyph::from_state(State::BUSY), None);
    assert_eq!(StaticStatusGlyph::from_state(State::Paused { progress: None }), None);
    assert_eq!(StaticStatusGlyph::from_state(AUTH), Some(StaticStatusGlyph::Permission));
    assert_eq!(StaticStatusGlyph::from_state(QUESTION), Some(StaticStatusGlyph::Waiting));
    let reply = ok("status.static_glyph", json!({"state": {"state": "busy"}}));
    assert_eq!(reply["glyph"], Value::Null);
    let reply = ok(
        "status.static_glyph",
        json!({"state": {"state": "success"}, "set": "stillDots", "rect": {"x": 0, "y": 0, "width": 10, "height": 10}}),
    );
    assert_eq!(reply["glyph"], json!("dotsDone"));
    assert_eq!(reply["usesHinting"], json!(true));
}

// MARK: StaticStatusLookTests (CmuxNextDesignTests/StaticStatusLookTests.swift)

const LOOK_STATES: [State; 9] = [
    State::WORKING,
    State::BUSY,
    State::Paused { progress: None },
    WAITING_NONE,
    PERMISSION,
    QUESTION,
    AUTH,
    State::Error,
    State::Success,
];

/// Line 17, `theStaticLookDrawsTheStaticSetStillWhateverTheIconSet`.
#[test]
fn the_static_look_draws_the_static_set_still_whatever_the_icon_set() {
    for set in IconSet::ALL {
        for state in LOOK_STATES {
            let plan = make_full(state, true, set, true, false, WorkingLook::Spinner);
            assert_eq!(plan.animation, None, "{state:?} moves ({set:?})");
            match StaticStatusGlyph::from_state(state) {
                Some(glyph) => assert_eq!(plan, glyph.plan(), "{state:?} ({set:?})"),
                None => assert_ne!(plan.glyph, Glyph::None, "{state:?} draws nothing ({set:?})"),
            }
        }
        let idle = make_full(State::Idle, true, set, true, false, WorkingLook::Spinner);
        assert_eq!(idle, Plan::hidden());
    }
}

/// Line 32, `theShapesToggleGivesEveryStateItsOwnStillShape`.
#[test]
fn the_shapes_toggle_gives_every_state_its_own_still_shape() {
    let plans: Vec<Plan> = LOOK_STATES
        .iter()
        .map(|s| make_full(*s, true, IconSet::Codex, true, true, WorkingLook::Spinner))
        .collect();
    assert!(plans.iter().all(|p| p.animation.is_none()));
    let glyphs: HashSet<String> = plans.iter().map(|p| format!("{:?}", p.glyph)).collect();
    assert_eq!(glyphs.len(), LOOK_STATES.len(), "two states share a shape: {plans:?}");
}

/// Line 40, `staticComesFromTheSettingOrReduceMotion` (the config half; `Motion` stays Swift).
#[test]
fn static_comes_from_the_setting_or_reduce_motion() {
    let mut config = Config::default();
    assert!(!config.is_static());
    config.settings.animation = AnimationSetting::Static;
    assert!(config.is_static());
    config.settings.animation = AnimationSetting::Animated;
    config.reduce_motion = true;
    assert!(config.is_static());
    let reply = ok("status.appearance", json!({"config": {"reduceMotion": true}}));
    assert_eq!(reply["isStatic"], json!(true));
}

/// Line 55, `anIndicatorStandsStillOnTheStaticSetUnderReduceMotion` (the plan half).
#[test]
fn an_indicator_stands_still_on_the_static_set_under_reduce_motion() {
    let plan = |s| make_full(s, true, IconSet::Codex, true, false, WorkingLook::Spinner);
    assert_eq!(plan(State::WORKING), StaticStatusGlyph::Working.plan());
    assert_eq!(plan(PERMISSION), StaticStatusGlyph::Permission.plan());
}

/// Line 66, `waitingDrawsTheAttentionDotNotATalkBubble`.
#[test]
fn waiting_draws_the_attention_dot_not_a_talk_bubble() {
    let rect = Rect::new(0.0, 0.0, 20.0, 20.0);
    let dot = StaticStatusGlyph::Dot.path(rect);
    for kind in [None, Some(BlockedKind::Question)] {
        let state = State::Waiting { kind };
        for plan in [
            make_full(state, true, IconSet::Codex, true, false, WorkingLook::Spinner),
            make(state, true, IconSet::Still),
        ] {
            assert!(plan.tint == Tint::Attention && plan.animation.is_none());
            let Glyph::Mark { mark: StatusMark::Vector { glyph } } = plan.glyph else {
                panic!("not a glyph: {:?}", plan.glyph);
            };
            assert_eq!(glyph.path(rect), dot, "a talk bubble for {kind:?}");
        }
    }
    let permission = make_full(PERMISSION, true, IconSet::Codex, true, false, WorkingLook::Spinner);
    assert_eq!(permission, StaticStatusGlyph::Permission.plan());
}

// MARK: StatusWorkingLookTests (CmuxNextDesignTests/StatusWorkingLookTests.swift)

fn look_plan(state: State, look: WorkingLook, animates: bool, is_static: bool) -> Plan {
    make_full(state, animates, IconSet::Codex, is_static, false, look)
}

/// Line 14, `theSpinnerIsTheDefault`.
#[test]
fn the_spinner_is_the_default() {
    assert_eq!(WorkingLook::default(), WorkingLook::Spinner);
    let tunable = descriptors().into_iter().find(|d| d.key == "status.working").unwrap();
    assert_eq!(
        tunable.default_source,
        DefaultSource::Fixed(TunableValue::Choice("spinner".into()))
    );
}

/// Line 18, `workBreathesAsAnAccentDot`.
#[test]
fn work_breathes_as_an_accent_dot() {
    let w = State::WORKING;
    let breathe = look_plan(w, WorkingLook::Breathe, true, false);
    assert_eq!(breathe, Plan::new(Glyph::Dot, Some(Animation::Breathe), Tint::Working));
    let shimmer = look_plan(w, WorkingLook::Shimmer, true, false);
    assert_eq!(shimmer, Plan::new(Glyph::Dot, None, Tint::Working));
    let spinner = look_plan(w, WorkingLook::Spinner, true, false);
    assert_eq!(spinner, Plan::new(Glyph::Arc, Some(Animation::Spin), Tint::Spinner));
    let reply = ok(
        "status.working_look",
        json!({"look": "breathe", "state": {"state": "working"}, "plan": Plan::working(Tint::Spinner)}),
    );
    assert_eq!(
        reply["plan"],
        json!(Plan::new(Glyph::Dot, Some(Animation::Breathe), Tint::Working))
    );
    assert_eq!(reply["title"], json!("Breathing Dot"));
}

/// Line 27, `theWorkingSpinnerIsTheOriginalArcNeverSpokes`.
#[test]
fn the_working_spinner_is_the_original_arc_never_spokes() {
    assert_eq!(WORKING_GLYPH, Glyph::Arc);
    for set in IconSet::ALL {
        let plan = make(State::WORKING, true, set);
        assert!(plan.glyph != Glyph::Native && plan.animation != Some(Animation::Step), "{set:?}");
        if plan.animation == Some(Animation::Spin) || plan.glyph == Glyph::Arc {
            assert!(plan.glyph == Glyph::Arc && plan.animation == Some(Animation::Spin), "{set:?}");
        }
    }
}

/// Line 38, `aHiddenOrStillRowHoldsTheDotStill`.
#[test]
fn a_hidden_or_still_row_holds_the_dot_still() {
    let held = look_plan(State::WORKING, WorkingLook::Breathe, false, false);
    assert_eq!(held, Plan::new(Glyph::Dot, None, Tint::Working));
    let still = look_plan(State::WORKING, WorkingLook::Breathe, true, true);
    assert!(still.animation.is_none() && still.tint != Tint::Working);
}

/// Line 46, `loadingAndKnownProgressKeepTheirMarks`.
#[test]
fn loading_and_known_progress_keep_their_marks() {
    for look in WorkingLook::ALL {
        assert_eq!(look_plan(State::BUSY, look, true, false).glyph, Glyph::Arc, "{look:?}");
        let known = look_plan(State::Working { progress: Some(0.4) }, look, true, false);
        assert_eq!(known.glyph, Glyph::ring(0.4), "{look:?}");
    }
}

// MARK: StatusIndicatorSettleTests (CmuxNextDesignTests/StatusIndicatorSettleTests.swift)

/// Lines 11-17: the indicator's gray colors.
fn settle_colors() -> Colors {
    // struct-literal-ok: parity golden, every color from the Swift test spelled out
    let g = gray(0.5);
    Colors {
        loading: g,
        attention: g,
        danger: g,
        success: g,
        accent: Some(g),
        working: Some(g),
        unread: None,
        spinner: None,
    }
}

fn settle_success() -> Plan {
    Plan::new(Glyph::Check, None, Tint::Success)
}

/// Line 19, `aStillGlyphReplacingTheSettlingCheckDoesNotSettle` (arguments danger, attention dots).
#[test]
fn a_still_glyph_replacing_the_settling_check_does_not_settle() {
    for tint in [Tint::Danger, Tint::Attention] {
        let mut layer = SettleState::default();
        layer.apply(settle_success(), Config::default());
        layer.play(true, Some(&settle_colors()));
        assert!(layer.scale, "the check should settle");
        assert!(layer.tint, "the check should ease in from the accent");
        assert_eq!(tint_target(&Glyph::Check), Some(("glyph", "strokeColor")));
        layer.apply(Plan::new(Glyph::Dot, None, tint), Config::default());
        assert!(!layer.scale, "the replacing glyph still grows in");
        assert!(!layer.tint, "the replacing glyph still eases in from the accent");
    }
}

/// Line 38, `aColorChangeOnTheSameCheckKeepsItsSettle`.
#[test]
fn a_color_change_on_the_same_check_keeps_its_settle() {
    let mut layer = SettleState::default();
    layer.apply(settle_success(), Config::default());
    layer.play(true, Some(&settle_colors()));
    assert!(layer.scale);
    layer.apply(Plan::new(Glyph::Check, None, Tint::Accent), Config::default());
    assert!(layer.scale);
    let reply = ok(
        "status.appearance",
        json!({
            "colors": settle_colors(),
            "settle": {"steps": [
                {"apply": settle_success()}, {"play": true},
                {"apply": Plan::new(Glyph::Check, None, Tint::Accent)},
                {"apply": Plan::new(Glyph::Dot, None, Tint::Danger)},
            ]},
        }),
    );
    let trace = reply["settle"]["trace"].as_array().unwrap();
    assert_eq!(trace[1], json!({"scale": true, "tint": true}));
    assert_eq!(trace[2], json!({"rebuilt": false, "scale": true, "tint": true}));
    assert_eq!(trace[3], json!({"rebuilt": true, "scale": false, "tint": false}));
}

/// StatusIndicatorLayer+Settle.swift: no glyph plays nothing; no accent plays no tint; the
/// masks and dots have no tint target; a config change rebuilds.
#[test]
fn settle_golden() {
    let mut layer = SettleState::default();
    layer.play(true, Some(&settle_colors()));
    assert!(!layer.scale && !layer.tint);
    let mut no_accent = settle_colors();
    no_accent.accent = None;
    no_accent.working = None;
    layer.apply(settle_success(), Config::default());
    layer.play(true, Some(&no_accent));
    assert!(layer.scale && !layer.tint);
    for glyph in [Glyph::Native, Glyph::Braille, Glyph::Dots, Glyph::Bars, Glyph::None] {
        assert_eq!(tint_target(&glyph), None, "{glyph:?}");
    }
    assert_eq!(tint_target(&Glyph::Dot), Some(("glyph", "fillColor")));
    assert_eq!(tint_target(&vector(StaticStatusGlyph::Dot)), Some(("mark", "backgroundColor")));
    let config = Config { arc_length: 0.5, ..Config::default() };
    assert!(layer.apply(settle_success(), config));
    assert!(!layer.scale);
    assert!(!layer.apply(settle_success(), layer.config.clone()));
    assert_eq!(
        (SETTLE_SCALE, SETTLE_SCALE_KEY, SETTLE_TINT_KEY),
        (0.6, "settle.scale", "settle.tint")
    );
}

// MARK: StaticStatusIndicatorTests (CmuxNextAppTests/StaticStatusIndicatorTests.swift)

/// Line 65, `everyIndicatorNamesItsStateInEveryLook` (the labels; the view stays Swift).
#[test]
fn every_indicator_names_its_state_in_every_look() {
    let labels: Vec<&str> = LOOK_STATES.iter().map(|s| s.short_label().expect("a label")).collect();
    assert!(labels.iter().all(|l| !l.is_empty()));
    assert_eq!(labels.iter().collect::<HashSet<_>>().len(), LOOK_STATES.len(), "{labels:?}");
    assert_eq!(State::Idle.short_label(), None);
    let reply = ok("status.label", json!({"state": {"state": "waiting", "kind": "auth"}}));
    assert_eq!(reply["label"], json!("Sign-in needed"));
    assert_eq!(reply["blockedKind"], json!("auth"));
    assert_eq!(ok("status.label", json!({"state": {"state": "idle"}}))["label"], Value::Null);
}

/// Lines 79 and 90, `staticTabsDrawAStillMarkForEveryState` and
/// `theShapesToggleGivesEveryTabStateItsOwnMark` (the plans the tabs draw).
#[test]
fn static_tabs_draw_a_still_mark_for_every_state() {
    let tab_states = [
        State::WORKING,
        State::BUSY,
        WAITING_NONE,
        PERMISSION,
        QUESTION,
        AUTH,
        State::Error,
        State::Success,
    ];
    for state in tab_states {
        let plan = make_full(state, true, icon_set::DEFAULT, true, false, WorkingLook::Spinner);
        assert_eq!(plan.animation, None, "{state:?}");
        assert_ne!(plan.glyph, Glyph::Dot, "{state:?}: a dot told apart by color alone");
    }
    let shapes: HashSet<String> = tab_states
        .iter()
        .map(|s| {
            format!(
                "{:?}",
                make_full(*s, true, icon_set::DEFAULT, true, true, WorkingLook::Spinner).glyph
            )
        })
        .collect();
    assert_eq!(shapes.len(), tab_states.len());
}

// MARK: Settings (CmuxNextSettingsTests)

fn root(key: &str, value: Option<Value>) -> Value {
    let indicator = value.map(|v| json!({ key: v })).unwrap_or(json!({}));
    json!({"appearance": {"statusIndicator": indicator}})
}

const SCHEMA: &str = include_str!("../../../../schemas/settings/source/status-indicator.json");

fn schema_row(key: &str) -> Value {
    let schema: Value = serde_json::from_str(SCHEMA).unwrap();
    for list in schema["lists"].as_array().unwrap() {
        for row in list["rows"].as_array().unwrap() {
            if row["key"] == json!(key) {
                return row.clone();
            }
        }
    }
    panic!("no row {key}");
}

fn row_choices(row: &Value) -> Vec<String> {
    row["choices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["value"].as_str().unwrap().to_owned())
        .collect()
}

/// StatusIconSetSettingTests.swift line 24, `unsetKeepsTodaysSet`.
#[test]
fn unset_keeps_todays_set() {
    let (settings, diagnostics) = parse_settings(&root("iconSet", None));
    assert_eq!(settings.icon_set, None);
    assert_eq!(settings, Settings::default());
    assert!(diagnostics.is_empty());
    assert_eq!(IconSet::resolved(settings.icon_set.as_deref(), None), IconSet::Codex);
    assert_eq!(IconSet::resolved(None, None), icon_set::DEFAULT);
}

/// StatusIconSetSettingTests.swift line 33, `theSettingPicksTheSet`.
#[test]
fn the_setting_picks_the_set() {
    use IconSet::*;
    for set in [Current, Still, Symbols, SymbolsOutline, Pips, Rings, Badges, Signs, Codex] {
        let (settings, diagnostics) = parse_settings(&root("iconSet", Some(json!(set.raw()))));
        assert_eq!(settings.icon_set.as_deref(), Some(set.raw()));
        assert!(diagnostics.is_empty(), "{set:?}");
        assert_eq!(IconSet::resolved(settings.icon_set.as_deref(), None), set);
        let reply = ok("status.icon_set", json!({"setting": set.raw()}));
        assert_eq!(reply["set"], json!(set.raw()));
    }
}

/// StatusIconSetSettingTests.swift line 41, `aDebugOverrideWinsOverTheSetting`.
#[test]
fn a_debug_override_wins_over_the_setting() {
    let (settings, _) = parse_settings(&root("iconSet", Some(json!("signs"))));
    assert_eq!(
        IconSet::resolved(settings.icon_set.as_deref(), Some(IconSet::Rings)),
        IconSet::Rings
    );
    assert_eq!(IconSet::resolved(None, Some(IconSet::Current)), IconSet::Current);
    let reply = ok("status.icon_set", json!({"setting": "signs", "override": "rings"}));
    assert_eq!(reply["set"], json!("rings"));
}

/// StatusIconSetSettingTests.swift line 47, `aBadValueKeepsTheDefaultAndSaysWhy`.
#[test]
fn a_bad_icon_set_keeps_the_default_and_says_why() {
    let (settings, diagnostics) = parse_settings(&root("iconSet", Some(json!("sparkles"))));
    assert_eq!(settings.icon_set, None);
    assert!(diagnostics.iter().any(|d| d.path == "appearance.statusIndicator.iconSet"));
    // ConfigFieldReader.swift line 48: the message lists every raw value.
    let raws: Vec<String> = IconSet::ALL.iter().map(|s| format!("\"{}\"", s.raw())).collect();
    assert_eq!(diagnostics[0].message, format!("expected one of {}", raws.join(", ")));
}

/// StatusIconSetSettingTests.swift line 53, `aDebugOnlySetIsNotTheSettings`.
#[test]
fn a_debug_only_set_is_not_the_settings() {
    for set in IconSet::ALL.into_iter().filter(|s| s.is_debug_only()) {
        let (settings, diagnostics) = parse_settings(&root("iconSet", Some(json!(set.raw()))));
        assert_eq!(settings.icon_set, None);
        assert!(diagnostics.iter().any(|d| d.path == "appearance.statusIndicator.iconSet"));
        // StatusIndicatorConfigParser.swift line 31.
        assert_eq!(diagnostics[0].message, format!("\"{}\" is a Debug Settings set", set.raw()));
    }
}

/// StatusIconSetSettingTests.swift line 60, `theSettingsRowOffersRealSetsAndDefaultsToTheTunablesDefault`.
#[test]
fn the_settings_row_offers_real_sets_and_defaults_to_the_tunables_default() {
    let row = schema_row("appearance.statusIndicator.iconSet");
    assert_eq!(row["default"], json!(icon_set::DEFAULT.raw()));
    let choices = row_choices(&row);
    assert!(choices.iter().all(|c| IconSet::from_raw(c).is_some_and(|s| !s.is_debug_only())));
    assert_eq!(choices[0], IconSet::Codex.raw());
}

/// StatusIndicatorAnimationSettingTests.swift line 15, `animatedWhenUnset`.
#[test]
fn animated_when_unset() {
    let (settings, diagnostics) = parse_settings(&root("animation", None));
    assert_eq!(settings.animation, AnimationSetting::Animated);
    assert!(diagnostics.is_empty());
}

/// StatusIndicatorAnimationSettingTests.swift line 21, `staticAndAnimatedParse`.
#[test]
fn static_and_animated_parse() {
    let parsed = |v: &str| parse_settings(&root("animation", Some(json!(v)))).0.animation;
    assert_eq!(parsed("static"), AnimationSetting::Static);
    assert_eq!(parsed("animated"), AnimationSetting::Animated);
}

/// StatusIndicatorAnimationSettingTests.swift line 26, `aBadValueKeepsTheDefaultAndSaysWhy`.
#[test]
fn a_bad_animation_keeps_the_default_and_says_why() {
    let (settings, diagnostics) = parse_settings(&root("animation", Some(json!("blinky"))));
    assert_eq!(settings.animation, AnimationSetting::Animated);
    assert!(diagnostics.iter().any(|d| d.path == "appearance.statusIndicator.animation"));
    assert_eq!(diagnostics[0].message, "expected one of \"animated\", \"static\"");
    // A non-string is as bad (ConfigFieldReader.swift line 47).
    let (_, diagnostics) = parse_settings(&root("animation", Some(json!(3))));
    assert_eq!(diagnostics.len(), 1);
}

/// StatusIndicatorAnimationSettingTests.swift line 32, `theSettingsRowOffersBothAndDefaultsToAnimated`.
#[test]
fn the_settings_row_offers_both_and_defaults_to_animated() {
    let row = schema_row("appearance.statusIndicator.animation");
    assert_eq!(row["default"], json!("animated"));
    let raws: Vec<String> = AnimationSetting::ALL.iter().map(|a| a.raw().to_owned()).collect();
    assert_eq!(row_choices(&row), raws);
}

/// StatusIndicatorStyleDefaultTests.swift line 7, `thinArcIsTheDefaultAndPulsingDotRemainsSelectable`.
#[test]
fn thin_arc_is_the_default_and_pulsing_dot_remains_selectable() {
    let row = schema_row("appearance.statusIndicator.style");
    assert_eq!(row["default"], json!("arc"));
    let choices = row_choices(&row);
    assert!(choices.contains(&"dot".to_owned()));
    let raws: Vec<String> = Style::ALL.iter().map(|s| s.raw().to_owned()).collect();
    assert_eq!(choices, raws);
    for value in [None, Some("dot")] {
        let (settings, diagnostics) = parse_settings(&root("style", value.map(|v| json!(v))));
        assert_eq!(settings.style, if value.is_none() { Style::Arc } else { Style::Dot });
        assert!(diagnostics.is_empty());
    }
}

/// StatusIndicatorConfigParser.swift lines 36-39 with ConfigFieldReader.swift line 33: size and
/// thickness clamp to the schema's ranges and say so; the reader's diagnostics follow the
/// Debug-set one (line 49).
#[test]
fn size_and_thickness_clamp_golden() {
    let root = json!({"appearance": {"statusIndicator": {"size": 9, "thickness": 2, "iconSet": "stillDots", "style": "x"}}});
    let (settings, diagnostics) = parse_settings(&root);
    assert_eq!((settings.scale, settings.thickness), (1.5, 2.0));
    let got: Vec<(&str, &str)> =
        diagnostics.iter().map(|d| (d.path.as_str(), d.message.as_str())).collect();
    assert_eq!(
        got,
        [
            ("appearance.statusIndicator.iconSet", "\"stillDots\" is a Debug Settings set"),
            (
                "appearance.statusIndicator.style",
                "expected one of \"arc\", \"native\", \"dot\", \"braille\", \"none\""
            ),
            ("appearance.statusIndicator.size", "clamped to 0.5...1.5"),
        ]
    );
    let (_, d) = parse_settings(&json!({"appearance": {"statusIndicator": {"thickness": "wide"}}}));
    assert_eq!(d[0].message, "expected a number");
    let (_, d) = parse_settings(&json!({"appearance": {"statusIndicator": {"thickness": 0}}}));
    assert_eq!(d[0].message, "clamped to 0.5...4.0");
    for key in ["size", "thickness"] {
        let row = schema_row(&format!("appearance.statusIndicator.{key}"));
        let (lo, hi) = if key == "size" { SIZE_RANGE } else { THICKNESS_RANGE };
        // schemas/settings/source/status-indicator.json lines 245-247 and 261-263: the range is
        // `{"min", "max", "step", "unit"}`, not a pair.
        let range = (row["range"]["min"].as_f64(), row["range"]["max"].as_f64());
        assert_eq!(range, (Some(lo), Some(hi)), "{key}");
    }
    let reply = ok("status.appearance", json!({"root": root}));
    assert_eq!(reply["diagnostics"].as_array().unwrap().len(), 3);
    assert_eq!(reply["iconSet"], json!("codex"));
}

// MARK: Config, colors, geometry (StatusIndicatorAppearance.swift, StatusIndicatorLayer.swift)

/// StatusIndicatorAppearance.swift lines 12-93: the defaults and `style(hint:)`.
#[test]
fn config_defaults_golden() {
    let c = Config::default();
    assert_eq!(
        (c.arc_length, c.track_opacity, c.dot_scale, c.pulse_low, c.native_steps),
        (0.72, 0.22, 0.5, 0.35, 8)
    );
    assert_eq!((c.settings.scale, c.settings.thickness), (1.0, 1.5));
    assert_eq!(
        (c.icon_set, c.working_look, c.animates_loops),
        (IconSet::Current, WorkingLook::Spinner, true)
    );
    assert_eq!(Config::BREATH_LOW, 0.3);
    assert_eq!(c.style(None), Style::Arc);
    assert_eq!(c.style(Some(Style::Dot)), Style::Dot);
    let mut o = c;
    o.style_override = Some(Style::Braille);
    assert_eq!(o.style(Some(Style::Dot)), Style::Braille);
    assert_eq!((Config::native_steps_from(7.5), Config::native_steps_from(7.4)), (8, 7));
    let reply =
        ok("status.appearance", json!({"config": {"styleOverride": "native"}, "hint": "dot"}));
    assert_eq!(reply["style"], json!("native"));
}

/// StatusIndicatorLayer.swift lines 77-89, `color(for:)`.
#[test]
fn color_for_golden() {
    let mut colors = codex_colors();
    colors.accent = None;
    assert_eq!(colors.color_for(Tint::Accent), colors.loading);
    assert_eq!(colors.color_for(Tint::Working), colors.loading);
    let spinner = colors.color_for(Tint::Spinner);
    assert_eq!((spinner.r, spinner.a), (0.6, 0.66));
    colors.accent = Some(gray(0.9));
    colors.working = Some(gray(0.2));
    assert_eq!(colors.color_for(Tint::Working), gray(0.2));
    colors.spinner = Some(gray(0.1));
    colors.unread = Some(gray(0.3));
    assert_eq!(
        (colors.color_for(Tint::Spinner), colors.color_for(Tint::Unread)),
        (gray(0.1), gray(0.3))
    );
    for (tint, want) in [
        (Tint::Loading, colors.loading),
        (Tint::Attention, colors.attention),
        (Tint::Danger, colors.danger),
        (Tint::Success, colors.success),
    ] {
        assert_eq!(colors.color_for(tint), want);
    }
    let reply = ok("status.appearance", json!({"colors": codex_colors()}));
    assert_eq!(reply["colors"].as_object().unwrap().len(), Tint::ALL.len());
}

/// StatusIndicatorLayer.swift lines 236-247, `glyphRect`.
#[test]
fn glyph_rect_golden() {
    let bounds = Rect::new(0.0, 0.0, 16.0, 20.0);
    let mut config = Config::default();
    assert_eq!(
        glyph_rect(bounds, &Glyph::Arc, &config, Some(4.0)),
        Rect::new(0.0, 2.0, 16.0, 16.0)
    );
    assert_eq!(glyph_rect(bounds, &Glyph::Dot, &config, Some(4.0)), Rect::new(4.0, 6.0, 8.0, 8.0));
    assert!((dot_art_share() - 0.6).abs() < 1e-12);
    let r = glyph_rect(bounds, &vector(StaticStatusGlyph::Dot), &config, Some(6.0));
    assert!((r.width - 10.0).abs() < 1e-9 && (r.mid_x() - 8.0).abs() < 1e-9);
    config.settings.scale = 0.5;
    assert_eq!(glyph_rect(bounds, &Glyph::Check, &config, None), Rect::new(4.0, 6.0, 8.0, 8.0));
    let reply = ok(
        "status.appearance",
        json!({"glyph": {"kind": "ring", "progress": 0.25}, "bounds": {"x": 0, "y": 0, "width": 16, "height": 16}}),
    );
    assert_eq!(reply["shape"]["strokeEnd"], json!(0.25));
    assert_eq!(reply["shape"]["trackOpacity"], json!(0.22));
    assert_eq!(reply["tintTarget"], json!({"layer": "glyph", "keyPath": "strokeColor"}));
}

/// StatusGlyphGeometry.swift: the ring, check, dot and repeated element.
#[test]
fn geometry_golden() {
    let rect = Rect::new(0.0, 0.0, 20.0, 10.0);
    let PathOp::Arc { cx, cy, radius, start, end, clockwise } = ring_path(rect, 2.0) else {
        panic!("not an arc")
    };
    assert_eq!((cx, cy, radius, clockwise), (10.0, 5.0, 4.0, true));
    assert_eq!(
        (start, end),
        (std::f64::consts::FRAC_PI_2, std::f64::consts::FRAC_PI_2 - 2.0 * std::f64::consts::PI)
    );
    let PathOp::Arc { radius, .. } = ring_path(Rect::new(0.0, 0.0, 1.0, 1.0), 4.0) else {
        panic!()
    };
    assert_eq!(radius, 0.0);
    assert_eq!(check_rect(Rect::new(0.0, 0.0, 100.0, 50.0)), Rect::new(16.0, 10.0, 68.0, 30.0));
    assert_eq!(dot_rect(Rect::new(0.0, 0.0, 20.0, 20.0), 0.5), Rect::new(5.0, 5.0, 10.0, 10.0));
    let (dots, step) = repeated_element(16.0, 16.0, false);
    assert_eq!((dots, step), (Rect::new(0.0, 6.0, 4.0, 4.0), 6.0));
    let (bar, step) = repeated_element(100.0, 100.0, true);
    assert!((bar.width - 18.0).abs() < 1e-9 && (step - 30.6).abs() < 1e-9);
    assert!((bar.height - 70.0).abs() < 1e-9 && (bar.y - 15.0).abs() < 1e-9);
    // total = 3w + 2(step - w) = 54 + 25.2.
    assert!((bar.x - (100.0 - 79.2) / 2.0).abs() < 1e-9);
}

/// StatusIndicatorTunables.swift: the nine knobs, in order, with their ranges and defaults.
#[test]
fn tunables_golden() {
    let all = descriptors();
    let keys: Vec<&str> = all.iter().map(|d| d.key.as_str()).collect();
    assert_eq!(
        keys,
        [
            "status.indicator.style",
            "status.indicator.arcLength",
            "status.indicator.trackOpacity",
            "status.indicator.dotScale",
            "status.indicator.pulseLow",
            "status.indicator.nativeSteps",
            "status.iconSet",
            "status.working",
            "status.static.shapes",
        ]
    );
    assert!(all.iter().all(|d| d.section.id == "status"));
    let TunableKind::Choice(sets) = &all[6].kind else { panic!() };
    assert_eq!(sets.len(), IconSet::ALL.len());
    assert_eq!(all[5].default_source, DefaultSource::Fixed(TunableValue::Number(8.0)));
    assert_eq!(all[8].default_source, DefaultSource::Fixed(TunableValue::Bool(false)));
    assert_eq!(all[1].code_name.as_deref(), Some("StatusIndicatorTunables.arcLength"));
    let reply = ok("status.appearance", json!({}));
    assert_eq!(reply["tunables"].as_array().unwrap().len(), 9);
}

// MARK: Spinner (SpinnerClock.swift, BrailleSpinnerImage.swift, NativeSpinnerImage.swift)

/// SpinnerClock.swift: a loop's phase follows the wall clock, so every spinner turns together.
#[test]
fn spinner_clock_golden() {
    assert_eq!(spinner::phase(1000.25, 1.0), 0.25);
    assert_eq!(spinner::begin_time(100.0, 1000.25, 1.0), 99.75);
    assert_eq!(spinner::begin_time(100.0, 1000.25, 0.0), 100.0);
    assert_eq!(spinner::phase(-0.25, 1.0), 0.75);
    let reply =
        ok("status.spinner_frame", json!({"mediaTime": 100, "unixTime": 1000.25, "cycle": 1}));
    assert_eq!((reply["phase"].clone(), reply["beginTime"].clone()), (json!(0.25), json!(99.75)));
    assert_eq!(reply["frames"].as_array().unwrap().len(), 10);
    assert_eq!(reply["frames"][0], json!("⠋"));
}

/// BrailleSpinnerImage.swift and NativeSpinnerImage.swift: sizes, keys, fit and normalization.
#[test]
fn spinner_sizes_golden() {
    assert_eq!(spinner::pixels(10.0, 2.0), Some(20));
    assert_eq!(spinner::pixels(0.2, 2.0), None);
    assert_eq!(spinner::native_key(20, 2.0), 162);
    assert_eq!(spinner::braille_fit(20, 50.0, 80.0), Some(0.25));
    assert_eq!(spinner::braille_fit(20, 0.0, 80.0), None);
    assert_eq!(spinner::braille_origin(20, 1.0, 2.0, 10.0, 14.0), (4.0, 1.0));
    assert_eq!(spinner::normalize(&[0, 0], spinner::MaskKind::Native), None);
    assert_eq!(spinner::normalize(&[255, 10], spinner::MaskKind::Braille), Some(vec![255, 10]));
    // NativeSpinnerImage.swift lines 61-62: 50 * (255 / 100) is 127.49999999999999 in Double, so
    // `.rounded()` gives 127.
    assert_eq!(spinner::normalize(&[100, 50], spinner::MaskKind::Native), Some(vec![255, 127]));
    let reply = ok(
        "status.spinner_frame",
        json!({"side": 10, "scale": 2, "cell": {"width": 50, "height": 80}, "mask": [100, 50], "maskKind": "native"}),
    );
    assert_eq!(reply["pixels"], json!(20));
    assert_eq!(reply["fontSize"], json!(25.0));
    assert_eq!(reply["mask"], json!([255, 127]));
}

// MARK: Mark art (StatusMark+Drawing.swift)

#[test]
fn mark_art_golden() {
    let rect = Rect::new(0.0, 0.0, 20.0, 20.0);
    let badge = mark_art::draws(&StatusMark::badge(Container::Circle, Some(Figure::Check)), rect);
    assert!(matches!(badge[0], Draw::Fill { blend: Blend::Normal, .. }));
    assert!(badge[1..].iter().all(|d| match d {
        Draw::Fill { blend, .. } | Draw::Stroke { blend, .. } => *blend == Blend::Clear,
        _ => false,
    }));
    let letter = mark_art::draws(&StatusMark::letter("W"), rect);
    let Draw::Letter { font_size, .. } = &letter[1] else { panic!() };
    assert!((font_size - 12.4).abs() < 1e-9);
    let vector = mark_art::draws(&StatusMark::vector(StaticStatusGlyph::Dot), rect);
    assert_eq!(vector.len(), 1);
    assert_eq!(mark_art::ink_bounds(&[0, 200, 0, 0], 2, 2), Some(Rect::new(1.0, 1.0, 1.0, 1.0)));
    assert_eq!(mark_art::ink_bounds(&[0, 0], 2, 1), None);
    let reply =
        ok("status.mark_art", json!({"mark": {"kind": "symbol", "name": "bolt"}, "pixels": 10}));
    assert_eq!(reply["draws"][0]["pointSize"], json!(8.0));
    assert_eq!(
        ok("status.mark_art", json!({"mark": {"kind": "letter", "letter": "A"}, "pixels": 0}))["draws"],
        Value::Null
    );
    assert_ne!(
        call("status.mark_art", r#"{"mark":{"kind":"letter","letter":"A"}}"#).0,
        CMUX_DESIGN_OK
    );
}

// MARK: Dispatch

#[test]
fn every_status_op_is_registered() {
    let cases = [
        ("status.plan", json!({"state": {"state": "working"}, "set": "codex"})),
        ("status.plan_still", json!({"state": {"state": "error"}})),
        ("status.icon_set", json!({"state": {"state": "success"}})),
        ("status.static_glyph", json!({})),
        ("status.label", json!({"state": {"state": "busy", "progress": 2}})),
        ("status.working_look", json!({"state": {"state": "busy"}, "plan": Plan::hidden()})),
        ("status.spinner_frame", json!({})),
        ("status.mark_art", json!({"mark": {"kind": "vector", "glyph": "dot"}, "pixels": 10})),
        ("status.appearance", json!({})),
    ];
    for (op, request) in cases {
        ok(op, request);
    }
    let plan = ok("status.plan", json!({"state": {"state": "working"}, "set": "codex"}));
    assert_eq!(plan, json!(Plan::working(Tint::Spinner)));
    assert_eq!(
        ok("status.label", json!({"state": {"state": "busy", "progress": 2}}))["progress"],
        json!(1.0)
    );
    let still = ok("status.plan_still", json!({"state": {"state": "error"}}));
    assert_eq!(still["dots"], json!(Plan::new(Glyph::Dot, None, Tint::Danger)));
    assert_ne!(call("status.nope", "{}").0, CMUX_DESIGN_OK);
}
