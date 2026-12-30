//! Multi-agent Computer Use, model-free: two agents, two windows, one engine
//! (docs: cmuxterm-hq RFD "multi-agent computer use"). Each scenario is run
//! twice, with leases off (the control arm) and on, and must fail without
//! them and pass with them, so a regression in the leases shows here first.
//!
//! - interference: a window whose page got input from more than one agent.
//! - throughput: acting calls that ran, per second of wall time.
//! - wait_wake: how long after the holder let go a waiting agent ran.

use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::desktop::fake::{Event, FakeDesktop};
use crate::desktop::{Rect, Window};
use crate::engine::{CallContext, Engine, EngineParts, Origin};
use crate::leases::LEASED_CODE;

const ROUNDS: usize = 12;

fn engine() -> (Arc<FakeDesktop>, Arc<Engine>) {
    let mut d = FakeDesktop::standard();
    // A second window of the same app, free for whichever agent needs one.
    d.windows.push(Window {
        id: "3".into(),
        app_id: "com.apple.Safari".into(),
        pid: 10,
        title: "Safari window 2".into(),
        frame: Rect { x: 950.0, y: 100.0, width: 800.0, height: 600.0 },
        on_screen: true,
        focused: false,
        minimized: false,
    });
    let d = Arc::new(d);
    (Arc::clone(&d), Arc::new(Engine::new(EngineParts::new(d))))
}

fn ctx(s: &str) -> CallContext {
    CallContext {
        session: s.into(),
        label: format!("Agent {s}"),
        call_id: None,
        origin: Origin::Local,
        tag: None,
        scope: None,
    }
}

fn type_in(e: &Engine, s: &str, window: &str, extra: Value) -> crate::engine::ToolOutput {
    let mut args = json!({"window_id": window, "text": s, "observe": false, "force": true});
    if let (Some(a), Some(x)) = (args.as_object_mut(), extra.as_object()) {
        a.extend(x.clone());
    }
    e.call(&ctx(s), "type_text", &args)
}

/// One agent's run: it starts in `window`, and when that window turns out to
/// be another agent's it moves to `fallback` (what the refusal tells it to
/// do). The acting calls that ran.
fn agent(e: Arc<Engine>, s: &'static str, window: &'static str, fallback: &'static str) -> usize {
    let mut target = window;
    let mut ran = 0;
    for _ in 0..ROUNDS {
        let out = type_in(&e, s, target, json!({}));
        if out.code.as_deref() == Some(LEASED_CODE) {
            target = fallback;
            let again = type_in(&e, s, target, json!({}));
            assert!(!again.is_error, "{:?}", again.body);
        } else {
            assert!(!out.is_error, "{:?}", out.body);
        }
        ran += 1;
        std::thread::yield_now();
    }
    ran
}

struct Run {
    interference: usize,
    throughput: f64,
}

/// Two agents both sent to window 1, at the same time.
fn two_agents(leases: bool) -> Run {
    let (d, e) = engine();
    e.leases().set_enabled(leases);
    // A holds window 1 before B arrives, as in the session that saw it.
    assert!(!type_in(&e, "A", "1", json!({})).is_error);
    let start = Instant::now();
    let a = std::thread::spawn({
        let e = Arc::clone(&e);
        move || agent(e, "A", "1", "3")
    });
    let b = std::thread::spawn({
        let e = Arc::clone(&e);
        move || agent(e, "B", "1", "3")
    });
    let ran = a.join().unwrap() + b.join().unwrap();
    let elapsed = start.elapsed().as_secs_f64().max(1e-6);
    let mut writers: std::collections::BTreeMap<String, std::collections::BTreeSet<String>> =
        Default::default();
    for ev in d.events() {
        if let Event::Type { window, text, .. } = ev {
            writers.entry(window).or_default().insert(text);
        }
    }
    Run {
        interference: writers.values().filter(|w| w.len() > 1).count(),
        throughput: ran as f64 / elapsed,
    }
}

#[test]
fn two_agents_sent_to_one_window_never_type_into_each_others_page() {
    let without = two_agents(false);
    assert!(
        without.interference > 0,
        "the control arm must show the problem: two agents in one window"
    );
    let with = two_agents(true);
    assert_eq!(with.interference, 0, "with leases each agent's page is its own");
    assert!(with.throughput > 0.0);
    eprintln!(
        "multi_agent: interference without={} with={}; throughput without={:.0}/s with={:.0}/s",
        without.interference, with.interference, without.throughput, with.throughput
    );
}

/// B waits for A's window with `wait_ms` and runs as soon as A's session
/// ends; without leases B would have typed into A's page at once.
fn wait_wake(leases: bool) -> (bool, Duration) {
    let (d, e) = engine();
    e.leases().set_enabled(leases);
    assert!(!type_in(&e, "A", "1", json!({})).is_error);
    let b = std::thread::spawn({
        let e = Arc::clone(&e);
        move || {
            let out = type_in(&e, "B", "1", json!({"wait_ms": 5000}));
            (out, Instant::now())
        }
    });
    std::thread::sleep(Duration::from_millis(80));
    // A finishes its step on the page while B would be typing.
    assert!(!type_in(&e, "A", "1", json!({})).is_error);
    let released = Instant::now();
    e.end_session("A");
    let (out, ran_at) = b.join().unwrap();
    assert!(!out.is_error, "{:?}", out.body);
    // B's text landed after A's last one: A's page was A's while it worked.
    let typed: Vec<String> = d
        .events()
        .into_iter()
        .filter_map(|ev| match ev {
            Event::Type { window, text, .. } if window == "1" => Some(text),
            _ => None,
        })
        .collect();
    let undisturbed = typed == ["A", "A", "B"];
    (undisturbed, ran_at.saturating_duration_since(released))
}

#[test]
fn a_waiting_agent_runs_when_the_window_frees_and_not_before() {
    let (undisturbed_without, _) = wait_wake(false);
    assert!(!undisturbed_without, "without leases B types into A's page while A works");
    let (undisturbed, wake) = wait_wake(true);
    assert!(undisturbed, "with leases B waits for A");
    assert!(wake < Duration::from_millis(200), "woken by the release, not a timer: {wake:?}");
    eprintln!("multi_agent: wait_wake {wake:?}");
}

#[test]
fn status_names_who_holds_which_window() {
    let (_d, e) = engine();
    assert!(!type_in(&e, "A", "1", json!({})).is_error);
    assert!(!type_in(&e, "B", "3", json!({})).is_error);
    let refused = type_in(&e, "B", "1", json!({}));
    assert_eq!(refused.code.as_deref(), Some(LEASED_CODE));
    assert_eq!(refused.body["holder"]["agent"], "Agent A");
    let status = e.call(&ctx("A"), "status", &json!({}));
    let windows = status.body["leases"]["windows"].as_array().unwrap().clone();
    let row = |w: &str| windows.iter().find(|r| r["window_id"] == w).unwrap().clone();
    assert_eq!(row("1")["leased_by"]["agent"], "Agent A");
    assert_eq!(row("3")["leased_by"]["agent"], "Agent B");
    let log = row("1")["actions"].as_array().unwrap().clone();
    assert_eq!(log.last().unwrap()["agent"], "Agent B");
    assert_eq!(log.last().unwrap()["code"], LEASED_CODE);
}

#[test]
fn each_agent_keeps_its_own_cursor_color() {
    use crate::cursor::{AGENT_COLORS, session_color};
    for s in ["A", "B", "claude-1", "codex-2"] {
        assert_eq!(session_color(s), session_color(s), "stable");
        assert!(AGENT_COLORS.contains(&session_color(s)));
    }
    let colors: std::collections::BTreeSet<_> =
        (0..32).map(|i| session_color(&format!("session-{i}"))).collect();
    assert!(colors.len() >= 6, "sessions spread over the palette: {}", colors.len());
}

/// The person's "revoke all" frees the windows too: an agent that waits for one, or comes to it
/// next, is not kept out by an agent that may no longer act.
#[test]
fn revoking_every_session_frees_the_windows_they_held() {
    let (_d, e) = engine();
    assert!(!type_in(&e, "A", "1", json!({})).is_error);
    assert_eq!(type_in(&e, "B", "1", json!({})).code.as_deref(), Some(LEASED_CODE));
    e.revoke_sessions();
    assert!(e.leases().of_session("A").is_empty());
    let out = type_in(&e, "B", "1", json!({}));
    assert!(!out.is_error, "{:?}", out.body);
}
