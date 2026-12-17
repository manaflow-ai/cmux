//! `move_pointer` through the engine on the fake desktop: it resolves its
//! target as `click` does (window pixels, an element's small id, a display
//! point hit-tested to its window), presses nothing, and keeps the policy.

use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use super::*;
use crate::desktop::fake::{Event, FakeDesktop};

struct Recorder(Mutex<Vec<CursorEvent>>);
impl CursorSink for Recorder {
    fn show(&self, e: CursorEvent) {
        self.0.lock().unwrap().push(e);
    }
}

fn ctx() -> CallContext {
    CallContext {
        session: "s1".into(),
        label: "Claude".into(),
        call_id: None,
        origin: OriginKind::Local,
        tag: None,
        scope: None,
    }
}

fn rig(config: PolicyConfig) -> (Arc<FakeDesktop>, Engine, Arc<Recorder>) {
    let d = Arc::new(FakeDesktop::standard());
    let rec = Arc::new(Recorder(Mutex::new(vec![])));
    let mut parts = EngineParts::new(d.clone());
    let now = Arc::new(AtomicU64::new(0));
    let (a, b) = (now.clone(), now);
    parts.sleep = Arc::new(move |t| {
        a.fetch_add(t.as_millis() as u64, Ordering::SeqCst);
    });
    parts.clock = Arc::new(move || Duration::from_millis(b.load(Ordering::SeqCst)));
    parts.config = config;
    parts.cursor = rec.clone();
    (d, Engine::new(parts), rec)
}

fn moves(d: &FakeDesktop) -> Vec<Event> {
    d.events().into_iter().filter(|e| matches!(e, Event::Move { .. })).collect()
}

#[test]
fn window_pixels_map_to_desktop_points_as_a_click_does() {
    let (d, e, rec) = rig(PolicyConfig::default());
    e.call(&ctx(), "screenshot", &json!({"window_id": "1"}));
    rec.0.lock().unwrap().clear();
    // Window 1 is 800x600 pt at 100,100, at 2x downscaled to 1456 px wide.
    let k = 800.0 / 1456.0;
    let out = e.call(&ctx(), "move_pointer", &json!({"window_id": "1", "x": 728.0, "y": 364.0}));
    assert!(!out.is_error, "{}", out.body);
    let events = d.events();
    assert_eq!(events.len(), 1, "a hover presses nothing: {events:?}");
    let Event::Move { window, point: Some(p), element: None, delivery } = &events[0] else {
        panic!("{events:?}")
    };
    assert_eq!(window, "1");
    assert_eq!(*delivery, Delivery::Background);
    assert!((p.x - (100.0 + 728.0 * k)).abs() < 1e-6 && (p.y - (100.0 + 364.0 * k)).abs() < 1e-6);
    // The agent cursor glides there and does not click.
    let cursor = rec.0.lock().unwrap();
    assert!(matches!(cursor.first(), Some(CursorEvent::Move { at, .. }) if at == p));
    assert!(!cursor.iter().any(|c| matches!(c, CursorEvent::Click { .. })));
    // The result shows the window after the move, as click's does.
    assert!(out.body.get("state").is_some(), "{}", out.body);
}

#[test]
fn an_element_id_reaches_the_desktop_as_the_element() {
    let (d, e, _) = rig(PolicyConfig::default());
    let out = e.call(&ctx(), "move_pointer", &json!({"window_id": "1", "element_id": "e1"}));
    assert!(!out.is_error, "{}", out.body);
    assert_eq!(
        moves(&d),
        vec![Event::Move {
            window: "1".into(),
            point: None,
            element: Some("e1".into()),
            delivery: Delivery::Background,
        }]
    );
}

#[test]
fn a_display_point_is_hit_tested_to_its_window_and_denied_apps_stay_denied() {
    let (d, e, _) = rig(PolicyConfig::default());
    let shot = e.call(&ctx(), "screenshot", &json!({}));
    // Display is 1000x800 pt at 2x. The two resized dimensions round separately.
    let kx = shot.body["width"].as_f64().unwrap() / 1000.0;
    let ky = shot.body["height"].as_f64().unwrap() / 800.0;
    let out = e.call(&ctx(), "move_pointer", &json!({"x": 150.0 * kx, "y": 150.0 * ky}));
    assert!(!out.is_error, "{}", out.body);
    let moved = moves(&d);
    let [Event::Move { window, point: Some(p), .. }] = moved.as_slice() else {
        panic!("{:?}", d.events())
    };
    assert_eq!(window, "1");
    assert!((p.x - 150.0).abs() < 1e-6 && (p.y - 150.0).abs() < 1e-6);
    // (250, 250) pt is 1Password, on top: denied, and nothing moves.
    let out = e.call(&ctx(), "move_pointer", &json!({"x": 250.0 * kx, "y": 250.0 * ky}));
    assert_eq!(out.code.as_deref(), Some("app_denied"));
    assert_eq!(moves(&d).len(), 1);
}

#[test]
fn a_move_needs_a_target_it_can_place() {
    let (d, e, _) = rig(PolicyConfig::default());
    // A window and no element or point.
    let out = e.call(&ctx(), "move_pointer", &json!({"window_id": "1"}));
    assert_eq!(out.code.as_deref(), Some("invalid_arguments"), "{}", out.body);
    assert!(out.body.to_string().contains("move_pointer needs element_id or x and y"));
    // Window pixels with no screenshot of the window.
    let out = e.call(&ctx(), "move_pointer", &json!({"window_id": "1", "x": 5.0, "y": 5.0}));
    assert_eq!(out.code.as_deref(), Some("no_screenshot"), "{}", out.body);
    // A display point with no display screenshot.
    let out = e.call(&ctx(), "move_pointer", &json!({"x": 5.0, "y": 5.0}));
    assert_eq!(out.code.as_deref(), Some("invalid_arguments"), "{}", out.body);
    assert!(out.body.to_string().contains("move_pointer with no window_id"));
    assert!(d.events().is_empty(), "{:?}", d.events());
}

#[test]
fn foreground_needs_its_setting_and_is_passed_on() {
    let args = json!({"window_id": "1", "element_id": "e1", "delivery": "foreground"});
    let (d, e, _) = rig(PolicyConfig::default());
    let out = e.call(&ctx(), "move_pointer", &args);
    assert_eq!(out.code.as_deref(), Some("foreground_not_allowed"), "{}", out.body);
    assert!(d.events().is_empty());

    let config = PolicyConfig { allow_foreground: true, ..PolicyConfig::default() };
    let (d, e, _) = rig(config);
    let out = e.call(&ctx(), "move_pointer", &args);
    assert!(!out.is_error, "{}", out.body);
    let moved = moves(&d);
    let [Event::Move { delivery, .. }] = moved.as_slice() else { panic!("{:?}", d.events()) };
    assert_eq!(*delivery, Delivery::Foreground);
}

#[test]
fn move_pointer_is_an_acting_tool_with_click_targets() {
    let tool = tools::find("move_pointer").unwrap();
    assert!(tool.acts());
    assert!(tool.takes_delivery());
    let s = tool.schema();
    for key in ["window_id", "element_id", "x", "y", "delivery", "observe"] {
        assert!(s["properties"][key].is_object(), "{key}");
    }
    assert_eq!(s["required"], json!([]));
    // Says what it does to the person's focus and pointer.
    assert!(tool.description.contains("nothing takes focus"));
    assert!(tool.description.contains("the person's pointer still stays where it is"));
    assert!(!tool.description.contains("moves the person's real pointer"));
}

#[test]
fn get_ui_tree_type_text_press_key_and_screenshot_pin_resolved_window_id_before_cursor_event() {
    #[derive(Debug, PartialEq)]
    enum Entry {
        Target(Option<String>),
        Event(&'static str),
    }
    struct OrderedRecorder(Mutex<Vec<Entry>>);
    impl CursorSink for OrderedRecorder {
        fn show(&self, event: CursorEvent) {
            let kind = match event {
                CursorEvent::Look { .. } => "look",
                CursorEvent::Typing { .. } => "typing",
                CursorEvent::Keys { .. } => "keys",
                CursorEvent::Move { .. } => "move",
                CursorEvent::Click { .. } => "click",
                CursorEvent::Paused { .. } => "paused",
                _ => "other",
            };
            self.0.lock().unwrap().push(Entry::Event(kind));
        }
        fn set_target_window(&self, _session: &str, window_id: Option<&str>) {
            self.0.lock().unwrap().push(Entry::Target(window_id.map(str::to_string)));
        }
    }

    let d = Arc::new(FakeDesktop::standard());
    let rec = Arc::new(OrderedRecorder(Mutex::new(Vec::new())));
    let mut parts = EngineParts::new(d);
    parts.cursor = rec.clone();
    let e = Engine::new(parts);

    // get_ui_tree must pin resolved window.id ("1") directly before emitting Look.
    let out = e.call(&ctx(), "get_ui_tree", &json!({"window_id": "1"}));
    assert!(!out.is_error, "{}", out.body);
    {
        let log = rec.0.lock().unwrap();
        let look_idx = log.iter().position(|e| *e == Entry::Event("look")).expect("look event");
        assert_eq!(log[look_idx - 1], Entry::Target(Some("1".into())), "{log:?}");
        assert!(
            log.iter().filter(|e| **e == Entry::Target(Some("1".into()))).count() >= 2,
            "expected pre-call target plus explicit pin before Look: {log:?}"
        );
    }
    rec.0.lock().unwrap().clear();

    // type_text pins resolved window.id ("1") in act_on directly before Typing.
    let out = e.call(&ctx(), "type_text", &json!({"window_id": "1", "text": "90+12"}));
    assert!(!out.is_error, "{}", out.body);
    {
        let log = rec.0.lock().unwrap();
        let idx = log.iter().position(|e| *e == Entry::Event("typing")).expect("typing event");
        assert_eq!(log[idx - 1], Entry::Target(Some("1".into())), "{log:?}");
        assert!(
            log.iter().filter(|e| **e == Entry::Target(Some("1".into()))).count() >= 2,
            "expected pre-call target plus explicit pin in act_on before Typing: {log:?}"
        );
    }
    rec.0.lock().unwrap().clear();

    // press_key pins resolved window.id ("1") in act_on directly before Keys.
    let out = e.call(&ctx(), "press_key", &json!({"window_id": "1", "keys": "Return"}));
    assert!(!out.is_error, "{}", out.body);
    {
        let log = rec.0.lock().unwrap();
        let idx = log.iter().position(|e| *e == Entry::Event("keys")).expect("keys event");
        assert_eq!(log[idx - 1], Entry::Target(Some("1".into())), "{log:?}");
        assert!(
            log.iter().filter(|e| **e == Entry::Target(Some("1".into()))).count() >= 2,
            "expected pre-call target plus explicit pin in act_on before Keys: {log:?}"
        );
    }
    rec.0.lock().unwrap().clear();

    // Display screenshot clears target window (None) directly before Look.
    let out = e.call(&ctx(), "screenshot", &json!({}));
    assert!(!out.is_error, "{}", out.body);
    {
        let log = rec.0.lock().unwrap();
        let idx = log.iter().position(|e| *e == Entry::Event("look")).expect("display look event");
        assert_eq!(log[idx - 1], Entry::Target(None), "{log:?}");
    }
}

#[test]
fn invalid_window_pixel_targets_never_dispatch_input() {
    let (d, e, _) = rig(PolicyConfig::default());
    let shot = e.call(&ctx(), "screenshot", &json!({"window_id": "1"}));
    assert!(!shot.is_error, "{}", shot.body);
    let width = shot.body["width"].as_f64().unwrap();
    let height = shot.body["height"].as_f64().unwrap();
    for (x, y) in [(-0.01, 100.0), (100.0, -0.01), (width, 100.0), (100.0, height)] {
        for tool in ["click", "move_pointer", "scroll"] {
            let out = e.call(
                &ctx(),
                tool,
                &json!({"window_id": "1", "x": x, "y": y, "dy": 2, "observe": false}),
            );
            assert_eq!(out.code.as_deref(), Some("point_outside_window"), "{tool}: {}", out.body);
        }
        for (from_x, from_y, to_x, to_y) in [(x, y, 100.0, 100.0), (100.0, 100.0, x, y)] {
            let out = e.call(
                &ctx(),
                "drag",
                &json!({"window_id": "1", "from_x": from_x, "from_y": from_y,
                    "to_x": to_x, "to_y": to_y, "observe": false}),
            );
            assert_eq!(out.code.as_deref(), Some("point_outside_window"), "{}", out.body);
        }
    }
    assert!(d.events().is_empty(), "{:?}", d.events());
}

#[test]
fn partial_scroll_points_are_refused_but_omitted_point_still_works() {
    let (d, e, _) = rig(PolicyConfig::default());
    e.call(&ctx(), "screenshot", &json!({"window_id": "1"}));
    for args in [
        json!({"window_id": "1", "x": 100.0, "dy": 2}),
        json!({"window_id": "1", "y": 100.0, "dy": 2}),
        json!({"window_id": "1", "x": "100", "y": 100.0, "dy": 2}),
        json!({"window_id": "1", "x": null, "y": null, "dy": 2}),
    ] {
        let out = e.call(&ctx(), "scroll", &args);
        assert_eq!(out.code.as_deref(), Some("invalid_arguments"), "{}", out.body);
    }
    assert!(d.events().is_empty(), "{:?}", d.events());
    let out = e.call(&ctx(), "scroll", &json!({"window_id": "1", "dy": 2, "observe": false}));
    assert!(!out.is_error, "{}", out.body);
    assert!(matches!(d.events().as_slice(), [Event::Scroll { .. }]));
}

#[test]
fn display_pixels_outside_observation_cannot_select_a_window() {
    let (d, e, _) = rig(PolicyConfig::default());
    let shot = e.call(&ctx(), "screenshot", &json!({}));
    assert!(!shot.is_error, "{}", shot.body);
    let width = shot.body["width"].as_f64().unwrap();
    let height = shot.body["height"].as_f64().unwrap();
    // Even if a window lies immediately beyond the captured display, its
    // pixels were never in the observation used by this action.
    *d.reframed.lock().unwrap() =
        vec![("1".into(), Rect { x: 1000.0, y: 100.0, width: 800.0, height: 600.0 })];
    for tool in ["click", "move_pointer"] {
        let out = e.call(
            &ctx(),
            tool,
            &json!({"x": width + 5.0, "y": height / 2.0, "observe": false}),
        );
        assert_eq!(out.code.as_deref(), Some("point_outside_screenshot"), "{}", out.body);
    }
    assert!(d.events().is_empty(), "{:?}", d.events());
}

#[test]
fn launch_app_accepts_app_alias_for_app_id_and_enforces_policy() {
    let mut cfg = PolicyConfig::default();
    cfg.denied_apps.push("com.example.Secret".into());
    let (_d, engine, _rec) = rig(cfg);

    let ok = engine.call(&ctx(), "launch_app", &json!({"app": "com.example.Notes"}));
    assert!(!ok.is_error, "expected `app` alias to work: {}", ok.body);

    let denied = engine.call(&ctx(), "launch_app", &json!({"app": "com.example.Secret"}));
    assert!(denied.is_error, "expected denied app via `app` alias to be refused");
    assert_eq!(denied.body.get("code"), Some(&json!("app_denied")));

    let missing = engine.call(&ctx(), "launch_app", &json!({}));
    assert!(missing.is_error);
    assert_eq!(missing.body.get("code"), Some(&json!("invalid_arguments")));
}
