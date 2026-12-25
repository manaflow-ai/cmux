//! A stop that comes while a call runs, one agent's or everyone's: the call sends nothing more
//! and leaves no button down. The fake desktop reports every single key and drag event; sleeps
//! advance a fake clock.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, Weak};
use std::time::Duration;

use serde_json::{Value, json};

use super::*;
use crate::desktop::fake::{Event, FakeDesktop, Single};
use crate::engine::{
    ANTHROPIC_TYPING_DELAY, CallContext, Engine, EngineParts, Origin, PersonActivity,
};
use crate::gesture::Drag;

/// What the person does while a call runs.
#[derive(Clone, Copy, Debug)]
enum Person {
    StopsThisAgent,
    StopsAll,
}

const BOTH: [Person; 2] = [Person::StopsThisAgent, Person::StopsAll];

/// When they do it.
#[derive(Clone, Copy)]
enum When {
    /// After this many single events.
    Event(usize),
    /// In a pause of this length.
    Pause(Duration),
    /// After the permission check, before the first event: the call waits there until the
    /// person lets go of the mouse and keyboard.
    Permitted,
    Never,
}

/// The person uses the mouse when the call waits for them, and stops it.
struct AtTheMouse(Arc<OnceLock<Weak<Engine>>>, Person);

impl PersonActivity for AtTheMouse {
    fn wait_idle(&self, _limit: Duration) -> bool {
        act(&self.0, self.1);
        true
    }
}

struct Bench {
    desktop: Arc<FakeDesktop>,
    engine: Arc<Engine>,
}

fn act(engine: &OnceLock<Weak<Engine>>, person: Person) {
    let engine = engine.get().and_then(Weak::upgrade).expect("the engine is up");
    match person {
        Person::StopsThisAgent => {
            engine.stop_session("s1", "Claude");
        }
        Person::StopsAll => engine.revoke_sessions(),
    }
}

fn bench(person: Person, when: When) -> Bench {
    let slot: Arc<OnceLock<Weak<Engine>>> = Arc::default();
    let mut desktop = FakeDesktop::standard();
    if matches!(when, When::Permitted) {
        // The window the person is in: a call waits for them before it acts there.
        desktop.windows.iter_mut().for_each(|w| w.focused = w.id == "1");
    }
    let desktop = Arc::new(desktop);
    let mut parts = EngineParts::new(desktop.clone());
    let now = Arc::new(AtomicU64::new(0));
    let (ahead, engine) = (now.clone(), slot.clone());
    parts.sleep = Arc::new(move |time| {
        if matches!(when, When::Pause(pause) if pause == time) {
            act(&engine, person);
        }
        ahead.fetch_add(time.as_millis() as u64, Ordering::SeqCst);
    });
    parts.clock = Arc::new(move || Duration::from_millis(now.load(Ordering::SeqCst)));
    if matches!(when, When::Permitted) {
        parts.config.pause_on_takeover = true;
        parts.takeover = Arc::new(AtTheMouse(slot.clone(), person));
    }
    if let When::Event(at) = when {
        let engine = slot.clone();
        *desktop.on_single.lock().unwrap() = Some(Box::new(move |count| {
            if count == at {
                act(&engine, person);
            }
        }));
    }
    let engine = Arc::new(Engine::new(parts));
    slot.set(Arc::downgrade(&engine)).expect("set once");
    Bench { desktop, engine }
}

impl Bench {
    fn call(&self, call: &str, tool: &str, args: &Value) -> ToolOutput {
        let ctx = CallContext {
            session: "s1".into(),
            label: "Claude".into(),
            call_id: Some(call.into()),
            origin: Origin::Local,
            tag: None,
            scope: None,
        };
        self.engine.call(&ctx, tool, args)
    }

    fn singles(&self) -> Vec<Single> {
        self.desktop.singles.lock().unwrap().clone()
    }
}

/// The agent reads that the person stopped it, and whether it had acted.
fn assert_stopped(out: &ToolOutput, person: Person, acted: bool) {
    assert!(out.is_error, "{person:?}: {:?}", out.body);
    assert_eq!(out.code.as_deref(), Some(STOPPED_CODE), "{person:?}: {:?}", out.body);
    let message = match person {
        Person::StopsThisAgent => STOPPED_MESSAGE,
        Person::StopsAll => REVOKED_MESSAGE,
    };
    assert_eq!(out.body["error"], message, "{person:?}");
    assert_eq!(out.body["stopped_during_call"], true, "{person:?}: {:?}", out.body);
    assert_eq!(out.body["acted_before_stop"], acted, "{person:?}: {:?}", out.body);
}

fn typing(settle: Option<&str>) -> Value {
    let mut args = json!({"window_id": "1", "text": "a".repeat(2000), "observe": false});
    if let Some(settle) = settle {
        args["settle"] = json!(settle);
    }
    args
}

fn dragging() -> Value {
    json!({"window_id": "1", "from": {"x": 10, "y": 10}, "to": {"x": 200, "y": 200},
        "from_x": 10, "from_y": 10, "to_x": 200, "to_y": 200, "observe": false})
}

#[test]
fn typing_ends_at_the_next_key() {
    for person in BOTH {
        let b = bench(person, When::Event(10));
        let out = b.call("t", "type_text", &typing(None));
        assert_stopped(&out, person, true);
        assert_eq!(b.singles().len(), 10, "{person:?}");
        let typed = b.desktop.events();
        assert!(matches!(&typed[..], [Event::Type { text, .. }] if text.len() == 10), "{typed:?}");
    }
}

#[test]
fn paced_typing_ends_at_the_next_key() {
    for person in BOTH {
        let b = bench(person, When::Pause(ANTHROPIC_TYPING_DELAY));
        let out = b.call("t", "type_text", &typing(Some("anthropic")));
        assert_stopped(&out, person, true);
        assert_eq!(b.singles().len(), 1, "{person:?}");
    }
}

#[test]
fn a_drag_lets_go_of_the_button_where_it_is() {
    for person in BOTH {
        let b = bench(person, When::Event(4));
        b.call("s", "screenshot", &json!({"window_id": "1"}));
        let out = b.call("d", "drag", &dragging());
        assert_stopped(&out, person, true);
        let expected = [Drag::Press, Drag::Move, Drag::Move, Drag::Move, Drag::Release];
        assert_eq!(b.singles(), expected.map(Single::Drag), "{person:?}");
    }
}

#[test]
fn a_wait_ends_as_stopped() {
    for person in BOTH {
        let b = bench(person, When::Pause(Duration::from_millis(777)));
        let out = b.call("w", "wait", &json!({"window_id": "1", "ms": 777, "duration": 0.777}));
        assert_stopped(&out, person, false);
        assert!(out.png_base64.is_none(), "{person:?}: no look after the stop");
    }
}

#[test]
fn a_batch_ends_inside_its_step_and_starts_no_other() {
    for person in BOTH {
        let b = bench(person, When::Event(3));
        let out = b.call(
            "b",
            "batch",
            &json!({"window_id": "1", "observe": false, "actions": [
                {"action": "type_text", "text": "hello"},
                {"action": "press_key", "keys": "Return"},
                {"action": "click", "element_id": "e1"}
            ]}),
        );
        assert_stopped(&out, person, true);
        assert_eq!(out.body["completed"], 0, "{person:?}: {:?}", out.body);
        assert_eq!(b.singles().len(), 3, "{person:?}");
        assert_eq!(b.desktop.events().len(), 1, "{person:?}: only the cut-off text");
    }
}

/// The stop lands between the permission check and the first event.
#[test]
fn a_call_that_was_just_allowed_sends_nothing() {
    let click = json!({"window_id": "1", "element_id": "e1", "observe": false});
    let keys = json!({"window_id": "1", "keys": "Return", "observe": false});
    let calls = [
        ("type_text", typing(None)),
        ("type_text", typing(Some("anthropic"))),
        ("drag", dragging()),
        ("click", click),
        ("press_key", keys),
    ];
    for person in BOTH {
        for (tool, args) in &calls {
            let b = bench(person, When::Permitted);
            let out = b.call("r", tool, args);
            assert_eq!(b.desktop.events(), vec![], "{person:?} {tool}: {:?}", out.body);
            assert_eq!(b.singles(), vec![], "{person:?} {tool}: {:?}", out.body);
            assert_stopped(&out, person, false);
        }
    }
}

/// Stopping all leaves no agent stopped: with a new grant it acts again, and until then the
/// window it was typing into is free.
#[test]
fn a_new_grant_after_stopping_all_works() {
    let b = bench(Person::StopsAll, When::Event(2));
    let mut config = b.engine.config();
    config.mode = crate::policy::Mode::AskEveryTime;
    b.engine.set_config(config);
    b.engine.sessions().grant("s1", "com.apple.Safari");
    let text = json!({"window_id": "1", "text": "hello", "observe": false});
    assert_stopped(&b.call("a", "type_text", &text), Person::StopsAll, true);
    assert!(b.engine.leases().of_session("s1").is_empty());
    let refused = b.call("b", "type_text", &text);
    assert_eq!(refused.code.as_deref(), Some("approval_unavailable"), "{:?}", refused.body);
    b.engine.sessions().grant("s1", "com.apple.Safari");
    let out = b.call("c", "type_text", &text);
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(b.singles().len(), 2 + 5);
}

#[test]
fn nothing_changes_for_a_call_nobody_stops() {
    let b = bench(Person::StopsAll, When::Never);
    b.engine.revoke_sessions();
    let out = b.call("t", "type_text", &typing(None));
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(b.singles().len(), 2000);
    b.call("s", "screenshot", &json!({"window_id": "1"}));
    let out = b.call("d", "drag", &dragging());
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(b.singles().last(), Some(&Single::Drag(Drag::Release)));
}

/// The real pause: the stop ends it, long before its 20 s are over.
#[test]
fn a_pause_wakes_at_the_stop() {
    for person in BOTH {
        let stops = Arc::new(Stops::default());
        let (began, begins) = std::sync::mpsc::channel();
        let call = std::thread::spawn({
            let stops = stops.clone();
            move || {
                let _running = enter(&stops, "s1");
                began.send(()).unwrap();
                let start = std::time::Instant::now();
                sleep(Duration::from_secs(20));
                (ended(), start.elapsed() < Duration::from_secs(15))
            }
        });
        begins.recv().unwrap();
        let end = match person {
            Person::StopsThisAgent => {
                stops.stop("s1");
                End::Stopped
            }
            Person::StopsAll => {
                stops.revoke_all();
                End::Revoked
            }
        };
        assert_eq!(call.join().unwrap(), (Some(end), true));
    }
}
