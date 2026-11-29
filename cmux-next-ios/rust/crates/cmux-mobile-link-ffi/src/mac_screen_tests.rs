use super::*;

const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

#[test]
fn the_offer_names_the_display_id_and_the_key() {
    let rd = MacScreenRd::new(false).unwrap();
    let offer = rd.offer(None, Some(17), Some(1920), Some(60));
    assert!(offer.starts_with("cmux.rd/1\r\na=fingerprint:cmux-rd-key "));
    assert!(offer.contains("\r\na=cmux-rd-display-id:17\r\n"));
    assert!(offer.contains("\r\na=cmux-rd-max-width:1920\r\n"));
    assert!(offer.ends_with("a=cmux-rd-max-fps:60\r\n"));
    assert!(!offer.contains("a=cmux-rd-display:"));
    let doc = Document::parse(&offer).unwrap();
    assert_eq!(doc.key, hex(&rd.key.public));
    assert_eq!(unhex32(&doc.key), Some(rd.key.public));
}

#[test]
fn answers_list_displays_with_their_ids() {
    let text = format!(
        "cmux.rd/1\r\na=fingerprint:cmux-rd-key {KEY}\r\na=cmux-rd-candidate:host 10.0.0.2:5000\r\n\
             a=cmux-rd-displays:2560x1440,1920x1080\r\na=cmux-rd-display-ids:1,17\r\na=cmux-rd-current:1\r\n"
    );
    let doc = Document::parse(&text).unwrap();
    assert_eq!(doc.candidates, vec!["host 10.0.0.2:5000"]);
    assert_eq!(
        doc.summary(),
        MacScreenAnswer {
            displays: vec![
                MacScreenDisplay { width: 2560, height: 1440, id: Some(1) },
                MacScreenDisplay { width: 1920, height: 1080, id: Some(17) },
            ],
            current: Some(1),
        }
    );
    // A host without ids (or with a list that does not match) names none.
    let old = text.replace("a=cmux-rd-display-ids:1,17\r\n", "");
    assert!(Document::parse(&old).unwrap().summary().displays.iter().all(|d| d.id.is_none()));
}

#[test]
fn webrtc_answers_and_bad_keys_are_refused() {
    assert!(Document::parse("v=0\r\na=fingerprint:sha-256 AB:CD\r\n").is_none());
    assert!(Document::parse("cmux.rd/1\r\na=fingerprint:cmux-rd-key 1234\r\n").is_none());
    assert!(unhex32("zz112233445566778899aabbccddeeff00112233445566778899aabbccddeeff").is_none());
}

#[test]
fn hello_and_start_are_rd_control_records() {
    let (hello, start) = opening(false, "k".into());
    match serde_json::from_slice::<Control>(&hello).unwrap() {
        Control::Hello { max_datagram, interactive, service, .. } => {
            assert_eq!(max_datagram, MAX_DATAGRAM);
            assert!(interactive);
            assert_eq!(service, "desktop");
        }
        other => panic!("not a hello: {other:?}"),
    }
    assert!(matches!(serde_json::from_slice::<Control>(&start).unwrap(),
        Control::Start { mode, .. } if mode == "view"));
    let (_, start) = opening(true, "k".into());
    assert!(matches!(serde_json::from_slice::<Control>(&start).unwrap(),
        Control::Start { mode, .. } if mode == "control"));
}

#[test]
fn touches_become_pointer_and_button_on_the_welcome_pixels() {
    let size = Some((1920, 1080));
    let touch = |kind: &str, x: f64, y: f64| {
        format!(r#"{{"e":"pointer","kind":"{kind}","x":{x},"y":{y},"buttons":1,"surface":0}}"#)
    };
    assert_eq!(
        rb_input_events(&touch("down", 0.5, 0.5), size),
        vec![InputEvent::Pointer { x: 960, y: 540 }, InputEvent::Button { button: 0, down: true }]
    );
    assert_eq!(rb_input_events(&touch("move", 1.5, -1.0), size), vec![InputEvent::Pointer { x: 1919, y: 0 }]);
    assert_eq!(
        rb_input_events(&touch("up", 0.0, 1.0), size),
        vec![InputEvent::Pointer { x: 0, y: 1079 }, InputEvent::Button { button: 0, down: false }]
    );
    // Before the welcome there is no picture to point at.
    assert!(rb_input_events(&touch("down", 0.5, 0.5), None).is_empty());
}

#[test]
fn keys_and_text_become_hid_keys_and_text() {
    let key = |code: &str, down: bool| {
        format!(r#"{{"e":"key","code":"{code}","key":"{code}","text":"","down":{down}}}"#)
    };
    assert_eq!(
        rb_input_events(&key("Enter", true), None),
        vec![InputEvent::Key { usage: 0x0007_0028, down: true }]
    );
    assert_eq!(
        rb_input_events(&key("Backspace", false), None),
        vec![InputEvent::Key { usage: 0x0007_002A, down: false }]
    );
    assert_eq!(
        rb_input_events(&key("KeyZ", true), None),
        vec![InputEvent::Key { usage: 0x0007_001D, down: true }]
    );
    assert_eq!(
        rb_input_events(&key("Digit0", true), None),
        vec![InputEvent::Key { usage: 0x0007_0027, down: true }]
    );
    assert_eq!(
        rb_input_events(r#"{"e":"ime_commit","text":"héllo","replacement":null}"#, None),
        vec![InputEvent::Text("héllo".into())]
    );
    assert_eq!(
        rb_input_events(r#"{"e":"wheel","dx":0,"dy":-2.5,"precise":true}"#, None),
        vec![InputEvent::Scroll { dx: 0, dy: -250, precise: true }]
    );
    assert!(rb_input_events(r#"{"e":"button","button":"home"}"#, None).is_empty());
    assert!(rb_input_events("not json", None).is_empty());
}

#[test]
fn a_view_session_sends_no_input() {
    let rd = MacScreenRd::new(false).unwrap();
    *rd.size.lock().unwrap() = Some((100, 100));
    rd.rb_input(r#"{"e":"pointer","kind":"down","x":0.5,"y":0.5}"#.into());
    rd.pointer(1, 1);
    let receiver = rd.receiver.lock().unwrap().take().unwrap();
    assert!(receiver.try_recv().is_err());

    let rd = MacScreenRd::new(true).unwrap();
    *rd.size.lock().unwrap() = Some((100, 100));
    rd.rb_input(r#"{"e":"pointer","kind":"down","x":0.5,"y":0.5}"#.into());
    let receiver = rd.receiver.lock().unwrap().take().unwrap();
    assert_eq!(receiver.try_iter().filter(|c| matches!(c, Command::Input(_))).count(), 2);
}

#[test]
fn ice_servers_become_stun_and_udp_turn() {
    let ice = vec![
        MacScreenIceServer {
            urls: vec![
                "stun:stun.example".into(),
                "turn:turn.example:3478?transport=udp".into(),
                "turn:turn.example:443?transport=tcp".into(),
            ],
            username: Some("u".into()),
            credential: Some("p".into()),
        },
        MacScreenIceServer { urls: vec!["stun:stun.example:3478".into()], username: None, credential: None },
    ];
    let (stun, turn) = servers(&ice);
    assert_eq!(stun, vec!["stun.example:3478"]);
    assert_eq!(
        turn,
        vec![Turn { addr: "turn.example:3478".into(), username: "u".into(), password: "p".into() }]
    );
}
