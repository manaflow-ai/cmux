//! Deterministic event sequences through the production engine, with no
//! model, display, native input, or wall-clock waits.
//!
//! Reproduce a failure using its printed seed:
//! `CMUX_CU_SIM_SEED=123 cargo test -p cmux-computer-use --no-default-features --test seeded_engine`.
//! The seed generator and step count are part of the replay contract.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use cmux_computer_use::desktop::fake::{Event, FakeDesktop};
use cmux_computer_use::engine::{CallContext, Engine, EngineParts, Origin, PersonActivity};
use cmux_computer_use::leases::LEASED_CODE;
use cmux_computer_use::stop::STOPPED_CODE;
use serde_json::{Value, json};

const STEPS: usize = 96;
const SEEDS: [u64; 8] = [0, 1, 2, 3, 17, 123, 20261214, u64::MAX];

/// Stable, dependency-free generator. Use the high bits of the LCG.
struct Generator(u64);

impl Generator {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1);
        self.0 >> 32
    }
}

fn seeds() -> Vec<u64> {
    match std::env::var("CMUX_CU_SIM_SEED") {
        Ok(seed) => vec![seed.parse().expect("CMUX_CU_SIM_SEED must be a decimal u64")],
        Err(std::env::VarError::NotPresent) => SEEDS.to_vec(),
        Err(err) => panic!("invalid CMUX_CU_SIM_SEED: {err}"),
    }
}

#[derive(Default)]
struct Person(AtomicBool);

impl PersonActivity for Person {
    fn wait_idle(&self, _limit: Duration) -> bool {
        !self.0.load(Ordering::SeqCst)
    }
}

fn context(session: &str, call: &str) -> CallContext {
    CallContext {
        session: session.into(),
        label: format!("simulation {session}"),
        call_id: Some(call.into()),
        origin: Origin::Local,
        tag: None,
        scope: None,
    }
}

fn text_args(window: &str, text: &str) -> Value {
    json!({"window_id": window, "text": text, "observe": false, "settle": "openai"})
}

fn expected_type(window: &str, text: &str) -> Event {
    Event::Type { window: window.into(), element: None, text: text.into() }
}

fn instant_time(parts: &mut EngineParts) {
    let clock = Arc::new(AtomicU64::new(0));
    let sleep_clock = clock.clone();
    parts.sleep = Arc::new(move |duration| {
        sleep_clock.fetch_add(duration.as_millis() as u64, Ordering::SeqCst);
    });
    parts.clock = Arc::new(move || Duration::from_millis(clock.load(Ordering::SeqCst)));
}

fn fixture() -> Arc<FakeDesktop> {
    let mut desktop = FakeDesktop::standard();
    // Window 1 is the one the person can take over. Window 3 belongs to a
    // different, allowed fixture app, so background work there can continue.
    let mut app = desktop.apps[0].clone();
    app.id = "test.simulation.second".into();
    app.name = "Second fixture".into();
    app.pid = 30;
    desktop.apps.push(app.clone());
    let mut window = desktop.windows[1].clone();
    window.id = "3".into();
    window.app_id = app.id;
    window.pid = app.pid;
    window.title = "Second fixture".into();
    desktop.windows.push(window);
    desktop.windows[1].focused = true;
    Arc::new(desktop)
}

/// Check the complete input ledger after each event, not just the API reply.
/// A refused, failed or retried call must never append an input event. The
/// two sessions have different allowed windows; every input must reach the
/// requested window with exactly the requested payload.
#[test]
fn seeded_engine_interleaved_sessions() {
    for seed in seeds() {
        let desktop = fixture();
        let person = Arc::new(Person::default());
        let mut parts = EngineParts::new(desktop.clone());
        instant_time(&mut parts);
        parts.config.live_preview = false;
        parts.takeover = person.clone();
        let engine = Engine::new(parts);
        let mut generator = Generator(seed);
        let mut expected = Vec::new();
        let mut trace = Vec::new();
        let mut busy = false;
        let mut denied = false;
        let mut stopped = [false; 2];
        let sessions = ["a", "b"];
        let windows = ["1", "3"];

        // Establish the leases and a positive control on both windows.
        for (session, window) in sessions.into_iter().zip(windows) {
            let out = engine.call(
                &context(session, "initial"),
                "type_text",
                &text_args(window, "initial"),
            );
            assert!(!out.is_error, "seed={seed} initial {session}: {}", out.body);
            expected.push(expected_type(window, "initial"));
        }
        assert_eq!(desktop.events(), expected, "seed={seed} initial");

        for step in 0..STEPS {
            let index = (generator.next() % 2) as usize;
            let session = sessions[index];
            let window = windows[index];
            let operation = generator.next() % 10;
            let call = context(session, &format!("step-{step}"));
            let payload = format!("seed-{seed}-step-{step}");
            trace.push(format!("{step}: {session} op={operation}"));

            match operation {
                0 => {
                    stopped[index] = !stopped[index];
                    if stopped[index] {
                        engine.stop_session(session, &call.label);
                    } else {
                        engine.resume_session(session);
                    }
                }
                1 => {
                    busy = !busy;
                    person.0.store(busy, Ordering::SeqCst);
                }
                2 => {
                    denied = !denied;
                    let mut config = engine.config();
                    if denied {
                        config.denied_apps.push("com.apple.Safari".into());
                    } else {
                        config.denied_apps.retain(|app| app != "com.apple.Safari");
                    }
                    engine.set_config(config);
                }
                _ => {
                    let target = if operation == 3 { windows[1 - index] } else { window };
                    let mut args = text_args(target, &payload);
                    // A malformed argument must fail before any input.
                    if operation == 4 {
                        args["text"] = json!(42);
                    }
                    // One deterministic desktop fault, before delivery.
                    if operation == 5 {
                        let next = *desktop.type_calls.lock().unwrap();
                        *desktop.type_fails_at.lock().unwrap() = Some(next);
                    }

                    let code = if stopped[index] {
                        Some(STOPPED_CODE)
                    } else if operation == 3 {
                        Some(LEASED_CODE)
                    } else if operation == 4 {
                        Some("invalid_arguments")
                    } else if index == 0 && denied {
                        Some("app_denied")
                    } else if index == 0 && busy {
                        Some("person_in_control")
                    } else if operation == 5 {
                        Some("unsupported")
                    } else {
                        None
                    };
                    let out = engine.call(&call, "type_text", &args);
                    *desktop.type_fails_at.lock().unwrap() = None;
                    assert_eq!(
                        out.code.as_deref(),
                        code,
                        "seed={seed} step={step} trace={trace:?}: {}",
                        out.body
                    );
                    assert_eq!(
                        out.is_error,
                        code.is_some(),
                        "seed={seed} step={step} trace={trace:?}: {}",
                        out.body
                    );
                    if code.is_none() {
                        expected.push(expected_type(target, &payload));
                    }
                    assert_eq!(desktop.events(), expected, "seed={seed} trace={trace:?}");

                    // Model a lost reply to either a delivered or a refused
                    // call. The original call ID cannot cause another input.
                    if operation >= 6 {
                        trace.push(format!("{step}: {session} retry"));
                        let retry = engine.call(&call, "type_text", &args);
                        assert_eq!(
                            retry.code.as_deref(),
                            code,
                            "seed={seed} trace={trace:?}: {}",
                            retry.body
                        );
                    }
                }
            }
            assert_eq!(desktop.events(), expected, "seed={seed} trace={trace:?}");
            for (session, expected_stop) in sessions.into_iter().zip(stopped) {
                assert_eq!(
                    engine.is_stopped(session),
                    expected_stop,
                    "seed={seed} trace={trace:?}"
                );
            }
        }
    }
}

/// Inject the person's Stop at a virtual-time checkpoint in a multi-step
/// action. Resume and replay the interrupted call, then prove that a fresh
/// call still works. The actual desktop input ledger is the oracle.
#[test]
fn seeded_engine_interrupted_batch_replay() {
    for seed in seeds() {
        let desktop = Arc::new(FakeDesktop::standard());
        let mut parts = EngineParts::new(desktop.clone());
        parts.config.live_preview = false;
        let clock = Arc::new(AtomicU64::new(0));
        let sleep_clock = clock.clone();
        let stops = parts.stops.clone();
        let wait_ms = 100 + Generator(seed).next() % 500;
        parts.sleep = Arc::new(move |duration| {
            sleep_clock.fetch_add(duration.as_millis() as u64, Ordering::SeqCst);
            if duration == Duration::from_millis(wait_ms) {
                stops.stop("a");
            }
        });
        parts.clock = Arc::new(move || Duration::from_millis(clock.load(Ordering::SeqCst)));
        let engine = Engine::new(parts);
        let call = context("a", "interrupted");
        let args = json!({"window_id": "1", "observe": false, "actions": [
            {"action": "type_text", "text": "before"},
            {"action": "wait", "ms": wait_ms},
            {"action": "type_text", "text": "after"},
        ]});
        let out = engine.call(&call, "batch", &args);
        assert_eq!(out.code.as_deref(), Some(STOPPED_CODE), "seed={seed}: {}", out.body);
        assert_eq!(out.body["acted_before_stop"], true, "seed={seed}: {}", out.body);
        let expected = vec![expected_type("1", "before")];
        assert_eq!(desktop.events(), expected, "seed={seed} wait_ms={wait_ms}");
        assert!(engine.resume_session("a"), "seed={seed}");
        let _ = engine.call(&call, "batch", &args);
        assert_eq!(desktop.events(), expected, "seed={seed} interrupted batch replay");
        let fresh = engine.call(&context("a", "fresh"), "type_text", &text_args("1", "fresh"));
        assert!(!fresh.is_error, "seed={seed}: {}", fresh.body);
        assert_eq!(
            desktop.events(),
            vec![expected_type("1", "before"), expected_type("1", "fresh")],
            "seed={seed}"
        );
    }
}

/// Reopen the engine against the same action journal. Neither a completed
/// receipt nor an interrupted receipt is permission to dispatch again.
#[test]
fn seeded_engine_restart_receipts() {
    use std::path::PathBuf;

    struct StateDir(PathBuf);
    impl Drop for StateDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    for seed in seeds() {
        let path = std::env::temp_dir().join(format!("cmux-cu-sim-{}-{seed}", std::process::id()));
        std::fs::create_dir(&path).expect("create isolated simulation state");
        let state = StateDir(path);
        let desktop = Arc::new(FakeDesktop::standard());
        let start = || {
            let mut parts = EngineParts::new(desktop.clone());
            instant_time(&mut parts);
            parts.config.live_preview = false;
            parts.state_dir = Some(state.0.clone());
            Engine::new(parts)
        };
        let finished = context("a", "finished");
        let interrupted = context("a", "interrupted");
        let payload = format!("seed-{seed}");
        let args = text_args("1", &payload);
        {
            let engine = start();
            let out = engine.call(&finished, "type_text", &args);
            assert!(!out.is_error, "seed={seed}: {}", out.body);
            // Crash checkpoint: a start receipt exists, the worker never
            // records a result. Delivery is unknown to the new worker.
            engine
                .sessions()
                .begin("a", "interrupted")
                .unwrap_or_else(|e| panic!("seed={seed}: write the start receipt: {e}"));
        }
        let engine = start();
        let replay = engine.call(&finished, "type_text", &args);
        assert!(!replay.is_error, "seed={seed}: {}", replay.body);
        let uncertain = engine.call(&interrupted, "type_text", &args);
        assert_eq!(
            uncertain.code.as_deref(),
            Some("maybe_done"),
            "seed={seed}: {}",
            uncertain.body
        );
        assert_eq!(desktop.events(), vec![expected_type("1", &payload)], "seed={seed}");
        let fresh = engine.call(&context("a", "fresh"), "type_text", &args);
        assert!(!fresh.is_error, "seed={seed}: {}", fresh.body);
        assert_eq!(
            desktop.events(),
            vec![expected_type("1", &payload), expected_type("1", &payload)],
            "seed={seed}"
        );
    }
}

fn form(generation: u64) -> cmux_computer_use::desktop::Element {
    use cmux_computer_use::desktop::{Element, Rect};

    Element {
        id: format!("window-{generation}"),
        role: "window".into(),
        name: "Fixture".into(),
        identity: Some(1),
        frame: Some(Rect { x: 100.0, y: 100.0, width: 800.0, height: 600.0 }),
        children: vec![Element {
            id: format!("button-{generation}"),
            role: "button".into(),
            name: "Save".into(),
            identity: Some(generation),
            frame: Some(Rect { x: 150.0, y: 200.0, width: 80.0, height: 22.0 }),
            actions: vec!["press".into()],
            ..Element::default()
        }],
        ..Element::default()
    }
}

/// The OS may recycle a visually identical row or button between a look and
/// its use. Inject the replacement before the use-time walk, even though the
/// visible name, role and geometry have not changed.
#[test]
fn seeded_engine_stale_element_on_next_walk() {
    for seed in seeds() {
        let desktop = Arc::new(FakeDesktop::standard());
        let generation = 2 + Generator(seed).next();
        *desktop.tree.lock().unwrap() = Some(form(generation));
        let mut parts = EngineParts::new(desktop.clone());
        instant_time(&mut parts);
        parts.config.live_preview = false;
        let engine = Engine::new(parts);
        let look = engine.call(&context("a", "look"), "get_ui_tree", &json!({"window_id": "1"}));
        assert!(!look.is_error, "seed={seed}: {}", look.body);
        let id = look.body["tree"]
            .as_str()
            .and_then(|tree| tree.lines().find(|line| line.contains("button \"Save\"")))
            .and_then(|line| line.trim().strip_prefix('['))
            .and_then(|line| line.split(']').next())
            .expect("fixture Save button in the outline");
        let next_walk = *desktop.walks.lock().unwrap() + 1;
        desktop.trees_from_walk.lock().unwrap().push((next_walk, form(generation + 1)));
        let args = json!({"window_id": "1", "element_id": id, "observe": false});
        let out = engine.call(&context("a", "stale"), "click", &args);
        assert_eq!(
            out.code.as_deref(),
            Some("stale_element"),
            "seed={seed} next_walk={next_walk}: {}",
            out.body
        );
        assert!(desktop.events().is_empty(), "seed={seed}: {:?}", desktop.events());
        // A freshly addressed replacement is still actionable.
        let args = json!({
            "window_id": "1",
            "element_id": format!("button-{}", generation + 1),
            "observe": false
        });
        let fresh = engine.call(&context("a", "fresh"), "click", &args);
        assert!(!fresh.is_error, "seed={seed}: {}", fresh.body);
        assert_eq!(desktop.events().len(), 1, "seed={seed}");
    }
}
