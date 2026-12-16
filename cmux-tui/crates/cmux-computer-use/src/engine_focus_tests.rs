//! The focus guard through the fake desktop.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use super::*;
use crate::desktop::FocusSnapshot;
use crate::desktop::fake::{Event, FakeDesktop};

/// The person's input as a counter (a detector that watches, when `.1`).
/// With `.2` set, the person acts once right after the first reading.
/// `.3` set: it counts the pointer only (no Input Monitoring). `.4`: the
/// key-blind epoch (Secure Event Input, a blind tap, dictation raise it).
/// `.5` set: the person is using the mouse or keyboard and does not stop.
struct Counter(AtomicU64, bool, AtomicBool, AtomicBool, AtomicU64, AtomicBool);
impl PersonActivity for Counter {
    fn wait_idle(&self, _limit: Duration) -> bool {
        !self.5.load(Ordering::SeqCst)
    }
    fn input_count(&self) -> Option<u64> {
        let n = self.0.load(Ordering::SeqCst);
        if self.2.swap(false, Ordering::SeqCst) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
        self.1.then_some(n)
    }
    /// A watching counter here sees keys too, unless the test says pointer only.
    fn keys_epoch(&self) -> Option<u64> {
        (self.1 && !self.3.load(Ordering::SeqCst)).then(|| self.4.load(Ordering::SeqCst))
    }
}

/// The person types into their own app (TextEdit, pid 30) with window 30.
fn person() -> FocusSnapshot {
    FocusSnapshot {
        pid: 30,
        app_id: "com.apple.TextEdit".into(),
        window_id: Some("30".into()),
        top_pid: Some(30),
        pointer: None,
    }
}

/// Safari (pid 10, window 1) took the front.
fn safari_front() -> FocusSnapshot {
    FocusSnapshot {
        pid: 10,
        app_id: "com.apple.Safari".into(),
        window_id: Some("1".into()),
        top_pid: Some(10),
        pointer: None,
    }
}

fn ctx(call: &str) -> CallContext {
    CallContext {
        session: "s1".into(),
        label: "Claude".into(),
        call_id: Some(call.into()),
        origin: OriginKind::Local,
        tag: None,
        scope: None,
    }
}

struct Rig {
    desktop: Arc<FakeDesktop>,
    person: Arc<Counter>,
    engine: Engine,
    audit: PathBuf,
}

fn rig_with(desktop: FakeDesktop, watched: bool) -> Rig {
    let desktop = Arc::new(desktop);
    *desktop.focus.lock().unwrap() = Some(person());
    let counter = Arc::new(Counter(
        AtomicU64::new(0),
        watched,
        AtomicBool::new(false),
        AtomicBool::new(false),
        AtomicU64::new(0),
        AtomicBool::new(false),
    ));
    let mut parts = EngineParts::new(desktop.clone());
    let a = Arc::new(AtomicU64::new(0));
    let b = a.clone();
    parts.sleep = Arc::new(move |d| {
        a.fetch_add(d.as_millis() as u64, Ordering::SeqCst);
    });
    parts.clock = Arc::new(move || Duration::from_millis(b.load(Ordering::SeqCst)));
    parts.takeover = counter.clone();
    let dir = std::env::temp_dir().join(format!(
        "cmux-cu-focus-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::SeqCst)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    parts.state_dir = Some(dir.clone());
    Rig { desktop, person: counter, engine: Engine::new(parts), audit: dir.join("audit.jsonl") }
}

static NEXT: AtomicU64 = AtomicU64::new(0);

fn rig() -> Rig {
    rig_with(FakeDesktop::standard(), true)
}

fn click(r: &Rig, call: &str) -> ToolOutput {
    r.engine.call(&ctx(call), "click", &json!({"window_id": "1", "element_id": "e1"}))
}

#[test]
fn focus_that_stays_is_reported_kept() {
    let r = rig();
    let out = click(&r, "c1");
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(out.body["focus"], json!({"kept": true}));
    assert!(r.desktop.restores().is_empty());
}

#[test]
fn a_target_that_activates_itself_is_put_back() {
    let r = rig();
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let out = click(&r, "c1");
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(out.body["focus"], json!({"kept": true, "restored_from": "com.apple.Safari"}));
    assert_eq!(r.desktop.restores(), vec![person()]);
    assert_eq!(r.desktop.focus.lock().unwrap().clone(), Some(person()));
    let audit = std::fs::read_to_string(&r.audit).unwrap();
    let line: Value = serde_json::from_str(audit.lines().last().unwrap()).unwrap();
    assert_eq!(line["focus"]["restored_from"], "com.apple.Safari");
}

#[test]
fn a_late_activation_is_caught_after_the_settle_wait() {
    let r = rig();
    // Readings: 1 before acting, 2 right after; the app activates by the 3rd
    // (after the settle wait).
    *r.desktop.steal_on_read.lock().unwrap() = Some((3, safari_front()));
    let out = click(&r, "c1");
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari");
    assert_eq!(r.desktop.restores().len(), 1);
}

#[test]
fn focus_the_person_moved_is_never_put_back() {
    let r = rig();
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    // The person clicks Safari's Dock icon while the call runs: their input
    // count moves between the guard's two readings.
    r.person.2.store(true, Ordering::SeqCst);
    let out = click(&r, "c1");
    assert_eq!(
        out.body["focus"],
        json!({"kept": false, "moved_by": "person", "moved_to": "com.apple.Safari"})
    );
    assert!(r.desktop.restores().is_empty(), "never restores over the person");
}

#[test]
fn unwatched_and_unrelated_focus_changes_are_reported_not_restored() {
    // No detector: a change to an app the call did not touch may be the person's.
    let r = rig_with(FakeDesktop::standard(), false);
    let mail = FocusSnapshot {
        pid: 40,
        app_id: "com.apple.mail".into(),
        window_id: Some("40".into()),
        top_pid: Some(40),
        pointer: None,
    };
    *r.desktop.steal_on_input.lock().unwrap() = Some(mail);
    let out = click(&r, "c1");
    assert_eq!(out.body["focus"]["kept"], false);
    assert_eq!(out.body["focus"]["moved_to"], "com.apple.mail");
    assert!(r.desktop.restores().is_empty());

    // Unwatched, but the target itself took focus: that is the call's doing.
    let r = rig_with(FakeDesktop::standard(), false);
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let out = click(&r, "c2");
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari");
}

#[test]
fn a_window_raised_over_the_persons_without_activation_is_put_back() {
    let r = rig();
    *r.desktop.steal_on_input.lock().unwrap() =
        Some(FocusSnapshot { top_pid: Some(10), ..person() });
    let out = click(&r, "c1");
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari");
}

#[test]
fn a_launched_app_that_activates_late_is_put_back() {
    let r = rig();
    let launched = FocusSnapshot {
        pid: 99,
        app_id: "com.example.App".into(),
        window_id: Some("99".into()),
        top_pid: Some(99),
        pointer: None,
    };
    // Activates half a second after it reported launched.
    *r.desktop.steal_on_read.lock().unwrap() = Some((6, launched));
    let out = r.engine.call(&ctx("l1"), "launch_app", &json!({"app_id": "com.example.App"}));
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(out.body["focus"]["restored_from"], "com.example.App");
    assert!(matches!(r.desktop.events()[0], Event::Launch(_)));
}

#[test]
fn a_failed_restore_is_reported() {
    let mut d = FakeDesktop::standard();
    d.restore_works = false;
    let r = rig_with(d, true);
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let out = click(&r, "c1");
    assert_eq!(out.body["focus"]["kept"], false);
    assert!(out.body["focus"]["not_restored"].is_string());
}

#[test]
fn foreground_delivery_and_observation_are_not_guarded() {
    let r = rig();
    let out = r.engine.call(&ctx("s"), "screenshot", &json!({"window_id": "1"}));
    assert!(out.body.get("focus").is_none());
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    r.engine.set_config(PolicyConfig { allow_foreground: true, ..PolicyConfig::default() });
    let out = r.engine.call(
        &ctx("f"),
        "click",
        &json!({"window_id": "1", "element_id": "e1", "delivery": "foreground"}),
    );
    assert!(out.body.get("focus").is_none(), "{:?}", out.body);
    assert!(r.desktop.restores().is_empty());
}

#[test]
fn a_desktop_that_cannot_tell_adds_nothing() {
    let r = rig();
    *r.desktop.focus.lock().unwrap() = None;
    let out = click(&r, "c1");
    assert!(out.body.get("focus").is_none());
}

#[test]
fn a_batch_is_guarded_once() {
    let r = rig();
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let out = r.engine.call(
        &ctx("b"),
        "batch",
        &json!({"window_id": "1", "actions": [
            {"action": "click", "element_id": "e1"},
            {"action": "type_text", "text": "hi"},
        ]}),
    );
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari");
    assert_eq!(r.desktop.restores().len(), 1);
}

#[test]
fn a_tool_without_delivery_is_guarded_whatever_delivery_it_names() {
    // perform_action, set_value, scroll and launch_app have no delivery: they
    // always act in the background and are authorized that way. Naming
    // "delivery": "foreground" on them skipped the focus guard, even with
    // foreground input off, so a target that activated itself kept focus.
    let r = rig();
    for (tool, args) in [
        (
            "perform_action",
            json!({"window_id": "1", "element_id": "e1", "action": "press", "delivery": "foreground"}),
        ),
        (
            "set_value",
            json!({"window_id": "1", "element_id": "e1", "value": "x", "delivery": "foreground"}),
        ),
        ("scroll", json!({"window_id": "1", "x": 5, "y": 5, "dy": 3, "delivery": "foreground"})),
        ("launch_app", json!({"app_id": "com.apple.Safari", "delivery": "foreground"})),
    ] {
        *r.desktop.focus.lock().unwrap() = Some(person());
        *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
        let out = r.engine.call(&ctx(tool), tool, &args);
        assert!(!out.is_error, "{tool}: {:?}", out.body);
        assert_eq!(
            out.body["focus"]["restored_from"], "com.apple.Safari",
            "{tool}: {:?}",
            out.body
        );
    }
}

#[test]
fn a_batch_is_unguarded_only_when_every_step_asks_for_foreground() {
    let r = rig();
    r.engine.set_config(PolicyConfig { allow_foreground: true, ..PolicyConfig::default() });
    // One step that names foreground on a tool without delivery, one background
    // step: guarded (it used to skip the guard for the whole batch).
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let out = r.engine.call(
        &ctx("b1"),
        "batch",
        &json!({"window_id": "1", "actions": [
            {"action": "set_value", "element_id": "e1", "value": "x", "delivery": "foreground"},
            {"action": "type_text", "text": "hi"},
        ]}),
    );
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
    // Every step foreground on tools that take it: raised on purpose, not guarded.
    *r.desktop.focus.lock().unwrap() = Some(person());
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let restores = r.desktop.restores().len();
    let out = r.engine.call(
        &ctx("b2"),
        "batch",
        &json!({"window_id": "1", "actions": [
            {"action": "click", "element_id": "e1", "delivery": "foreground"},
            {"action": "type_text", "text": "hi", "delivery": "foreground"},
        ]}),
    );
    assert!(!out.is_error, "{:?}", out.body);
    assert!(out.body.get("focus").is_none(), "{:?}", out.body);
    assert_eq!(r.desktop.restores().len(), restores);
}

/// Safari (pid 10) in front with another of its windows (an About or
/// Settings window) as the key window.
fn safari_other_window() -> FocusSnapshot {
    FocusSnapshot { window_id: Some("9".into()), ..safari_front() }
}

fn ctx_in(session: &str, call: &str) -> CallContext {
    CallContext { session: session.into(), ..ctx(call) }
}

/// The agent (session s1) brings Safari forward on purpose: a foreground
/// click with foreground input allowed.
fn agent_raises_safari(r: &Rig) {
    r.engine.set_config(PolicyConfig { allow_foreground: true, ..PolicyConfig::default() });
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    let out = r.engine.call(
        &ctx("raise"),
        "click",
        &json!({"window_id": "1", "element_id": "e1", "delivery": "foreground"}),
    );
    assert!(!out.is_error, "{:?}", out.body);
}

/// A background click on Safari that brings `then` forward.
fn background_click(r: &Rig, session: &str, call: &str, then: FocusSnapshot) -> ToolOutput {
    *r.desktop.steal_on_input.lock().unwrap() = Some(then);
    r.engine.call(&ctx_in(session, call), "click", &json!({"window_id": "1", "element_id": "e1"}))
}

#[test]
fn a_window_of_the_app_the_agent_brought_forward_stays() {
    let r = rig();
    agent_raises_safari(&r);
    // A background press opens Safari's About window as the key window: the
    // agent's work in the app it put in front (a task graded on the front
    // window failed when it was put back behind the main window).
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(
        out.body["focus"],
        json!({"kept": false, "moved_by": "agent_foreground", "moved_to": "com.apple.Safari"}),
        "{:?}",
        out.body
    );
    assert!(r.desktop.restores().is_empty());
    // The record follows: another of its windows next is still the agent's.
    let back = FocusSnapshot { window_id: Some("1".into()), ..safari_front() };
    let out = background_click(&r, "s1", "c3", back);
    assert_eq!(out.body["focus"]["moved_by"], "agent_foreground", "{:?}", out.body);
}

#[test]
fn the_person_using_the_app_ends_the_agents_front_app() {
    let r = rig();
    agent_raises_safari(&r);
    // The person clicks in Safari (their input count moves): from then on a
    // Safari window coming forward is put back, as before.
    r.person.0.fetch_add(1, Ordering::SeqCst);
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn another_apps_window_over_the_agents_front_app_is_put_back() {
    // A desktop with TextEdit (pid 30, window 30) besides Safari.
    let mut desktop = FakeDesktop::standard();
    desktop.apps.push(crate::desktop::App {
        id: "com.apple.TextEdit".into(),
        name: "TextEdit".into(),
        pid: 30,
        ..desktop.apps[0].clone()
    });
    let mut textedit = desktop.windows.iter().find(|w| w.id == "1").unwrap().clone();
    textedit.id = "30".into();
    textedit.app_id = "com.apple.TextEdit".into();
    textedit.pid = 30;
    desktop.windows.push(textedit);
    let r = rig_with(desktop, true);
    agent_raises_safari(&r);
    // A background click on TextEdit orders a TextEdit window above Safari
    // without activating it: not the agent's front app's own window, so the
    // window-above rule holds and it is put back.
    let over = FocusSnapshot { top_pid: Some(30), ..safari_front() };
    *r.desktop.steal_on_input.lock().unwrap() = Some(over);
    let out = r.engine.call(&ctx("c2"), "click", &json!({"window_id": "30", "element_id": "e1"}));
    assert!(out.body["focus"].get("restored_from").is_some(), "{:?}", out.body);
}

#[test]
fn a_foreground_call_on_the_persons_own_front_app_records_nothing() {
    let r = rig();
    r.engine.set_config(PolicyConfig { allow_foreground: true, ..PolicyConfig::default() });
    // Safari is already the person's front app when the agent types into it
    // with foreground delivery: it did not bring Safari forward.
    *r.desktop.focus.lock().unwrap() = Some(safari_front());
    let out = r.engine.call(
        &ctx("t"),
        "type_text",
        &json!({"window_id": "1", "text": "x", "delivery": "foreground"}),
    );
    assert!(!out.is_error, "{:?}", out.body);
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn the_agents_front_app_is_its_own_session_only() {
    let r = rig();
    agent_raises_safari(&r);
    // s1 holds window 1 (leases.rs); this test is about the front app, so s2
    // acts there only once s1's window lease is gone (its front app stays).
    r.engine.leases().release_session("s1");
    let out = background_click(&r, "s2", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn turning_foreground_off_or_ending_the_session_ends_the_agents_front_app() {
    let r = rig();
    agent_raises_safari(&r);
    r.engine.set_config(PolicyConfig { allow_foreground: false, ..PolicyConfig::default() });
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);

    let r = rig();
    agent_raises_safari(&r);
    r.engine.end_session("s1");
    *r.desktop.focus.lock().unwrap() = Some(safari_front());
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn with_no_input_counter_nothing_is_exempt() {
    let r = rig_with(FakeDesktop::standard(), false);
    agent_raises_safari(&r);
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_ne!(out.body["focus"]["moved_by"], "agent_foreground", "{:?}", out.body);
}

#[test]
fn every_tool_that_takes_delivery_authorizes_foreground_as_such() {
    // asks_foreground trusts a tool's foreground only when the tool lists
    // delivery in its schema; this ties that list to what the tools do: with
    // foreground input off, each of them refuses foreground before acting.
    let r = rig();
    let delivery_tools: Vec<&str> =
        tools::TOOLS.iter().filter(|t| t.takes_delivery()).map(|t| t.name).collect();
    assert_eq!(delivery_tools, ["click", "move_pointer", "type_text", "press_key", "drag"]);
    for name in delivery_tools {
        let args = match name {
            "click" | "move_pointer" => json!({"window_id": "1", "element_id": "e1"}),
            "type_text" => json!({"window_id": "1", "text": "x"}),
            "press_key" => json!({"window_id": "1", "keys": "a"}),
            _ => json!({"window_id": "1", "from_x": 1, "from_y": 1, "to_x": 5, "to_y": 5}),
        };
        let mut args = args;
        args["delivery"] = json!("foreground");
        let events = r.desktop.events().len();
        let out = r.engine.call(&ctx(name), name, &args);
        assert_eq!(out.code.as_deref(), Some("foreground_not_allowed"), "{name}: {:?}", out.body);
        assert_eq!(r.desktop.events().len(), events, "{name} acted");
    }
}

#[test]
fn a_count_that_sees_only_the_pointer_exempts_nothing() {
    // Without Input Monitoring the tap counts the pointer only: the person
    // could type into the app the agent brought forward without moving the
    // count, so nothing is recorded.
    let r = rig();
    r.person.3.store(true, Ordering::SeqCst);
    agent_raises_safari(&r);
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn the_persons_input_during_the_foreground_call_records_nothing() {
    // The person acts while the foreground call runs (it may wait on an
    // approval): the call did not bring the app forward on its own.
    let r = rig();
    r.engine.set_config(PolicyConfig { allow_foreground: true, ..PolicyConfig::default() });
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    r.person.2.store(true, Ordering::SeqCst);
    let out = r.engine.call(
        &ctx("raise"),
        "click",
        &json!({"window_id": "1", "element_id": "e1", "delivery": "foreground"}),
    );
    assert!(!out.is_error, "{:?}", out.body);
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn a_first_reading_never_counts_a_window_the_person_may_have_reached() {
    // The agent brought Safari forward and left window 1 in front. The
    // person reaches Safari's window 9 with a gesture the count does not see;
    // a background call on Safari then finds 9 in front from the start and
    // brings window 1 back: not the agent's own window change, put back.
    let r = rig();
    agent_raises_safari(&r);
    *r.desktop.focus.lock().unwrap() = Some(safari_other_window());
    let back = FocusSnapshot { window_id: Some("1".into()), ..safari_front() };
    let out = background_click(&r, "s1", "c2", back);
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn keys_the_count_may_have_missed_end_the_agents_front_app() {
    // Secure Event Input (the person typing a password), a blind tap or
    // dictation raise the key-blind epoch: the agent-front record no longer
    // holds, and the window is put back.
    let r = rig();
    agent_raises_safari(&r);
    r.person.4.fetch_add(1, Ordering::SeqCst);
    let out = background_click(&r, "s1", "c2", safari_other_window());
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

#[test]
fn secure_event_input_during_a_call_still_restores_stolen_focus() {
    // The key-blind epoch is not the person's input: an app that takes focus
    // while Secure Event Input is on (the person typing a sudo password) is
    // still put back, so the rest of the password does not go to it.
    let r = rig();
    *r.desktop.steal_on_input.lock().unwrap() = Some(safari_front());
    r.person.4.fetch_add(5, Ordering::SeqCst);
    let out = click(&r, "c1");
    r.person.4.fetch_add(5, Ordering::SeqCst);
    assert_eq!(out.body["focus"]["restored_from"], "com.apple.Safari", "{:?}", out.body);
}

// The suite for Leo's 2026-11-22 report (agents using Computer Use kept
// interrupting his input and bringing apps to the front): every acting tool,
// with the person typing into their own app the whole time, must leave the
// person's front app and key window as they were, and a call that brings an
// app forward on its own waits for the person.

/// Where the person's pointer rests while they type: over none of the fake
/// desktop's windows (Safari is 800x600 at (100, 100), 1Password 300x200 at
/// (200, 200)).
const RESTING: Point = Point { x: 1200.0, y: 40.0 };

/// The person, typing into TextEdit with their pointer resting.
fn typing() -> FocusSnapshot {
    FocusSnapshot { pointer: Some(RESTING), ..person() }
}

/// The launched app of `launch_app` (the fake desktop starts pid 99).
fn launched_front() -> FocusSnapshot {
    FocusSnapshot {
        pid: 99,
        app_id: "com.example.App".into(),
        window_id: Some("99".into()),
        top_pid: Some(99),
        pointer: Some(RESTING),
    }
}

/// Every acting tool with arguments the fake desktop accepts, and the
/// snapshot of the app that activates itself when the tool acts.
fn acting_calls() -> Vec<(&'static str, Value, FocusSnapshot)> {
    let safari = FocusSnapshot { pointer: Some(RESTING), ..safari_front() };
    vec![
        ("click", json!({"window_id": "1", "element_id": "e1"}), safari.clone()),
        ("click", json!({"window_id": "1", "x": 20, "y": 20}), safari.clone()),
        ("move_pointer", json!({"window_id": "1", "element_id": "e1"}), safari.clone()),
        ("type_text", json!({"window_id": "1", "text": "hi"}), safari.clone()),
        ("press_key", json!({"window_id": "1", "keys": "Return"}), safari.clone()),
        ("scroll", json!({"window_id": "1", "dy": 3}), safari.clone()),
        (
            "drag",
            json!({"window_id": "1", "from_x": 10, "from_y": 10, "to_x": 60, "to_y": 60}),
            safari.clone(),
        ),
        ("set_value", json!({"window_id": "1", "element_id": "e1", "value": "x"}), safari.clone()),
        (
            "perform_action",
            json!({"window_id": "1", "element_id": "e1", "action": "AXPress"}),
            safari.clone(),
        ),
        (
            "batch",
            json!({"window_id": "1", "actions": [
                {"action": "click", "element_id": "e1"},
                {"action": "type_text", "text": "hi"},
            ]}),
            safari,
        ),
        ("launch_app", json!({"app_id": "com.example.App"}), launched_front()),
    ]
}

/// A rig whose person types into TextEdit; the session has a screenshot of
/// Safari's window (pixel targets need one).
fn typing_rig() -> Rig {
    let r = rig();
    let shot = r.engine.call(&ctx("shot"), "screenshot", &json!({"window_id": "1"}));
    assert!(!shot.is_error, "{:?}", shot.body);
    *r.desktop.focus.lock().unwrap() = Some(typing());
    r
}

#[test]
fn every_acting_tool_puts_back_a_target_that_activates_while_the_person_types() {
    for (tool, args, taker) in acting_calls() {
        let r = typing_rig();
        *r.desktop.steal_on_input.lock().unwrap() = Some(taker.clone());
        // The person keeps typing: their input count moves during the call,
        // while their pointer stays where it rests.
        r.person.2.store(true, Ordering::SeqCst);
        let out = r.engine.call(&ctx(tool), tool, &args);
        assert!(!out.is_error, "{tool} {args}: {:?}", out.body);
        assert_eq!(
            out.body["focus"],
            json!({"kept": true, "restored_from": taker.app_id}),
            "{tool} {args}: the person's keys went to the agent's app"
        );
        assert_eq!(r.desktop.restores(), vec![typing()], "{tool} {args}");
        assert_eq!(
            r.desktop.focus.lock().unwrap().clone(),
            Some(typing()),
            "{tool} {args}: front app and key window"
        );
    }
}

#[test]
fn every_acting_tool_keeps_focus_when_nothing_activates() {
    for (tool, args, _) in acting_calls() {
        let r = typing_rig();
        r.person.2.store(true, Ordering::SeqCst);
        let out = r.engine.call(&ctx(tool), tool, &args);
        assert!(!out.is_error, "{tool} {args}: {:?}", out.body);
        assert_eq!(out.body["focus"], json!({"kept": true}), "{tool} {args}");
        assert!(r.desktop.restores().is_empty(), "{tool} {args}");
        assert_eq!(r.desktop.focus.lock().unwrap().clone(), Some(typing()), "{tool} {args}");
    }
}

#[test]
fn a_person_who_clicks_the_target_keeps_it() {
    // The pointer moved (a Dock click, a click on the window): theirs.
    let r = typing_rig();
    let moved = Point { x: 500.0, y: 400.0 };
    *r.desktop.steal_on_input.lock().unwrap() =
        Some(FocusSnapshot { pointer: Some(moved), ..safari_front() });
    r.person.2.store(true, Ordering::SeqCst);
    let out = click(&r, "c1");
    assert_eq!(out.body["focus"]["moved_by"], "person", "{:?}", out.body);
    assert!(r.desktop.restores().is_empty());

    // The pointer did not move but rests on the target's window: a click
    // there may be the person's.
    let r = typing_rig();
    let over = FocusSnapshot { pointer: Some(Point { x: 500.0, y: 400.0 }), ..person() };
    *r.desktop.focus.lock().unwrap() = Some(over.clone());
    *r.desktop.steal_on_input.lock().unwrap() =
        Some(FocusSnapshot { pointer: over.pointer, ..safari_front() });
    r.person.2.store(true, Ordering::SeqCst);
    let out = click(&r, "c2");
    assert_eq!(out.body["focus"]["moved_by"], "person", "{:?}", out.body);
    assert!(r.desktop.restores().is_empty());
}

#[test]
fn typing_never_hands_an_unrelated_app_the_front() {
    // Mail is no target of the call: a switch to it during the person's
    // input is theirs, pointer or not.
    let r = typing_rig();
    let mail = FocusSnapshot {
        pid: 40,
        app_id: "com.apple.mail".into(),
        window_id: Some("40".into()),
        top_pid: Some(40),
        pointer: Some(RESTING),
    };
    *r.desktop.steal_on_input.lock().unwrap() = Some(mail);
    r.person.2.store(true, Ordering::SeqCst);
    let out = click(&r, "c1");
    assert_eq!(out.body["focus"]["moved_by"], "person", "{:?}", out.body);
    assert!(r.desktop.restores().is_empty());
}

#[test]
fn launching_waits_for_the_person_and_never_starts_while_they_type() {
    let r = typing_rig();
    r.person.5.store(true, Ordering::SeqCst);
    let out = r.engine.call(&ctx("l1"), "launch_app", &json!({"app_id": "com.example.App"}));
    assert!(out.is_error);
    assert_eq!(out.code.as_deref(), Some("person_in_control"), "{:?}", out.body);
    assert!(
        !r.desktop.events().iter().any(|e| matches!(e, Event::Launch(_))),
        "no app was started"
    );
    assert_eq!(r.desktop.focus.lock().unwrap().clone(), Some(typing()));

    // Idle again: it launches.
    r.person.5.store(false, Ordering::SeqCst);
    let out = r.engine.call(&ctx("l2"), "launch_app", &json!({"app_id": "com.example.App"}));
    assert!(!out.is_error, "{:?}", out.body);
    assert!(r.desktop.events().iter().any(|e| matches!(e, Event::Launch(_))));
}

#[test]
fn a_permission_prompt_never_opens_while_the_person_types() {
    let r = typing_rig();
    r.person.5.store(true, Ordering::SeqCst);
    let out =
        r.engine.call(&ctx("p1"), "request_permission", &json!({"permission": "accessibility"}));
    assert_eq!(out.code.as_deref(), Some("person_in_control"), "{:?}", out.body);
    // Idle: it reaches the desktop (the fake one has no prompt to show).
    r.person.5.store(false, Ordering::SeqCst);
    let out =
        r.engine.call(&ctx("p2"), "request_permission", &json!({"permission": "accessibility"}));
    assert_ne!(out.code.as_deref(), Some("person_in_control"), "{:?}", out.body);
}

#[test]
fn input_that_meets_the_persons_waits_for_them() {
    // A click on the window under the person's own pointer, while they use it.
    let r = typing_rig();
    r.person.5.store(true, Ordering::SeqCst);
    *r.desktop.pointer.lock().unwrap() = Some(Point { x: 500.0, y: 400.0 });
    let out = click(&r, "c1");
    assert_eq!(out.code.as_deref(), Some("person_in_control"), "{:?}", out.body);
    assert!(
        !r.desktop.events().iter().any(|e| matches!(e, Event::Click { .. })),
        "nothing was clicked"
    );
    assert_eq!(r.desktop.focus.lock().unwrap().clone(), Some(typing()));
}

#[test]
fn audit_retains_metadata_only_and_bounds_agent_labels() {
    let r = rig();
    let context = CallContext {
        label: format!("Fixture\n\t Agent {} fixture-private-label-tail", "x".repeat(100)),
        ..ctx("audit-fixture")
    };
    let mut out = ToolOutput::ok(json!({
        "route": "fixture-route",
        "tree": "fixture-private-tree",
        "data_base64": "fixture-private-recording",
        "text": "fixture-private-input"
    }));
    out.png_base64 = Some("fixture-private-image".into());

    r.engine.write_audit(&context, "type_text", None, &out);
    let audit = std::fs::read_to_string(&r.audit).unwrap();
    let line: Value = serde_json::from_str(audit.lines().last().unwrap()).unwrap();
    assert_eq!(line["session"], "s1");
    assert_eq!(line["tool"], "type_text");
    assert_eq!(line["route"], "fixture-route");
    assert_eq!(line["ok"], true);
    let label = line["agent"].as_str().unwrap();
    assert_eq!(label, safe_label(&context.label));
    assert!(label.starts_with("Fixture Agent "));
    assert!(label.chars().count() <= LABEL_MAX_CHARS);
    assert!(!label.chars().any(char::is_control));
    assert!(!audit.contains("fixture-private-"));
    let fields = line.as_object().unwrap();
    assert_eq!(fields.len(), 9);
    for key in ["ts", "session", "agent", "origin", "tool", "app", "ok", "code", "route"] {
        assert!(fields.contains_key(key), "{key}");
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&r.audit).unwrap().permissions().mode() & 0o777, 0o600);
    }
}

#[test]
fn audit_preserves_normal_labels_and_omits_error_details() {
    let r = rig();
    let context = ctx("audit-error");
    let out = ToolOutput::error("fixture_error", "fixture-private-error-detail");

    r.engine.write_audit(&context, "screenshot", None, &out);
    let audit = std::fs::read_to_string(&r.audit).unwrap();
    let line: Value = serde_json::from_str(audit.lines().last().unwrap()).unwrap();
    assert_eq!(line["agent"], "Claude");
    assert_eq!(line["code"], "fixture_error");
    assert_eq!(line["ok"], false);
    assert!(!audit.contains("fixture-private-error-detail"));
}
