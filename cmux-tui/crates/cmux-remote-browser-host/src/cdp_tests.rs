use super::*;

/// The commands sent, in order: (id, session, method, params).
#[derive(Debug, Default)]
struct Sent(Vec<(u64, Option<String>, String, Value)>);

impl CdpSink for Sent {
    fn send(&mut self, session: Option<&str>, method: &str, params: Value) -> u64 {
        let id = self.0.len() as u64 + 1;
        self.0.push((id, session.map(str::to_string), method.to_string(), params));
        id
    }
}

impl Sent {
    fn last(&self, method: &str) -> &(u64, Option<String>, String, Value) {
        self.0.iter().rev().find(|c| c.2 == method).unwrap_or_else(|| panic!("no {method}"))
    }
    fn methods(&self) -> Vec<&str> {
        self.0.iter().map(|c| c.2.as_str()).collect()
    }
}

const SCREEN: ScreenSize = ScreenSize { css_width: 800, css_height: 600, scale: 2.0 };

/// A presentation with tab `browser` 1 open on session `S1`.
fn open() -> CdpPresentation<Sent> {
    let mut p = CdpPresentation::new(Sent::default());
    assert!(p.set_screen(SCREEN));
    assert!(p.open_tab(7, "https://example.com/", SCREEN));
    let (create, _, _, params) = p.sink().last("Target.createTarget").clone();
    assert_eq!(params["url"], "https://example.com/");
    assert!(p.on_message(&json!({"id": create, "result": {"targetId": "T1"}})).is_empty());
    let (attach, _, _, params) = p.sink().last("Target.attachToTarget").clone();
    assert_eq!(params, json!({"targetId": "T1", "flatten": true}));
    let events = p.on_message(&json!({"id": attach, "result": {"sessionId": "S1"}}));
    assert_eq!(events, vec![CdpEvent::TabCreated { request: 7, browser: 1 }]);
    p
}

#[test]
fn pipe_round_trip() {
    let bytes = encode_command(3, Some("S"), "Page.navigate", &json!({"url": "a"}));
    assert_eq!(bytes.last(), Some(&0));
    let mut d = PipeDeframer::default();
    // Split mid-message and two messages in one read.
    d.extend(&bytes[..5]);
    assert_eq!(d.next_message(), Ok(None));
    d.extend(&bytes[5..]);
    d.extend(b"{\"id\":4}\0");
    let first = d.next_message().unwrap().unwrap();
    assert_eq!(first["sessionId"], "S");
    assert_eq!(first["method"], "Page.navigate");
    assert_eq!(d.next_message().unwrap().unwrap()["id"], 4);
    assert_eq!(d.next_message(), Ok(None));
    d.extend(b"nope\0");
    assert_eq!(d.next_message(), Err(PipeError::NotJson));
}

#[test]
fn tab_opens_with_the_screen_and_page_events() {
    let p = open();
    let s = p.sink();
    let metrics = s.last("Emulation.setDeviceMetricsOverride");
    assert_eq!(metrics.1.as_deref(), Some("S1"));
    assert_eq!(metrics.3["width"], 800);
    assert_eq!(metrics.3["deviceScaleFactor"], 2.0);
    assert!(s.methods().contains(&"Page.enable"));
    assert!(s.methods().contains(&"Inspector.enable"));
}

#[test]
fn failed_create_reports_the_request() {
    let mut p = CdpPresentation::new(Sent::default());
    p.open_tab(2, "x", SCREEN);
    let events = p.on_message(&json!({"id": 1, "error": {"message": "bad url"}}));
    assert_eq!(events, vec![CdpEvent::TabFailed { request: 2, error: "bad url".into() }]);
}

#[test]
fn capture_starts_a_device_pixel_screencast_once() {
    let mut p = open();
    assert!(p.capture(1, true));
    assert!(p.capture(1, true));
    let starts = p.sink().methods().iter().filter(|m| **m == "Page.startScreencast").count();
    assert_eq!(starts, 1);
    let start = p.sink().last("Page.startScreencast");
    assert_eq!(start.3["maxWidth"], 1600.0);
    assert_eq!(start.3["format"], "jpeg");
    // A new screen restarts it at the new size.
    p.set_screen(ScreenSize { css_width: 400, css_height: 300, scale: 1.0 });
    assert_eq!(p.sink().last("Page.startScreencast").3["maxWidth"], 400.0);
    assert!(p.capture(1, false));
    assert_eq!(p.sink().0.last().unwrap().2, "Page.stopScreencast");
    assert!(!p.capture(9, true), "no such tab");
}

#[test]
fn screencast_frame_decodes_and_acks() {
    use base64::Engine as _;
    let mut p = open();
    let data = base64::engine::general_purpose::STANDARD.encode(b"\xff\xd8jpeg");
    let events = p.on_message(&json!({"method": "Page.screencastFrame", "sessionId": "S1",
        "params": {"data": data, "sessionId": 42,
            "metadata": {"deviceWidth": 800, "deviceHeight": 600}}}));
    assert_eq!(
        events,
        vec![CdpEvent::Frame {
            browser: 1,
            jpeg: b"\xff\xd8jpeg".to_vec(),
            ack: 42,
            width: 1600,
            height: 1200
        }]
    );
    p.ack_frame(1, 42);
    let ack = p.sink().last("Page.screencastFrameAck");
    assert_eq!((ack.1.as_deref(), &ack.3), (Some("S1"), &json!({"sessionId": 42})));
    // Bad base64 is acked at once so the screencast does not stall.
    let before = p.sink().0.len();
    let events = p.on_message(&json!({"method": "Page.screencastFrame", "sessionId": "S1",
        "params": {"data": "!!", "sessionId": 43}}));
    assert!(events.is_empty());
    assert_eq!(p.sink().0.len(), before + 1);
    assert_eq!(p.sink().last("Page.screencastFrameAck").3["sessionId"], 43);
}

#[test]
fn page_facts() {
    let mut p = open();
    let url = |p: &mut CdpPresentation<Sent>, m: Value| p.on_message(&m);
    assert_eq!(
        url(
            &mut p,
            json!({"method": "Page.frameNavigated", "sessionId": "S1",
            "params": {"frame": {"id": "F", "url": "https://a.test/"}}})
        ),
        vec![CdpEvent::Page { browser: 1, change: PageChange::Url("https://a.test/".into()) }]
    );
    // Subframes are not the page's URL.
    assert!(
        url(
            &mut p,
            json!({"method": "Page.frameNavigated", "sessionId": "S1",
            "params": {"frame": {"id": "G", "parentId": "F", "url": "https://ad.test/"}}})
        )
        .is_empty()
    );
    assert_eq!(
        url(
            &mut p,
            json!({"method": "Target.targetInfoChanged",
            "params": {"targetInfo": {"targetId": "T1", "title": "A page"}}})
        ),
        vec![CdpEvent::Page { browser: 1, change: PageChange::Title("A page".into()) }]
    );
    // Loading starts as true at attach: stopping reports it, then the
    // history says whether back works.
    let stopped = url(
        &mut p,
        json!({"method": "Page.frameStoppedLoading", "sessionId": "S1",
        "params": {"frameId": "F"}}),
    );
    assert_eq!(
        stopped,
        vec![CdpEvent::Page {
            browser: 1,
            change: PageChange::Loading {
                loading: false,
                can_go_back: false,
                can_go_forward: false
            }
        }]
    );
    let (history, ..) = p.sink().last("Page.getNavigationHistory").clone();
    let events = p.on_message(&json!({"id": history,
        "result": {"currentIndex": 1, "entries": [{"id": 10}, {"id": 11}]}}));
    assert_eq!(
        events,
        vec![CdpEvent::Page {
            browser: 1,
            change: PageChange::Loading {
                loading: false,
                can_go_back: true,
                can_go_forward: false
            }
        }]
    );
    assert_eq!(
        url(
            &mut p,
            json!({"method": "Inspector.targetCrashed", "sessionId": "S1",
            "params": {}})
        ),
        vec![CdpEvent::Crashed { browser: 1 }]
    );
    assert_eq!(
        url(
            &mut p,
            json!({"method": "Target.detachedFromTarget",
            "params": {"sessionId": "S1"}})
        ),
        vec![CdpEvent::Closed { browser: 1 }]
    );
    assert!(!p.load_url(1, "https://b.test/"), "the tab is gone");
}

#[test]
fn dialogs_open_and_answer() {
    let mut p = open();
    let events = p.on_message(&json!({"method": "Page.javascriptDialogOpening",
        "sessionId": "S1", "params": {"url": "https://a.test/x?y", "message": "name?",
        "type": "prompt", "defaultPrompt": "bob"}}));
    assert_eq!(
        events,
        vec![CdpEvent::Dialog {
            browser: 1,
            dialog: Dialog {
                kind: DialogKind::Prompt,
                origin: "https://a.test".into(),
                message: "name?".into(),
                default_text: Some("bob".into()),
                is_reload: false,
            }
        }]
    );
    assert!(p.dialog_result(1, true, Some("alice")));
    let answer = p.sink().last("Page.handleJavaScriptDialog");
    assert_eq!(answer.3, json!({"accept": true, "promptText": "alice"}));
    assert_eq!(
        p.on_message(&json!({"method": "Page.javascriptDialogClosed", "sessionId": "S1",
            "params": {"result": true}})),
        vec![CdpEvent::DialogClosed { browser: 1 }]
    );
}

#[test]
fn history_goes_to_the_neighbouring_entry() {
    let mut p = open();
    assert!(p.history(1, HistoryOp::Back));
    let (id, ..) = p.sink().last("Page.getNavigationHistory").clone();
    p.on_message(&json!({"id": id,
        "result": {"currentIndex": 2, "entries": [{"id": 5}, {"id": 6}, {"id": 7}]}}));
    assert_eq!(p.sink().last("Page.navigateToHistoryEntry").3, json!({"entryId": 6}));
    // Forward from the last entry goes nowhere.
    let before = p.sink().0.len();
    p.history(1, HistoryOp::Forward);
    let (id, ..) = p.sink().last("Page.getNavigationHistory").clone();
    p.on_message(&json!({"id": id,
        "result": {"currentIndex": 2, "entries": [{"id": 5}, {"id": 6}, {"id": 7}]}}));
    assert_eq!(p.sink().0.len(), before + 1);
    p.history(1, HistoryOp::ReloadNoCache);
    assert_eq!(p.sink().last("Page.reload").3, json!({"ignoreCache": true}));
    p.history(1, HistoryOp::Stop);
    assert_eq!(p.sink().0.last().unwrap().2, "Page.stopLoading");
}

#[test]
fn keys_map_to_devtools_key_events() {
    let key = |down: bool, code: &str, key: &str, text: &str, modifiers: i32| RpCall::SendKey {
        down,
        code: code.into(),
        key: key.into(),
        text: text.into(),
        unmodified_text: text.into(),
        modifiers,
        commands: Vec::new(),
    };
    let mut buttons = 0;
    let a = input_commands(&key(true, "KeyA", "A", "A", rp_mod::SHIFT), &mut buttons);
    assert_eq!(a[0].0, "Input.dispatchKeyEvent");
    assert_eq!(a[0].1["type"], "keyDown");
    assert_eq!(a[0].1["text"], "A");
    assert_eq!(a[0].1["windowsVirtualKeyCode"], 65);
    assert_eq!(a[0].1["modifiers"], 8);
    let enter = input_commands(&key(true, "Enter", "Enter", "", 0), &mut buttons);
    assert_eq!(enter[0].1["type"], "rawKeyDown");
    assert_eq!(enter[0].1["windowsVirtualKeyCode"], 13);
    assert!(enter[0].1.get("text").is_none());
    let up = input_commands(&key(false, "KeyA", "a", "a", 0), &mut buttons);
    assert_eq!(up[0].1["type"], "keyUp");
    assert!(up[0].1.get("text").is_none());
    let repeat = input_commands(
        &key(true, "ArrowLeft", "ArrowLeft", "", rp_mod::REPEAT | rp_mod::COMMAND),
        &mut buttons,
    );
    assert_eq!(repeat[0].1["autoRepeat"], true);
    assert_eq!(repeat[0].1["modifiers"], 4);
    assert_eq!(repeat[0].1["windowsVirtualKeyCode"], 0x25);
    let mut copy = key(true, "KeyC", "c", "c", rp_mod::COMMAND);
    if let RpCall::SendKey { commands, .. } = &mut copy {
        commands.push(("copy".into(), String::new()));
    }
    assert_eq!(input_commands(&copy, &mut buttons)[0].1["commands"], json!(["copy"]));
}

#[test]
fn modifier_bits() {
    assert_eq!(cdp_modifiers(rp_mod::OPTION), 1);
    assert_eq!(cdp_modifiers(rp_mod::CONTROL), 2);
    assert_eq!(cdp_modifiers(rp_mod::COMMAND), 4);
    assert_eq!(cdp_modifiers(rp_mod::SHIFT), 8);
    assert_eq!(cdp_modifiers(rp_mod::CAPS_LOCK | rp_mod::REPEAT), 0);
    assert_eq!(windows_key_code("F12"), Some(123));
    assert_eq!(windows_key_code("Digit7"), Some(55));
    assert_eq!(windows_key_code("Numpad3"), Some(0x63));
    assert_eq!(windows_key_code("Fn"), None);
}

#[test]
fn mouse_drag_keeps_the_held_button() {
    let mouse = |kind, button| RpCall::PageMouse {
        kind,
        x: 10.0,
        y: 20.0,
        button,
        click_count: 1,
        modifiers: 0,
    };
    let mut buttons = 0;
    let down = input_commands(&mouse(1, 0), &mut buttons);
    assert_eq!(down[0].1["type"], "mousePressed");
    assert_eq!(down[0].1["button"], "left");
    assert_eq!(down[0].1["buttons"], 1);
    let drag = input_commands(&mouse(0, 0), &mut buttons);
    assert_eq!(drag[0].1["type"], "mouseMoved");
    assert_eq!(drag[0].1["button"], "left");
    let up = input_commands(&mouse(2, 0), &mut buttons);
    assert_eq!(up[0].1["type"], "mouseReleased");
    assert_eq!(up[0].1["buttons"], 0);
    let hover = input_commands(&mouse(0, 0), &mut buttons);
    assert_eq!(hover[0].1["button"], "none");
    let right = input_commands(&mouse(1, 2), &mut buttons);
    assert_eq!((right[0].1["button"].clone(), buttons), (json!("right"), 2));
}

#[test]
fn wheel_flips_appkit_deltas_and_scales_lines() {
    let wheel = |dy, precise| RpCall::SendWheel {
        x: 1.0,
        y: 2.0,
        dx: 0.0,
        dy,
        precise,
        phase: 0,
        momentum_phase: 0,
        modifiers: 0,
    };
    let mut buttons = 0;
    let trackpad = input_commands(&wheel(-12.5, true), &mut buttons);
    assert_eq!(trackpad[0].1["type"], "mouseWheel");
    assert_eq!(trackpad[0].1["deltaY"], 12.5);
    let line = input_commands(&wheel(1.0, false), &mut buttons);
    assert_eq!(line[0].1["deltaY"], -40.0);
}

#[test]
fn ime_and_unsupported_input() {
    let mut p = open();
    let composing = RpCall::ImeSetComposition {
        text: "にほ".into(),
        underlines: Vec::new(),
        selection_start: 2,
        selection_end: 2,
        replacement: None,
    };
    assert!(p.input(1, &composing));
    assert_eq!(p.sink().last("Input.imeSetComposition").3["text"], "にほ");
    assert!(p.input(1, &RpCall::ImeCommit { text: "日本".into(), replacement: None }));
    assert_eq!(p.sink().last("Input.insertText").3, json!({"text": "日本"}));
    assert!(p.input(1, &RpCall::ImeFinish { keep_selection: true }));
    let pinch = RpCall::SendPinch { phase: 2, scale: 1.1, x: 0.0, y: 0.0 };
    assert!(!p.input(1, &pinch));
    assert!(!p.input(2, &RpCall::ImeCancel), "no such tab");
}

#[test]
fn find_escapes_the_query() {
    let mut p = open();
    assert!(p.find(1, "a\"b", false, true, false));
    let find = p.sink().last("Runtime.evaluate");
    assert_eq!(find.3["expression"], "window.find(\"a\\\"b\", true, true, true)");
}

#[test]
fn close_closes_the_target() {
    let mut p = open();
    p.close_tab(1);
    assert_eq!(p.sink().last("Target.closeTarget").3, json!({"targetId": "T1"}));
    assert!(!p.capture(1, true));
}

#[test]
fn origins() {
    assert_eq!(origin("https://a.test:8443/x?y#z"), "https://a.test:8443");
    assert_eq!(origin("https://a.test"), "https://a.test");
    assert_eq!(origin("data:text/html,hi"), "data:text/html,hi");
}
