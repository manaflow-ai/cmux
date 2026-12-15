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
fn repeated_actions_on_same_window_keep_preview_stream_generation_and_cursor() {
    struct PreviewRecorder(Mutex<Vec<(Vec<String>, u64)>>);
    impl crate::preview::PreviewSource for PreviewRecorder {
        fn stream(&self, windows: &[String], _long_side: u32, _fps: u32, generation: u64) {
            self.0.lock().unwrap().push((windows.to_vec(), generation));
        }
    }

    let d = Arc::new(FakeDesktop::standard());
    let streams = Arc::new(PreviewRecorder(Mutex::new(Vec::new())));
    let mut parts = EngineParts::new(d);
    let now = Arc::new(AtomicU64::new(0));
    let (a, b) = (now.clone(), now);
    parts.sleep = Arc::new(move |t| {
        a.fetch_add(t.as_millis() as u64, Ordering::SeqCst);
    });
    parts.clock = Arc::new(move || Duration::from_millis(b.load(Ordering::SeqCst)));
    let mut config = PolicyConfig::default();
    config.live_preview = true;
    parts.config = config;
    parts.preview = streams.clone();
    let e = Engine::new(parts);
    e.preview().watch(Arc::new(|_| true));

    // First look on window "1" starts the stream and seeds the preview cursor.
    let shot = e.call(&ctx(), "screenshot", &json!({"window_id": "1"}));
    assert!(!shot.is_error, "{}", shot.body);
    let gen1 = streams.0.lock().unwrap().last().expect("stream started").1;
    e.preview().frame_for_generation("1", gen1, b"frame-1");
    let first_card = e.preview().card("s1").expect("preview card after first frame");
    assert_eq!(first_card["pointer"]["x"], 0.5);
    assert_eq!(first_card["pointer"]["y"], 0.5);

    // Clicking the same window must not bump stream_generation or discard frames.
    let click = e.call(&ctx(), "click", &json!({"window_id": "1", "x": 364.0, "y": 364.0}));
    assert!(!click.is_error, "{}", click.body);
    let gen_after_click = streams.0.lock().unwrap().last().unwrap().1;
    assert_eq!(gen_after_click, gen1, "same-window click must not restart preview stream");
    let clicked_card = e.preview().card("s1").expect("preview card after click");
    assert_eq!(clicked_card["pointer"]["click"], 1);
    let clicked_x = clicked_card["pointer"]["x"].as_f64().unwrap();
    let clicked_y = clicked_card["pointer"]["y"].as_f64().unwrap();
    assert!((clicked_x - 0.25).abs() < 0.01, "expected x ~0.25, got {clicked_x}");

    // Typing on the same window must keep both the stream generation and the clicked pointer.
    let typed = e.call(&ctx(), "type_text", &json!({"window_id": "1", "text": "42"}));
    assert!(!typed.is_error, "{}", typed.body);
    let gen_after_type = streams.0.lock().unwrap().last().unwrap().1;
    assert_eq!(gen_after_type, gen1, "same-window type_text must not restart preview stream");
    let typed_card = e.preview().card("s1").expect("preview card after type_text");
    assert_eq!(typed_card["pointer"]["x"].as_f64().unwrap(), clicked_x);
    assert_eq!(typed_card["pointer"]["y"].as_f64().unwrap(), clicked_y);
}
