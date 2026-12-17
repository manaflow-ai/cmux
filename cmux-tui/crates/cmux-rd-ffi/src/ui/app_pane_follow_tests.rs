//! A pane that follows its app: a DEV build relaunched (closed, then the same app's window back under a new
//! id and pid), its window resized (a new session on the same window), the window sized to fill its pane.

use serde_json::json;

use super::super::call;
use super::*;

fn ok(op: &str, args: serde_json::Value) -> serde_json::Value {
    let reply = call(json!({"op": op, "args": args}).to_string().as_bytes());
    reply.get("ok").cloned().unwrap_or_else(|| panic!("{op}: {reply}"))
}

fn win(id: u32, pid: i32, bundle: &str, title: &str, width: u32, height: u32) -> Window {
    Window {
        id,
        pid,
        app: Some("cmux NEXT DEV".into()),
        bundle: Some(bundle.into()),
        title: title.into(),
        width,
        height,
    }
}

const DEV: &str = "com.cmuxterm.app.next.dev";

fn dev_target() -> Target {
    Target::from(&win(10, 500, DEV, "cmux NEXT DEV — lane/app-pane", 1200, 800))
}

#[test]
fn the_same_window_wins_while_it_is_listed() {
    let windows =
        [win(11, 500, DEV, "Settings", 600, 400), win(10, 500, DEV, "other title", 1200, 800)];
    assert_eq!(find(&dev_target(), &windows, None).map(|w| w.id), Some(10));
    // Not when it is the one that closed.
    assert_eq!(find(&dev_target(), &windows, Some(10)).map(|w| w.id), Some(11));
}

#[test]
fn a_relaunched_app_is_found_by_bundle_then_title_then_size() {
    let windows = [
        win(30, 600, "com.apple.TextEdit", "cmux NEXT DEV — lane/app-pane", 1200, 800),
        win(21, 600, DEV, "Settings", 1600, 1000),
        win(22, 600, DEV, "cmux NEXT DEV — main", 900, 700),
        win(23, 600, DEV, "cmux NEXT DEV — lane/app-pane", 800, 600),
    ];
    // The exact title, though smaller and further back.
    assert_eq!(find(&dev_target(), &windows, Some(10)).map(|w| w.id), Some(23));
    // Without it, the same stem ("cmux NEXT DEV").
    assert_eq!(find(&dev_target(), &windows[..3], Some(10)).map(|w| w.id), Some(22));
    // Without that, the largest of the app's windows; never another app's.
    assert_eq!(find(&dev_target(), &windows[..2], Some(10)).map(|w| w.id), Some(21));
    assert_eq!(find(&dev_target(), &windows[..1], Some(10)), None);
}

#[test]
fn without_a_bundle_the_app_name_matches() {
    let target =
        Target { id: 1, pid: 5, app: Some("Doom".into()), bundle: None, title: "Doom".into() };
    let mut doom = win(2, 6, "", "Doom", 640, 400);
    doom.bundle = None;
    doom.app = Some("doom".into());
    assert_eq!(find(&target, &[doom], Some(1)).map(|w| w.id), Some(2));
}

#[test]
fn end_reasons_read_closed_resized_or_other() {
    assert_eq!(end_kind("failed: the shared window 10 was closed"), EndKind::Closed);
    assert_eq!(
        end_kind(
            "failed: the shared window 10 was resized from 1200x800 to 900x700 points; share it again"
        ),
        EndKind::Resized
    );
    assert_eq!(
        end_kind("no window 10 is offered; `cmux app-pane list` lists them"),
        EndKind::Closed
    );
    assert_eq!(end_kind("the link dropped"), EndKind::Other);
}

fn attached() -> Follow {
    let s = step(
        Follow::default(),
        Event::Attached { window: win(10, 500, DEV, "cmux NEXT DEV — lane/app-pane", 1200, 800) },
    );
    assert_eq!((s.action, s.cover), (Action::None, None));
    assert_eq!(s.state.phase, Phase::Attached);
    s.state
}

#[test]
fn a_relaunch_waits_then_reattaches_to_the_new_window() {
    let s = step(
        attached(),
        Event::Ended { reason: "the shared window 10 was closed".into(), now_ms: 1_000 },
    );
    assert_eq!(s.state.phase, Phase::Relaunching);
    assert_eq!(s.action, Action::Poll { after_ms: FAST_POLL_MS });
    assert_eq!(s.cover, Some("reconnecting"));
    // Still building: only the old window's ghost in the list (never taken back) and another app.
    let ghost = vec![
        win(10, 500, DEV, "cmux NEXT DEV — lane/app-pane", 1200, 800),
        win(5, 9, "com.apple.Notes", "Notes", 500, 500),
    ];
    let s = step(s.state, Event::Poll { windows: ghost, now_ms: 1_250 });
    assert_eq!(s.action, Action::Poll { after_ms: FAST_POLL_MS });
    // Launched: the new process's window.
    let back = vec![win(40, 777, DEV, "cmux NEXT DEV — lane/app-pane", 1200, 800)];
    let s = step(s.state, Event::Poll { windows: back.clone(), now_ms: 9_000 });
    assert_eq!(s.action, Action::Reconnect { window: 40 });
    assert_eq!(s.state.phase, Phase::Reattaching);
    assert_eq!(s.state.target.as_ref().map(|t| (t.id, t.pid)), Some((40, 777)));
    let s = step(s.state, Event::Attached { window: back[0].clone() });
    assert_eq!((s.state.phase, s.action, s.cover), (Phase::Attached, Action::None, None));
}

#[test]
fn a_start_on_a_window_not_ready_goes_back_to_waiting() {
    let s = step(
        attached(),
        Event::Ended { reason: "the shared window 10 was closed".into(), now_ms: 0 },
    );
    let s = step(
        s.state,
        Event::Poll { windows: vec![win(40, 777, DEV, "Splash", 300, 200)], now_ms: 100 },
    );
    assert_eq!(s.action, Action::Reconnect { window: 40 });
    let s = step(s.state, Event::Ended { reason: "capture failed".into(), now_ms: 200 });
    assert_eq!(s.state.phase, Phase::Relaunching);
    assert_eq!(s.action, Action::Poll { after_ms: FAST_POLL_MS });
    // The splash closed; the main window opened.
    let s = step(
        s.state,
        Event::Poll {
            windows: vec![win(41, 777, DEV, "cmux NEXT DEV — lane/app-pane", 1200, 800)],
            now_ms: 300,
        },
    );
    assert_eq!(s.action, Action::Reconnect { window: 41 });
}

#[test]
fn the_wait_slows_down_then_gives_up() {
    let s = step(
        attached(),
        Event::Ended { reason: "the shared window 10 was closed".into(), now_ms: 0 },
    );
    let s = step(s.state, Event::Poll { windows: vec![], now_ms: FAST_POLL_FOR_MS + 1 });
    assert_eq!(s.action, Action::Poll { after_ms: SLOW_POLL_MS });
    let s = step(s.state, Event::Poll { windows: vec![], now_ms: GIVE_UP_MS });
    assert_eq!((s.state.phase, s.action, s.cover), (Phase::Gone, Action::Gone, None));
    // Gone stays gone (the person's card answers it).
    let s = step(
        s.state,
        Event::Ended { reason: "the shared window 10 was closed".into(), now_ms: GIVE_UP_MS + 1 },
    );
    assert_eq!(s.action, Action::None);
}

#[test]
fn a_resized_window_restarts_on_the_same_window_at_once() {
    let s = step(
        attached(),
        Event::Ended {
            reason:
                "the shared window 10 was resized from 1200x800 to 900x700 points; share it again"
                    .into(),
            now_ms: 5,
        },
    );
    assert_eq!(
        (s.state.phase, s.action, s.cover),
        (Phase::Resizing, Action::Reconnect { window: 10 }, Some("reconnecting"))
    );
}

#[test]
fn other_failures_and_events_out_of_turn_do_nothing() {
    let s = step(attached(), Event::Ended { reason: "the link dropped".into(), now_ms: 5 });
    assert_eq!((s.action, s.cover), (Action::None, None));
    let s = step(attached(), Event::Poll { windows: vec![], now_ms: 5 });
    assert_eq!(s.action, Action::None);
    // Before any window: nothing to follow.
    let s = step(Follow::default(), Event::Ended { reason: "was closed".into(), now_ms: 5 });
    assert_eq!(s.action, Action::None);
}

#[test]
fn follow_round_trips_its_state_through_the_op() {
    let window = json!({"id": 10, "pid": 500, "bundle": DEV, "title": "cmux NEXT DEV", "width": 1200, "height": 800});
    let a = ok(
        "appPane.follow",
        json!({"state": {}, "event": {"event": "attached", "window": window}}),
    );
    assert_eq!(a["action"], json!({"do": "none"}));
    assert!(a["cover"].is_null());
    let b = ok(
        "appPane.follow",
        json!({"state": a["state"], "event": {"event": "ended", "reason": "the shared window 10 was closed", "nowMs": 0}}),
    );
    assert_eq!(b["action"], json!({"do": "poll", "afterMs": FAST_POLL_MS}));
    assert_eq!(b["cover"], "reconnecting");
    let back = json!([{"id": 40, "pid": 777, "bundle": DEV, "title": "cmux NEXT DEV", "width": 1200, "height": 800}]);
    let c = ok(
        "appPane.follow",
        json!({"state": b["state"], "event": {"event": "poll", "windows": back, "nowMs": 900}}),
    );
    assert_eq!(c["action"], json!({"do": "reconnect", "window": 40}));
}

#[test]
fn match_op_answers_the_window_or_null() {
    let target = json!({"id": 10, "pid": 500, "bundle": DEV, "title": "cmux NEXT DEV"});
    let windows = json!([{"id": 40, "pid": 777, "bundle": DEV, "title": "cmux NEXT DEV", "width": 1200, "height": 800}]);
    assert_eq!(
        ok("appPane.match", json!({"target": target, "windows": windows, "exclude": 10})),
        json!({"id": 40, "pid": 777})
    );
    assert!(ok("appPane.match", json!({"target": target, "windows": []})).is_null());
}

fn resize_args() -> ResizeArgs {
    ResizeArgs {
        pane: Size { width: 1000.4, height: 700.6 },
        window: Size { width: 1200.0, height: 800.0 },
        visible: Size { width: 1728.0, height: 1080.0 },
        last: None,
        changed_at_ms: 0,
        now_ms: 1_000,
        live: true,
    }
}

#[test]
fn the_window_takes_the_panes_size_once_it_settles() {
    assert_eq!(resize(&resize_args()), Resize::Size(1000.0, 701.0));
    assert_eq!(
        resize(&ResizeArgs { changed_at_ms: 950, ..resize_args() }),
        Resize::Wait(SETTLE_MS - 50)
    );
}

#[test]
fn a_window_already_that_size_or_a_session_not_live_is_left_alone() {
    assert_eq!(
        resize(&ResizeArgs { window: Size { width: 1001.0, height: 699.0 }, ..resize_args() }),
        Resize::Keep
    );
    assert_eq!(resize(&ResizeArgs { live: false, ..resize_args() }), Resize::Keep);
    assert_eq!(resize(&ResizeArgs { pane: Size::default(), ..resize_args() }), Resize::Keep);
}

#[test]
fn the_size_is_bounded_by_a_minimum_and_the_screen() {
    let tiny = ResizeArgs { pane: Size { width: 100.0, height: 50.0 }, ..resize_args() };
    assert_eq!(resize(&tiny), Resize::Size(MIN_WIDTH, MIN_HEIGHT));
    let huge = ResizeArgs { pane: Size { width: 4000.0, height: 3000.0 }, ..resize_args() };
    assert_eq!(resize(&huge), Resize::Size(1728.0, 1080.0));
    // An unknown screen bounds nothing.
    let unknown = ResizeArgs { visible: Size::default(), ..huge };
    assert_eq!(resize(&unknown), Resize::Size(4000.0, 3000.0));
}

#[test]
fn a_size_the_app_did_not_take_is_not_asked_again_at_once() {
    let refused = ResizeArgs {
        last: Some(Asked { width: 1000.0, height: 701.0, at_ms: 900 }),
        ..resize_args()
    };
    assert_eq!(resize(&refused), Resize::Keep);
    assert_eq!(
        resize(&ResizeArgs { now_ms: 900 + RETRY_MS, ..refused }),
        Resize::Size(1000.0, 701.0)
    );
}

#[test]
fn resize_op_answers_size_wait_or_null() {
    let base = json!({"pane": {"width": 1000, "height": 700}, "window": {"width": 1200, "height": 800},
                      "visible": {"width": 1728, "height": 1080}, "changedAtMs": 0, "nowMs": 1000, "live": true});
    assert_eq!(
        ok("appPane.resize", base.clone()),
        json!({"size": {"width": 1000.0, "height": 700.0}})
    );
    let mut waiting = base.clone();
    waiting["changedAtMs"] = json!(900);
    assert_eq!(ok("appPane.resize", waiting), json!({"waitMs": 100}));
    let mut idle = base;
    idle["live"] = json!(false);
    assert!(ok("appPane.resize", idle).is_null());
}
