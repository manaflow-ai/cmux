use super::*;

fn control(value: Value) -> Vec<u8> {
    serde_json::to_vec(&value).unwrap()
}

#[test]
fn a_surface_viewer_sends_no_navigation_or_page_messages() {
    let rb =
        |t: &str| control(json!({"t": "service", "service": "rb/1", "body": {"t": t, "url": "https://x/"}}));
    for t in VIEWER_MESSAGES {
        assert_eq!(filter_frame(STREAM_CONTROL, &rb(t)), FrameVerdict::Forward, "{t}");
    }
    for t in ["rb.navigate", "rb.history", "rb.menu.result", "rb.dialog.result", "rb.find", "rb.page"] {
        assert!(matches!(filter_frame(STREAM_CONTROL, &rb(t)), FrameVerdict::Drop(_)), "{t}");
    }
    assert!(matches!(filter_frame(STREAM_CONTROL, &control(json!({"t": "hello"}))), FrameVerdict::Drop(_)));
    assert_eq!(filter_frame(STREAM_CONTROL, &control(json!({"t": "stop"}))), FrameVerdict::Forward);
    assert_eq!(filter_frame(STREAM_DATAGRAM, b"x"), FrameVerdict::Forward);
    assert!(matches!(filter_frame(3, b"x"), FrameVerdict::Drop(_)));
}

#[test]
fn tab_keys_name_daemon_surfaces() {
    assert_eq!(surface_of("s12"), Some(12));
    for bad in ["", "s", "12", "s-1", "s1a", "S12", "s99999999999999999999"] {
        assert_eq!(surface_of(bad), None, "{bad}");
    }
}

#[test]
fn cloud_desktop_keys_name_a_machine_and_its_team() {
    assert_eq!(cloud_desktop_of("c~m1~t1"), Some(("m1", "t1")));
    assert_eq!(cloud_desktop_of("c~vm.a-b_c~team.9"), Some(("vm.a-b_c", "team.9")));
    let malformed = ["", "c", "c~", "c~m1", "c~m1~", "c~~t1", "c~m1~t1~x", "c.m1.t1", "C~m1~t1", "s12"];
    let bad_ids = ["c~m 1~t1", "c~m1~t/1", "c~ m1~t1"];
    for bad in malformed.into_iter().chain(bad_ids) {
        assert_eq!(cloud_desktop_of(bad), None, "{bad}");
    }
    assert_eq!(cloud_desktop_of(&format!("c~{}~t", "m".repeat(161))), None);
    // A Cloud key is never a simulator surface, and the reverse.
    assert_eq!(surface_of("c~m1~t1"), None);
}

#[test]
fn mac_display_keys_name_one_display_once() {
    assert_eq!(mac_display_of("d~0"), Some(0));
    assert_eq!(mac_display_of("d~69734272"), Some(69_734_272));
    assert_eq!(mac_display_of("d~4294967295"), Some(u32::MAX));
    for bad in
        ["", "d", "d~", "d~01", "d~-1", "d~+1", "d~ 1", "d~1 ", "d~4294967296", "D~1", "d1", "s1", "c~m~t"]
    {
        assert_eq!(mac_display_of(bad), None, "{bad}");
    }
    assert_eq!(surface_of("d~1"), None);
    assert_eq!(cloud_desktop_of("d~1"), None);
    assert!(view_only("d~0") && view_only("c~m~t") && !view_only("s12"));
}

#[test]
fn a_cloud_desktop_streams_only_the_owners_one_running_machine() {
    let link = |owner: bool, status: &str| CloudLink {
        machine_id: "m".into(),
        team_id: "t".into(),
        name: "Dev box".into(),
        socket: None,
        owner,
        status: status.into(),
        ran: true,
    };
    assert!(cloud_desktop_access(vec![link(true, "running")], "m", "t").is_ok());
    let code = |links, machine, team| cloud_desktop_access(links, machine, team).unwrap_err().code;
    // Not owned, ambiguous, or not listed: forbidden, whatever its state.
    assert_eq!(code(vec![link(false, "running")], "m", "t"), "forbidden");
    assert_eq!(code(vec![link(true, "running"), link(true, "running")], "m", "t"), "forbidden");
    assert_eq!(code(vec![link(true, "running")], "m", "other"), "forbidden");
    assert_eq!(code(vec![], "m", "t"), "forbidden");
    assert_eq!(code(vec![link(false, "paused")], "m", "t"), "forbidden");
    // Owned but not running: asleep.
    for status in ["paused", "pausing", "starting", "provisioning", "failed", "unknown"] {
        assert_eq!(code(vec![link(true, status)], "m", "t"), "asleep", "{status}");
    }
}

#[test]
fn a_view_only_source_gets_no_phone_input() {
    let service =
        |event: Value| InputEvent::Service { must_deliver: true, bytes: serde_json::to_vec(&event).unwrap() };
    let input = || Output {
        inject: vec![
            service(json!({"e": "pointer", "kind": "down", "x": 0.5, "y": 0.5})),
            service(json!({"e": "ime_commit", "text": "rm -rf ~"})),
            service(json!({"e": "key", "code": "Enter", "down": true})),
            service(json!({"e": "button", "button": "home"})),
        ],
        release_all: true,
        ..Output::default()
    };
    let mut view_only = Flow { view_only: true, ..Flow::default() };
    let mut to_app = Vec::new();
    view_only.take(input(), &mut Vec::new(), &mut to_app);
    assert!(to_app.is_empty(), "no input line reaches a Cloud desktop");
    assert!(!view_only.touching && view_only.held_keys.is_empty());
    // The same input reaches a simulator.
    let mut simulator = Flow::default();
    simulator.take(input(), &mut Vec::new(), &mut to_app);
    let mut lines = SourceDeframer::default();
    lines.extend(&to_app);
    let mut kinds = Vec::new();
    while let Ok(Some(SourceFrame::Json(line))) = lines.next_frame() {
        kinds.push(line["t"].as_str().unwrap().to_owned());
    }
    assert_eq!(kinds[..4], ["touch", "text", "key", "button"]);
}

#[test]
fn only_phone_page_tabs_stream() {
    let reply = json!({"ok": true, "data": {"workspaces": [{"screens": [{"panes": [{"tabs": [
        {"surface": 9, "kind": "browser", "url": "https://x/"},
        {"surface": 12, "kind": "conversation", "conversation": {"page": "phone", "route": "sim:A"}},
        {"surface": 13, "kind": "conversation", "conversation": {"page": "settings"}},
    ]}]}]}]}});
    assert!(phone_tab_in(&reply, 12));
    assert!(!phone_tab_in(&reply, 9));
    assert!(!phone_tab_in(&reply, 13));
    assert!(!phone_tab_in(&reply, 14));
    assert!(!phone_tab_in(&json!({"ok": false}), 12));
}

#[test]
fn phone_input_becomes_touches_text_keys_and_buttons_only() {
    let mut touching = false;
    let pointer = |kind: &str, x: f64, y: f64| json!({"e": "pointer", "kind": kind, "x": x, "y": y});
    // A hover move before any touch is nothing.
    assert_eq!(input_line(&pointer("move", 0.5, 0.5), &mut touching), None);
    assert_eq!(
        input_line(&pointer("down", 0.25, 0.75), &mut touching),
        Some(json!({"t": "touch", "phase": "began", "x": 0.25, "y": 0.75}))
    );
    // Points outside the screen are clamped to its edge.
    assert_eq!(
        input_line(&pointer("move", 1.5, -2.0), &mut touching),
        Some(json!({"t": "touch", "phase": "moved", "x": 1.0, "y": 0.0}))
    );
    assert_eq!(input_line(&pointer("up", 0.3, 0.3), &mut touching).unwrap()["phase"], "ended");
    assert!(!touching);
    assert_eq!(
        input_line(&json!({"e": "ime_commit", "text": "héllo"}), &mut touching),
        Some(json!({"t": "text", "text": "héllo"}))
    );
    assert_eq!(input_line(&json!({"e": "ime_commit", "text": "a\u{1b}b"}), &mut touching), None);
    assert_eq!(
        input_line(&json!({"e": "key", "code": "Backspace", "down": true}), &mut touching),
        Some(json!({"t": "key", "key": "Backspace", "down": true}))
    );
    assert_eq!(input_line(&json!({"e": "key", "code": "MetaLeft", "down": true}), &mut touching), None);
    assert_eq!(
        input_line(&json!({"e": "button", "button": "home"}), &mut touching),
        Some(json!({"t": "button", "button": "home"}))
    );
    assert_eq!(input_line(&json!({"e": "button", "button": "siri"}), &mut touching), None);
    assert_eq!(input_line(&json!({"e": "wheel", "x": 0.1, "y": 0.1}), &mut touching), None);
}

#[test]
fn a_viewer_that_goes_releases_its_finger_and_keys_and_a_halving_halves_what_was_sent() {
    let mut flow = Flow {
        touching: true,
        last_touch: (0.2, 0.7),
        held_keys: vec!["Backspace".into()],
        ..Flow::default()
    };
    assert_eq!(
        flow.release(),
        vec![
            json!({"t": "key", "key": "Backspace", "down": false}),
            json!({"t": "touch", "phase": "ended", "x": 0.2, "y": 0.7}),
        ]
    );
    assert!(flow.release().is_empty());
    flow.sent_kbps = 4000;
    let output = Output { halve_bitrate: true, ..Output::default() };
    flow.take(output, &mut Vec::new(), &mut Vec::new());
    assert_eq!(flow.kbps(4000, surface_clock_us()), 2000);
    // Answers owed to timed-out encodes are dropped, in order.
    flow.late = 1;
    assert!(flow.late_answer());
    assert!(!flow.late_answer());
}

#[test]
fn source_frames_round_trip() {
    let mut deframer = SourceDeframer::default();
    let au = SourceFrame::AccessUnit { idr: true, capture_us: 42, annex_b: vec![0, 0, 0, 1, 0x65, 1, 2] };
    let json = SourceFrame::Json(json!({"t": "size", "width": 10, "height": 20}));
    let mut bytes = au.encode();
    bytes.extend(json.encode());
    deframer.extend(&bytes[..3]);
    assert_eq!(deframer.next_frame(), Ok(None));
    deframer.extend(&bytes[3..]);
    assert_eq!(deframer.next_frame(), Ok(Some(au)));
    assert_eq!(deframer.next_frame(), Ok(Some(json)));
    assert_eq!(deframer.next_frame(), Ok(None));
    let mut huge = SourceDeframer::default();
    huge.extend(&[2, 0xff, 0xff, 0xff, 0xff]);
    assert!(huge.next_frame().is_err());
}
