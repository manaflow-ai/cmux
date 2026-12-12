use std::sync::Mutex;

use serde_json::json;

use super::*;

/// A stand-in iPhone Mirroring: a window server list, an accessibility read, a capture, and a
/// record of what was posted, pressed, slept and launched.
#[derive(Default)]
struct Fake {
    pid: Option<i32>,
    windows: Vec<WindowEntry>,
    ax: Option<AxWindow>,
    screen: bool,
    accessibility: bool,
    frame: Option<RawFrame>,
    launch_error: Option<String>,
    log: Mutex<Vec<String>>,
    posted: Mutex<Vec<(i32, u32, Event)>>,
}

impl Fake {
    fn running() -> Fake {
        Fake {
            pid: Some(42),
            windows: vec![
                // Another app's window, a too-small one and a landscape one are never chosen.
                entry(1, 7, Rect { x: 0.0, y: 0.0, width: 400.0, height: 900.0 }),
                entry(2, 42, Rect { x: 5.0, y: 5.0, width: 40.0, height: 40.0 }),
                entry(3, 42, Rect { x: 0.0, y: 0.0, width: 800.0, height: 300.0 }),
                entry(4, 42, Rect { x: 100.0, y: 200.0, width: 340.0, height: 700.0 }),
            ],
            ax: Some(AxWindow::default()),
            screen: true,
            accessibility: true,
            ..Fake::default()
        }
    }

    fn log(&self) -> Vec<String> {
        self.log.lock().unwrap().clone()
    }
}

fn entry(id: u32, pid: i32, frame: Rect) -> WindowEntry {
    WindowEntry { id, pid, layer: 0, frame, on_screen: true }
}

impl Backend for Fake {
    fn running_pid(&self) -> Option<i32> {
        self.pid
    }
    fn windows(&self) -> Vec<WindowEntry> {
        self.windows.clone()
    }
    fn ax_main_window(&self, _pid: i32) -> Option<AxWindow> {
        self.ax.clone()
    }
    fn screen_capture_granted(&self) -> bool {
        self.screen
    }
    fn accessibility_granted(&self) -> bool {
        self.accessibility
    }
    fn capture(&self, window: u32) -> Result<RawFrame, String> {
        self.log.lock().unwrap().push(format!("capture {window}"));
        self.frame.clone().ok_or_else(|| "no capture".to_string())
    }
    fn post(&self, pid: i32, window: u32, event: &Event) -> Result<(), Failure> {
        self.posted.lock().unwrap().push((pid, window, event.clone()));
        Ok(())
    }
    fn press_menu(&self, pid: i32, key: &str, modifiers: i64) -> Result<(), Failure> {
        self.log.lock().unwrap().push(format!("menu {pid} {key} {modifiers}"));
        Ok(())
    }
    fn launch(&self) -> Result<(), String> {
        self.log.lock().unwrap().push("launch".into());
        self.launch_error.clone().map_or(Ok(()), Err)
    }
    fn sleep(&self, duration: Duration) {
        self.log.lock().unwrap().push(format!("sleep {}", duration.as_millis()));
    }
}

/// A 6 x 4 window capture at scale 2 whose middle 2 x 2 pixels are opaque.
fn frame() -> RawFrame {
    let (width, height) = (6u32, 4u32);
    let mut rgba = Vec::new();
    for y in 0..height {
        for x in 0..width {
            let opaque = (2..4).contains(&x) && (1..3).contains(&y);
            rgba.extend_from_slice(if opaque { &[10, 20, 30, 255] } else { &[0, 0, 0, 0] });
        }
    }
    RawFrame { width, height, rgba, scale: 2.0, origin: Point { x: 0.0, y: 0.0 } }
}

fn code(result: Result<Value, Failure>) -> &'static str {
    result.unwrap_err().code()
}

#[test]
fn requests_parse_as_the_swift_handler_reads_them() {
    assert_eq!(Request::parse(&json!({"op": "window"})), Ok(Request::Window { content: false }));
    assert_eq!(
        Request::parse(&json!({"op": "window", "content": true})),
        Ok(Request::Window { content: true })
    );
    assert_eq!(
        Request::parse(&json!({"op": "screenshot", "path": "/tmp/a.png", "crop": true})),
        Ok(Request::Screenshot { path: "/tmp/a.png".into(), crop: true })
    );
    assert_eq!(Request::parse(&json!({"op": "launch"})), Ok(Request::Launch));
    assert_eq!(
        Request::parse(&json!({"op": "perform", "steps": []})),
        Ok(Request::Perform(vec![]))
    );
    for (request, message) in [
        (json!({"op": "screenshot", "path": "a.png"}), "screenshot needs an absolute path"),
        (json!({"op": "screenshot"}), "screenshot needs an absolute path"),
        (json!({"op": "perform"}), "perform needs steps"),
        (json!({"op": "perform", "steps": [1]}), "perform needs steps"),
        (
            json!({"op": "perform", "steps": [{"kind": "move", "x": 1, "y": 2}, {"kind": "fly"}]}),
            "perform has a step this worker cannot read",
        ),
        (json!({"op": "delete"}), "unknown iphone-mirroring op delete"),
        (json!({}), "unknown iphone-mirroring op nil"),
    ] {
        assert_eq!(Request::parse(&request), Err(Failure::BadRequest(message.into())), "{request}");
    }
}

#[test]
fn steps_parse_the_drivers_fields() {
    let at = Point { x: 1.5, y: 2.0 };
    for (fields, step) in [
        (json!({"kind": "move", "x": 1.5, "y": 2}), Step::Move(at)),
        (json!({"kind": "down", "x": 1.5, "y": 2}), Step::Down(at, 1)),
        (json!({"kind": "down", "x": 1.5, "y": 2, "clicks": 2}), Step::Down(at, 2)),
        (json!({"kind": "drag", "x": 1.5, "y": 2}), Step::Drag(at)),
        (json!({"kind": "up", "x": 1.5, "y": 2, "clicks": 2}), Step::Up(at, 2)),
        (json!({"kind": "pause", "ms": 120}), Step::Pause(120)),
        (
            json!({"kind": "key", "code": 0, "flags": 131072, "text": "A"}),
            Step::Key { code: 0, flags: FLAG_SHIFT, text: Some("A".into()) },
        ),
        (
            json!({"kind": "key", "code": 36, "flags": 0, "text": null}),
            Step::Key { code: 36, flags: 0, text: None },
        ),
        (
            json!({"kind": "menu", "key": "1", "flags": 1048576}),
            Step::Menu { key: "1".into(), flags: FLAG_COMMAND },
        ),
        (
            json!({"kind": "scroll", "x": 1.5, "y": 2, "dy": -40}),
            Step::Scroll { at, dx: 0, dy: -40 },
        ),
    ] {
        assert_eq!(Step::parse(&fields), Some(step), "{fields}");
    }
    for fields in [
        json!({"kind": "move", "x": 1}),
        json!({"kind": "pause", "ms": 10001}),
        json!({"kind": "pause", "ms": -1}),
        json!({"kind": "key", "code": 256}),
        json!({"kind": "key", "code": 1, "flags": -1}),
        json!({"kind": "menu", "key": ""}),
        json!({"kind": "scroll", "x": 1, "y": 2, "dy": 1e12}),
        json!({"x": 1, "y": 2}),
    ] {
        assert_eq!(Step::parse(&fields), None, "{fields}");
    }
}

#[test]
fn events_aim_at_window_points_with_the_click_state() {
    let origin = Point { x: 100.0, y: 200.0 };
    let at = Point { x: 10.0, y: 20.0 };
    let global = Point { x: 110.0, y: 220.0 };
    assert_eq!(
        events(&Step::Down(at, 2), origin),
        vec![Event::Mouse { kind: MouseKind::Down, global, local: at, clicks: 2 }]
    );
    assert_eq!(
        events(&Step::Move(at), origin),
        vec![Event::Mouse { kind: MouseKind::Moved, global, local: at, clicks: 0 }]
    );
    assert_eq!(
        events(&Step::Drag(at), origin),
        vec![Event::Mouse { kind: MouseKind::Dragged, global, local: at, clicks: 1 }]
    );
    assert_eq!(
        events(&Step::Scroll { at, dx: 3, dy: -4 }, origin),
        vec![Event::Scroll { global, local: at, dx: 3, dy: -4 }]
    );
    let key = Step::Key { code: 0, flags: FLAG_SHIFT, text: Some("é".into()) };
    assert_eq!(
        events(&key, origin),
        vec![
            Event::Key { code: 0, down: true, flags: FLAG_SHIFT, text: vec![0xe9] },
            Event::Key { code: 0, down: false, flags: FLAG_SHIFT, text: vec![0xe9] },
        ]
    );
    assert!(events(&Step::Pause(5), origin).is_empty());
    assert!(events(&Step::Menu { key: "1".into(), flags: 0 }, origin).is_empty());
}

#[test]
fn menu_shortcut_flags_become_accessibility_modifiers() {
    assert_eq!(ax_modifiers(FLAG_COMMAND), 0);
    assert_eq!(ax_modifiers(FLAG_COMMAND | FLAG_SHIFT), 1);
    assert_eq!(ax_modifiers(FLAG_COMMAND | FLAG_OPTION | FLAG_CONTROL), 6);
    assert_eq!(ax_modifiers(0), 8);
}

#[test]
fn the_main_window_is_accessibilitys_else_the_largest_portrait_one() {
    let fake = Fake::running();
    assert_eq!(choose_window(&fake.windows, 42, None).map(|w| w.id), Some(4));
    let ax = AxWindow {
        frame: Rect { x: 0.5, y: 0.0, width: 801.0, height: 300.0 },
        ..AxWindow::default()
    };
    assert_eq!(choose_window(&fake.windows, 42, Some(&ax)).map(|w| w.id), Some(3));
    assert_eq!(choose_window(&fake.windows, 9, None), None);
}

#[test]
fn window_reports_the_state_and_a_prompt_means_not_connected() {
    let mut fake = Fake::running();
    let answer = handle(&fake, &json!({"op": "window"})).unwrap();
    assert_eq!(
        answer,
        json!({"pid": 42, "window": 4, "on_screen": true, "connected": true, "prompt": [],
               "frame": {"x": 100.0, "y": 200.0, "width": 340.0, "height": 700.0}})
    );
    fake.ax = Some(AxWindow { texts: vec!["Unlock Your iPhone".into()], ..AxWindow::default() });
    let answer = handle(&fake, &json!({"op": "window"})).unwrap();
    assert_eq!(answer["connected"], false);
    assert_eq!(answer["prompt"], json!(["Unlock Your iPhone"]));
    fake.ax = Some(AxWindow { has_button: true, ..AxWindow::default() });
    assert_eq!(handle(&fake, &json!({"op": "window"})).unwrap()["connected"], false);
    // No accessibility read: never claimed connected.
    fake.ax = None;
    assert_eq!(handle(&fake, &json!({"op": "window"})).unwrap()["connected"], false);
}

#[test]
fn refusals_carry_the_swift_handlers_codes() {
    let mut fake = Fake { pid: None, ..Fake::running() };
    assert_eq!(code(handle(&fake, &json!({"op": "window"}))), "mirroring_not_running");
    fake.pid = Some(99);
    assert_eq!(code(handle(&fake, &json!({"op": "window"}))), "mirroring_no_window");
    let mut fake = Fake { screen: false, ..Fake::running() };
    let refused = handle(&fake, &json!({"op": "screenshot", "path": "/tmp/x.png"})).unwrap_err();
    assert_eq!(refused, Failure::Permission("Screen Recording".into()));
    assert_eq!(code(handle(&fake, &json!({"op": "window", "content": true}))), "permission");
    fake.accessibility = false;
    let refused = handle(&fake, &json!({"op": "perform", "steps": []})).unwrap_err();
    assert_eq!(refused, Failure::Permission("Accessibility".into()));
    assert_eq!(refused.to_json()["code"], "permission");
    assert_eq!(code(handle(&fake, &json!({"op": "zoom"}))), "bad_request");
    // A capture that fails is `failed`.
    let fake = Fake::running();
    let refused = handle(&fake, &json!({"op": "screenshot", "path": "/tmp/x.png"})).unwrap_err();
    assert_eq!(refused, Failure::Failed("no capture".into()));
}

#[test]
fn window_with_content_measures_the_phone_screen_in_window_points() {
    let fake = Fake {
        windows: vec![entry(4, 42, Rect { x: 0.0, y: 0.0, width: 60.0, height: 80.0 })],
        frame: Some(frame()),
        ..Fake::running()
    };
    let answer = handle(&fake, &json!({"op": "window", "content": true})).unwrap();
    // 6 px over 60 points: 0.1 px per point; the opaque box (2, 1, 2 x 2) px in points.
    assert_eq!(answer["content"], json!({"x": 20.0, "y": 10.0, "width": 20.0, "height": 20.0}));
    assert_eq!(fake.log(), vec!["capture 4"]);
}

#[test]
fn screenshot_writes_a_png_cropped_to_the_phone_screen() {
    let fake = Fake {
        windows: vec![entry(4, 42, Rect { x: 0.0, y: 0.0, width: 60.0, height: 80.0 })],
        frame: Some(frame()),
        ..Fake::running()
    };
    let dir = std::env::temp_dir().join(format!("cu-mirroring-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("shot.png");
    let answer = handle(
        &fake,
        &json!({"op": "screenshot", "path": path.display().to_string(), "crop": true}),
    )
    .unwrap();
    assert_eq!((answer["width"].as_u64(), answer["height"].as_u64()), (Some(2), Some(2)));
    assert_eq!(answer["scale"], json!(0.1));
    assert_eq!(answer["window"], 4);
    assert!(answer["ms"].is_u64());
    assert!(answer["content"].is_object());
    let bytes = std::fs::read(&path).unwrap();
    assert_eq!(bytes.get(..8), Some(&b"\x89PNG\r\n\x1a\n"[..]));
    // Uncropped: the whole window.
    let answer =
        handle(&fake, &json!({"op": "screenshot", "path": path.display().to_string()})).unwrap();
    assert_eq!((answer["width"].as_u64(), answer["height"].as_u64()), (Some(6), Some(4)));
    // Nothing left beside it.
    assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn perform_posts_each_step_to_the_window_and_presses_menus_through_accessibility() {
    let fake = Fake::running();
    let steps = json!([
        {"kind": "down", "x": 10, "y": 20},
        {"kind": "pause", "ms": 300},
        {"kind": "up", "x": 10, "y": 20},
        {"kind": "menu", "key": "1", "flags": FLAG_COMMAND},
        {"kind": "key", "code": 36, "flags": 0},
    ]);
    let answer = handle(&fake, &json!({"op": "perform", "steps": steps})).unwrap();
    assert_eq!(answer, json!({"posted": 5, "pid": 42}));
    assert_eq!(fake.log(), vec!["sleep 300", "menu 42 1 0"]);
    let posted = fake.posted.lock().unwrap().clone();
    let global = Point { x: 110.0, y: 220.0 };
    let local = Point { x: 10.0, y: 20.0 };
    assert_eq!(
        posted,
        vec![
            (42, 4, Event::Mouse { kind: MouseKind::Down, global, local, clicks: 1 }),
            (42, 4, Event::Mouse { kind: MouseKind::Up, global, local, clicks: 1 }),
            (42, 4, Event::Key { code: 36, down: true, flags: 0, text: vec![] }),
            (42, 4, Event::Key { code: 36, down: false, flags: 0, text: vec![] }),
        ]
    );
}

#[test]
fn launch_starts_iphone_mirroring_only_when_it_is_not_running() {
    let fake = Fake::running();
    assert_eq!(
        handle(&fake, &json!({"op": "launch"})).unwrap(),
        json!({"pid": 42, "launched": false})
    );
    assert!(fake.log().is_empty());
    let fake = Fake { pid: None, ..Fake::running() };
    assert_eq!(handle(&fake, &json!({"op": "launch"})).unwrap(), json!({"launched": true}));
    assert_eq!(fake.log(), vec!["launch"]);
    let fake = Fake { pid: None, launch_error: Some("exited 1".into()), ..Fake::running() };
    let refused = handle(&fake, &json!({"op": "launch"})).unwrap_err();
    assert_eq!(refused, Failure::Failed("could not start iPhone Mirroring: exited 1".into()));
}

#[test]
fn opaque_bounds_crop_and_unpremultiply() {
    let frame = frame();
    let opaque = frame_opaque_bounds(&frame).unwrap();
    assert_eq!(opaque, Rect { x: 2.0, y: 1.0, width: 2.0, height: 2.0 });
    let (width, height, rgba) = crop(&frame, &opaque).unwrap();
    assert_eq!((width, height), (2, 2));
    assert_eq!(rgba, [10, 20, 30, 255].repeat(4));
    assert_eq!(crop(&frame, &Rect { x: 5.0, y: 0.0, width: 2.0, height: 1.0 }), None);
    assert_eq!(frame_opaque_bounds(&RawFrame { rgba: vec![0; 96], ..frame.clone() }), None);
    let mut half = vec![50, 100, 0, 128, 7, 7, 7, 0];
    unpremultiply(&mut half);
    assert_eq!(half, vec![100, 199, 0, 128, 7, 7, 7, 0]);
}
