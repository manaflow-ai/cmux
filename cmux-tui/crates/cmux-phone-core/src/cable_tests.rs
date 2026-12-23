//! The Cable driver's rules: edge swipes, the keymap through CoreDevice's one-key-per-event
//! keyboard, the paste path, and readiness from the helper's answers (an ABI or protocol mismatch
//! is unavailable, never an error), which Automatic's choice then falls back on.
use super::*;
use crate::connection::{self, CableFacts, Connection, Preference, Reason};
use serde_json::json;

/// The iPhone 16 Plus's screen in points.
const SCREEN: (f64, f64) = (430.0, 932.0);
const UDID: &str = "00008140-001E3C840E8B001C";

fn input(value: Value) -> HidInput {
    serde_json::from_value(value).unwrap()
}

fn touches(plan: &Plan) -> Vec<(f64, f64, Phase, Edge)> {
    plan.steps
        .iter()
        .filter_map(|step| match step.event {
            Event::Touch { x, y, phase, edge } => Some((x, y, phase, edge)),
            _ => None,
        })
        .collect()
}

fn keys(plan: &Plan) -> Vec<(u16, bool)> {
    plan.steps
        .iter()
        .filter_map(|step| match step.event {
            Event::Key { usage, down } => Some((usage, down)),
            _ => None,
        })
        .collect()
}

fn swipe(from: (f64, f64), to: (f64, f64)) -> Plan {
    let value = json!({"kind": "swipe", "from_x": from.0, "from_y": from.1, "to_x": to.0, "to_y": to.1, "seconds": 0.3});
    plan(&input(value), SCREEN, Layout::Us).unwrap()
}

// MARK: edge swipes

/// Round 3 on the 16 Plus: a swipe up from (0.5, 0.992) with `edge: none` did not go Home. The
/// swipe from the bottom edge carries `edge: bottom` on every event, down to up.
#[test]
fn a_swipe_up_from_the_bottom_edge_is_a_bottom_edge_swipe() {
    let plan = swipe((215.0, 931.0), (215.0, 400.0));
    let all = touches(&plan);
    assert!(all.len() >= 3);
    assert!(all.iter().all(|(_, _, _, edge)| *edge == Edge::Bottom), "{all:?}");
    assert_eq!(all.first().unwrap().2, Phase::Down);
    assert_eq!(all.last().unwrap().2, Phase::Up);
    assert!(all.iter().skip(1).take(all.len() - 2).all(|t| t.2 == Phase::Move));
    // Unit square, top-left origin: the start is at the bottom, the end higher up.
    let (x, y, _, _) = all[0];
    assert!((x - 0.5).abs() < 1e-9 && y > 0.99, "{x} {y}");
    assert!(all.last().unwrap().1 < 0.45);
}

#[test]
fn each_edge_reads_from_where_the_swipe_starts_and_where_it_goes() {
    assert_eq!(swipe_edge(SCREEN, (215.0, 932.0), (215.0, 500.0)), Edge::Bottom);
    assert_eq!(swipe_edge(SCREEN, (380.0, 0.0), (380.0, 400.0)), Edge::Top);
    assert_eq!(swipe_edge(SCREEN, (2.0, 400.0), (300.0, 400.0)), Edge::Left);
    assert_eq!(swipe_edge(SCREEN, (429.0, 400.0), (100.0, 400.0)), Edge::Right);
    // Moving along or toward the edge, or starting well inside: a plain swipe.
    assert_eq!(swipe_edge(SCREEN, (215.0, 931.0), (215.0, 932.0)), Edge::None);
    assert_eq!(swipe_edge(SCREEN, (5.0, 400.0), (0.0, 400.0)), Edge::None);
    assert_eq!(swipe_edge(SCREEN, (215.0, 800.0), (215.0, 200.0)), Edge::None);
    // Home Screen paging (round 3: lands with no edge).
    assert_eq!(touches(&swipe((365.0, 466.0), (65.0, 466.0)))[0].3, Edge::None);
    // A corner start picks the nearer edge.
    assert_eq!(swipe_edge(SCREEN, (1.0, 925.0), (200.0, 400.0)), Edge::Left);
}

#[test]
fn a_drag_from_an_edge_is_an_edge_swipe_too() {
    let value = json!({"kind": "drag", "from_x": 215.0, "from_y": 932.0, "to_x": 215.0, "to_y": 600.0, "seconds": 0.4, "hold": 0.2});
    let plan = plan(&input(value), SCREEN, Layout::Us).unwrap();
    assert!(touches(&plan).iter().all(|t| t.3 == Edge::Bottom));
    // The hold rides on the down event.
    assert!(plan.steps[0].after_ms >= 200, "{:?}", plan.steps[0]);
}

#[test]
fn home_is_the_button_and_the_app_switcher_the_bottom_edge_swipe_that_rests() {
    let home =
        plan(&input(json!({"kind": "button", "button": "home"})), SCREEN, Layout::Us).unwrap();
    assert_eq!(
        home.steps,
        vec![
            Step {
                event: Event::Button { page: 0x0C, usage: 0x40, down: true },
                after_ms: BUTTON_MS
            },
            Step { event: Event::Button { page: 0x0C, usage: 0x40, down: false }, after_ms: 0 },
        ]
    );
    let switcher =
        plan(&input(json!({"kind": "button", "button": "app-switch"})), SCREEN, Layout::Us)
            .unwrap();
    let all = touches(&switcher);
    assert!(all.iter().all(|t| t.3 == Edge::Bottom));
    let rest = &switcher.steps[switcher.steps.len() - 2];
    assert_eq!(rest.after_ms, APP_SWITCH_HOLD_MOVE_MS);
    assert!(matches!(rest.event, Event::Touch { phase: Phase::Move, .. }));
}

/// The 16 Plus on iOS 27.2 over Cable: a 250 ms flick to y 0.45 that rested 600 ms went Home 6 of
/// 6; a slow drag to about y 0.6 then held opened the switcher. A still hold (one move, then no
/// event until the lift) went Home once the helper had sent any other drag, so the hold is moves
/// that wobble in place. The switcher plan drags up slowly, ends held around 0.6 or lower on the
/// screen, keeps the finger reporting while it holds, and lifts where it held.
#[test]
fn the_app_switcher_drags_up_slowly_to_about_0_6_and_holds_before_lifting() {
    let switcher =
        plan(&input(json!({"kind": "button", "button": "app-switch"})), SCREEN, Layout::Us)
            .unwrap();
    let all = touches(&switcher);
    let steps = &switcher.steps;
    assert_eq!(all.len(), steps.len());
    assert!(all.iter().all(|t| t.3 == Edge::Bottom), "{all:?}");
    // Down at the bottom edge's middle; up last.
    assert_eq!(all[0].2, Phase::Down);
    assert!((all[0].0 - 0.5).abs() < 1e-9 && all[0].1 > 0.99, "{:?}", all[0]);
    assert_eq!(all.last().unwrap().2, Phase::Up);
    assert!(all[1..all.len() - 1].iter().all(|t| t.2 == Phase::Move));
    // Never above 0.55 of the screen (the flick's 0.45 went Home).
    assert!(all.iter().all(|t| t.1 >= 0.55), "{all:?}");

    // The drag: from the down to the first point within 0.01 of where it lifts.
    let top = all.last().unwrap().1;
    let reached = all.iter().position(|t| (t.1 - top).abs() < 0.01).unwrap();
    let ys: Vec<f64> = all[..=reached].iter().map(|t| t.1).collect();
    assert!(ys.windows(2).all(|w| w[1] < w[0] && w[0] - w[1] <= 0.05), "slow and upward: {ys:?}");
    let drag_ms: u32 = steps[..reached].iter().map(|s| s.after_ms).sum();
    assert!(drag_ms >= 300, "the drag takes {drag_ms} ms");

    // The hold: at least 600 ms at the top, every gap short (no still finger), barely moving.
    let hold = &steps[reached..steps.len() - 1];
    let hold_ms: u32 = hold.iter().map(|s| s.after_ms).sum();
    assert!(hold_ms >= 600, "holds {hold_ms} ms");
    assert!(hold.iter().all(|s| s.after_ms <= 100), "{hold:?}");
    assert!(hold.len() >= 6, "{} hold events", hold.len());
    assert!(all[reached..].iter().all(|t| (t.1 - top).abs() <= 0.005), "{all:?}");
    let (_, last_hold_y, ..) = all[all.len() - 2];
    assert!((last_hold_y - top).abs() <= 0.005);

    let total: u32 = steps.iter().map(|s| s.after_ms).sum();
    assert_eq!((steps.len(), total), (29, 996));
}

#[test]
fn a_tap_is_down_and_up_in_the_unit_square_and_outside_is_refused() {
    let tap =
        plan(&input(json!({"kind": "tap", "x": 215.86, "y": 770.76})), SCREEN, Layout::Us).unwrap();
    let all = touches(&tap);
    assert_eq!(all.len(), 2);
    assert!((all[0].0 - 0.502).abs() < 1e-3 && (all[0].1 - 0.827).abs() < 1e-3);
    assert_eq!((all[0].2, all[1].2), (Phase::Down, Phase::Up));
    assert_eq!(tap.steps[0].after_ms, TAP_MS);
    let outside = plan(&input(json!({"kind": "tap", "x": 500.0, "y": 10.0})), SCREEN, Layout::Us);
    assert_eq!(outside, Err(PlanError::OutsideScreen));
    let moved = plan(&input(json!({"kind": "move", "x": 5.0, "y": 5.0})), SCREEN, Layout::Us);
    assert!(matches!(moved, Err(PlanError::Unsupported(_))));
}

#[test]
fn a_swipes_timing_adds_up_to_its_length() {
    let plan = swipe((365.0, 466.0), (65.0, 466.0));
    let total: u32 = plan.steps.iter().map(|s| s.after_ms).sum();
    assert!((290..=310).contains(&total), "{total}");
}

// MARK: keys

/// Round 3 typed "hi" as usages 0x0B and 0x0C; the keymap is the Bluetooth keyboard's.
#[test]
fn text_types_key_by_key_with_the_phones_layout() {
    let us = plan(&input(json!({"kind": "text", "text": "hi"})), SCREEN, Layout::Us).unwrap();
    assert_eq!(keys(&us), vec![(0x0B, true), (0x0B, false), (0x0C, true), (0x0C, false)]);
    assert!(us.paste.is_none());
    // German QWERTZ: z is the U.S. Y key (0x1C).
    let de = plan(&input(json!({"kind": "text", "text": "z"})), SCREEN, Layout::De).unwrap();
    assert_eq!(keys(&de), vec![(0x1C, true), (0x1C, false)]);
    // French AZERTY: a is the U.S. Q key (0x14).
    let fr = plan(&input(json!({"kind": "text", "text": "a"})), SCREEN, Layout::Fr).unwrap();
    assert_eq!(keys(&fr), vec![(0x14, true), (0x14, false)]);
}

/// CoreDevice's keyboard takes one key per event: a modifier is a key held around the chord.
#[test]
fn modifiers_are_keys_held_around_the_chord() {
    let capital = plan(&input(json!({"kind": "text", "text": "H"})), SCREEN, Layout::Us).unwrap();
    assert_eq!(keys(&capital), vec![(0xE1, true), (0x0B, true), (0x0B, false), (0xE1, false)]);
    // é on U.S.: Option-E (the accent key), then e.
    let accent = plan(&input(json!({"kind": "text", "text": "é"})), SCREEN, Layout::Us).unwrap();
    assert_eq!(
        keys(&accent),
        vec![(0xE2, true), (0x08, true), (0x08, false), (0xE2, false), (0x08, true), (0x08, false)]
    );
    // Command-Shift-A on French: Command and Shift held, the AZERTY A key, released in reverse.
    let shortcut = plan(
        &input(json!({"kind": "key", "key": "a", "modifiers": ["command", "shift"]})),
        SCREEN,
        Layout::Fr,
    )
    .unwrap();
    assert_eq!(
        keys(&shortcut),
        vec![(0xE1, true), (0xE3, true), (0x14, true), (0x14, false), (0xE3, false), (0xE1, false)]
    );
    let repeated =
        plan(&input(json!({"kind": "key", "key": "delete", "repeat": 3})), SCREEN, Layout::Us)
            .unwrap();
    assert_eq!(keys(&repeated).len(), 6);
    assert!(keys(&repeated).iter().all(|(usage, _)| *usage == 0x2A));
}

#[test]
fn text_no_key_types_or_long_text_is_pasted_with_command_v() {
    let emoji = plan(&input(json!({"kind": "text", "text": "ok 👍"})), SCREEN, Layout::Us).unwrap();
    assert_eq!(emoji.paste.as_deref(), Some("ok 👍"));
    assert_eq!(keys(&emoji), vec![(0xE3, true), (0x19, true), (0x19, false), (0xE3, false)]);
    assert_eq!(emoji.steps.last().unwrap().after_ms, PASTE_SETTLE_MS);
    let long = "a".repeat(PASTE_AFTER + 1);
    let pasted = plan(&input(json!({"kind": "text", "text": long})), SCREEN, Layout::Us).unwrap();
    assert_eq!(pasted.paste.as_deref(), Some(long.as_str()));
    let typed =
        plan(&input(json!({"kind": "text", "text": "a".repeat(PASTE_AFTER)})), SCREEN, Layout::Us)
            .unwrap();
    assert!(typed.paste.is_none());
}

#[test]
fn the_plan_reply_is_the_helpers_step_shape() {
    let reply = plan_reply(json!({"kind": "text", "text": "h"}), SCREEN, Layout::Us);
    assert_eq!(
        reply,
        json!({"steps": [
            {"key": {"usage": 0x0B, "down": true}, "after_ms": KEY_MS},
            {"key": {"usage": 0x0B, "down": false}, "after_ms": KEY_MS},
        ]})
    );
    let swipe = plan_reply(
        json!({"kind": "swipe", "from_x": 215.0, "from_y": 932.0, "to_x": 215.0, "to_y": 500.0}),
        SCREEN,
        Layout::Us,
    );
    assert_eq!(swipe["steps"][0]["touch"]["edge"], "bottom");
    assert_eq!(swipe["steps"][0]["touch"]["phase"], "down");
    assert_eq!(plan_reply(json!({"kind": "nope"}), SCREEN, Layout::Us)["error"], "unsupported");
    assert_eq!(
        plan_reply(json!({"kind": "tap", "x": -1.0, "y": 0.0}), SCREEN, Layout::Us)["error"],
        "outside_screen"
    );
    assert_eq!(
        plan_reply(json!({"kind": "button", "button": "eject"}), SCREEN, Layout::Us)["what"],
        "the eject button"
    );
}

// MARK: readiness

fn hello() -> Hello {
    Hello {
        protocol: Some(HELPER_PROTOCOL),
        loaded: true,
        stage: None,
        error: None,
        core_device: Some("699.4".into()),
        shim_abi: Some(2),
        expected_shim_abi: Some(2),
    }
}

fn phone() -> Vec<HelperDevice> {
    vec![HelperDevice { udid: UDID.into(), name: "iPhone".into(), identifier: "6A3C".into() }]
}

const OPEN: Opened = Opened { ok: true, error: None };

#[test]
fn a_loaded_helper_that_knows_and_opened_the_phone_is_ready() {
    assert_eq!(readiness(Some(&hello()), Some(&phone()), Some(&OPEN), UDID), Readiness::Ready);
    // The app's udid in another case, or CoreDevice's identifier, is the same phone.
    assert_eq!(
        readiness(Some(&hello()), Some(&phone()), Some(&OPEN), &UDID.to_lowercase()),
        Readiness::Ready
    );
    assert_eq!(readiness(Some(&hello()), Some(&phone()), Some(&OPEN), "6a3c"), Readiness::Ready);
}

/// The shim's ABI is not the one the helper was built for: unavailable, never ready, never an
/// error, whatever the rest says.
#[test]
fn an_abi_mismatch_fails_soft() {
    let mismatch = Hello { shim_abi: Some(1), ..hello() };
    let incompatible = Readiness::Unavailable { why: Unavailable::Incompatible };
    assert_eq!(readiness(Some(&mismatch), Some(&phone()), Some(&OPEN), UDID), incompatible);
    let refused = Hello {
        loaded: false,
        stage: Some("abi".into()),
        error: Some("shim ABI 1, helper wants 2".into()),
        shim_abi: Some(1),
        ..hello()
    };
    assert_eq!(readiness(Some(&refused), None, None, UDID), incompatible);
    // A CoreDevice that lacks a symbol the shim needs (a newer Xcode).
    let symbol = Hello { loaded: false, stage: Some("shim".into()), shim_abi: None, ..hello() };
    assert_eq!(readiness(Some(&symbol), None, None, UDID), incompatible);
    // A helper speaking another protocol, or none.
    let newer = Hello { protocol: Some(HELPER_PROTOCOL + 1), ..hello() };
    assert_eq!(readiness(Some(&newer), Some(&phone()), Some(&OPEN), UDID), incompatible);
    let unknown = Hello { protocol: None, ..hello() };
    assert_eq!(readiness(Some(&unknown), Some(&phone()), Some(&OPEN), UDID), incompatible);
    // A loaded helper that does not say its shim's ABI.
    let unsaid = Hello { shim_abi: None, ..hello() };
    assert_eq!(readiness(Some(&unsaid), Some(&phone()), Some(&OPEN), UDID), incompatible);
    // Through the op, as the helper's raw JSON.
    let reply = readiness_reply(
        Some(
            json!({"protocol": HELPER_PROTOCOL, "loaded": false, "stage": "abi", "shim_abi": 9, "expected_shim_abi": 2}),
        ),
        None,
        None,
        UDID,
    );
    assert_eq!(reply, json!({"state": "unavailable", "why": "incompatible"}));
}

#[test]
fn each_missing_piece_is_one_step_or_unavailable() {
    assert_eq!(
        readiness(None, None, None, UDID),
        Readiness::Unavailable { why: Unavailable::HelperMissing }
    );
    let no_xcode =
        Hello { loaded: false, stage: Some("core_device".into()), shim_abi: None, ..hello() };
    assert_eq!(
        readiness(Some(&no_xcode), None, None, UDID),
        Readiness::NeedsSetup { step: Setup::Xcode }
    );
    assert_eq!(
        readiness(Some(&hello()), Some(&[]), None, UDID),
        Readiness::NeedsSetup { step: Setup::Trust }
    );
    let other =
        vec![HelperDevice { udid: "00008150-0005154E0E84401C".into(), ..HelperDevice::default() }];
    assert_eq!(
        readiness(Some(&hello()), Some(&other), None, UDID),
        Readiness::NeedsSetup { step: Setup::Trust }
    );
    let refused = Opened { ok: false, error: Some("tunnel".into()) };
    assert_eq!(
        readiness(Some(&hello()), Some(&phone()), Some(&refused), UDID),
        Readiness::NeedsSetup { step: Setup::Connect }
    );
    assert_eq!(
        readiness(Some(&hello()), Some(&phone()), None, UDID),
        Readiness::NeedsSetup { step: Setup::Connect }
    );
    assert_eq!(
        readiness(Some(&hello()), None, None, UDID),
        Readiness::Unavailable { why: Unavailable::Failed }
    );
    // Answers that do not read are no answer.
    assert_eq!(
        readiness_reply(Some(json!("garbage")), None, None, UDID),
        json!({"state": "unavailable", "why": "helper_missing"})
    );
    assert_eq!(
        readiness_reply(
            Some(json!({"protocol": 1, "loaded": true, "shim_abi": 2, "expected_shim_abi": 2})),
            Some(json!([{"udid": UDID}])),
            Some(json!({"ok": true})),
            UDID
        ),
        json!({"state": "ready"})
    );
}

// MARK: the choice

/// Every Cable step done, so only the driver's own readiness decides.
fn ready_facts() -> CableFacts {
    CableFacts {
        xcode: Some(true),
        trusted: Some(true),
        developer_mode: Some(true),
        developer_tools: Some(true),
        missing_features: Vec::new(),
    }
}

/// Automatic uses Cable only when the helper says the phone is ready: an ABI mismatch, a missing
/// helper or a phone CoreDevice can't reach leaves the phone on Bluetooth, even with every Cable
/// checklist step done; Cable chosen by the person stays Cable and says it can't work.
#[test]
fn automatic_falls_back_to_bluetooth_unless_the_helper_says_ready() {
    let facts = ready_facts();
    let ready = readiness(Some(&hello()), Some(&phone()), Some(&OPEN), UDID);
    let choice = connection::choose(Preference::Automatic, &facts, ready == Readiness::Ready);
    assert_eq!((choice.connection, choice.reason), (Connection::Cable, Reason::CableReady));

    let mismatched = Hello { shim_abi: Some(1), ..hello() };
    for not_ready in [
        readiness(Some(&mismatched), Some(&phone()), Some(&OPEN), UDID),
        readiness(None, None, None, UDID),
        readiness(Some(&hello()), Some(&phone()), Some(&Opened::default()), UDID),
        readiness(Some(&hello()), Some(&[]), None, UDID),
    ] {
        assert_ne!(not_ready, Readiness::Ready);
        let choice =
            connection::choose(Preference::Automatic, &facts, not_ready == Readiness::Ready);
        assert_eq!(choice.connection, Connection::Bluetooth, "{not_ready:?}");
        assert_eq!(choice.reason, Reason::CableNotAvailable);
        let chosen = connection::choose(Preference::Cable, &facts, not_ready == Readiness::Ready);
        assert_eq!(
            (chosen.connection, chosen.reason),
            (Connection::Cable, Reason::CableNotAvailable)
        );
        let bluetooth = connection::choose(Preference::Bluetooth, &facts, true);
        assert_eq!(
            (bluetooth.connection, bluetooth.reason),
            (Connection::Bluetooth, Reason::Chosen)
        );
    }
    // Ready driver, a Cable step not done: still Bluetooth.
    let untrusted = CableFacts { trusted: Some(false), ..ready_facts() };
    let choice = connection::choose(Preference::Automatic, &untrusted, true);
    assert_eq!(choice.connection, Connection::Bluetooth);
}
