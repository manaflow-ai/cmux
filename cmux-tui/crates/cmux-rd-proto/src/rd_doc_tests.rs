use super::*;
use serde_json::json;

const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

#[test]
fn documents_round_trip_like_the_mac() {
    let doc = RdDocument {
        key: KEY.into(),
        candidates: vec!["host 10.0.0.2:5000".into()],
        display: Some(1),
        max_width: Some(1920),
        max_fps: Some(60),
        max_kbps: Some(5_000),
        cursor: Some(false),
        encode_profile: Some("ultra".into()),
        displays: vec![(2560, 1440)],
        current_display: Some(0),
        display_id: Some(17),
        display_ids: vec![1, 17],
        window: Some(4242),
        windows: vec![DocWindow {
            id: 4242,
            width: 1280,
            height: 800,
            title: "Doom (Freedoom)".into(),
        }],
    };
    assert!(doc.text().contains("\r\na=cmux-rd-encode-profile:ultra\r\n"));
    let text = doc.text();
    assert!(text.contains("a=cmux-rd-display-id:17\r\n"));
    assert!(text.contains("a=cmux-rd-display-ids:1,17\r\n"));
    assert!(text.contains("a=cmux-rd-max-kbps:5000\r\n"));
    assert!(text.contains("a=cmux-rd-cursor:0\r\n"));
    assert!(text.starts_with("cmux.rd/1\r\na=fingerprint:cmux-rd-key 0011"));
    assert_eq!(RdDocument::parse(&text), Some(doc));
    assert_eq!(fingerprint_of(&text).as_deref(), Some(format!("cmux-rd-key {KEY}").as_str()));
}

#[test]
fn customize_wishes_round_trip_and_unset_ones_stay_out() {
    let shown = RdDocument { key: KEY.into(), cursor: Some(true), ..RdDocument::default() };
    assert!(shown.text().contains("a=cmux-rd-cursor:1\r\n"));
    assert_eq!(RdDocument::parse(&shown.text()), Some(shown));
    // Today's offer: no bitrate cap and no cursor line, so an older host reads the same.
    let plain = RdDocument { key: KEY.into(), ..RdDocument::default() }.text();
    assert!(!plain.contains("max-kbps") && !plain.contains("cmux-rd-cursor"));
    // A value this side does not know is no wish, not a wrong one.
    let odd = format!("{plain}a=cmux-rd-cursor:yes\r\na=cmux-rd-max-kbps:-3\r\n");
    let parsed = RdDocument::parse(&odd).unwrap();
    assert_eq!((parsed.cursor, parsed.max_kbps), (None, None));
}

#[test]
fn a_window_pick_and_the_window_list_round_trip_and_an_older_offer_has_neither() {
    let titles = ["TextEdit — Untitled", "100% done\r\nnext line", "", "a  b %41"];
    let windows: Vec<DocWindow> = titles
        .iter()
        .enumerate()
        .map(|(i, t)| DocWindow { id: 10 + i as u32, width: 640, height: 400, title: (*t).into() })
        .collect();
    let doc = RdDocument {
        key: KEY.into(),
        window: Some(11),
        windows: windows.clone(),
        ..RdDocument::default()
    };
    let text = doc.text();
    assert!(text.contains("a=cmux-rd-window:11\r\n"));
    assert!(text.contains("a=cmux-rd-window-offer:11 640x400 100%25 done%0D%0Anext line\r\n"));
    // Every title stays one line, whatever it holds.
    assert_eq!(text.matches("a=cmux-rd-window-offer:").count(), windows.len());
    assert_eq!(RdDocument::parse(&text), Some(doc));
    // Today's offer (the display): no window lines, so an older host reads the same.
    let plain = RdDocument { key: KEY.into(), ..RdDocument::default() }.text();
    assert!(!plain.contains("cmux-rd-window"));
    // Window 0 is no window; a malformed list entry is skipped, not the document.
    let odd = format!(
        "{plain}a=cmux-rd-window:0\r\na=cmux-rd-window-offer:x 1x1 t\r\na=cmux-rd-window-offer:7 2x3 %ZZ\r\n"
    );
    let parsed = RdDocument::parse(&odd).unwrap();
    assert_eq!((parsed.window, parsed.windows.len()), (None, 0));
}

#[test]
fn webrtc_offers_and_bad_keys_are_not_documents() {
    assert!(RdDocument::parse("v=0\r\na=fingerprint:sha-256 AB:CD\r\n").is_none());
    assert!(RdDocument::parse("cmux.rd/1\r\na=fingerprint:cmux-rd-key 1234\r\n").is_none());
    assert!(RdDocument::parse("cmux.rd/1\r\n").is_none());
}

#[test]
fn ice_servers_keep_udp_relays_first_then_tcp_and_tls() {
    let ice = json!([
        {"urls": ["turns:turn.example:443?transport=tcp", "stun:stun.example",
                  "turn:turn.example:443?transport=tcp", "turn:turn.example:3478?transport=udp",
                  "turns:tls.example"],
         "username": "u", "credential": "p"},
        {"urls": "stun:stun.example:3478"},
        {"urls": "turn:nocreds.example"}
    ]);
    let (stun, turn) = servers(&ice);
    assert_eq!(stun, vec!["stun.example:3478"]);
    let relay = |addr: &str, transport| Turn {
        addr: addr.into(),
        username: "u".into(),
        password: "p".into(),
        transport,
    };
    assert_eq!(
        turn,
        vec![
            relay("turn.example:3478", TurnTransport::Udp),
            relay("turn.example:443", TurnTransport::Tcp),
            relay("turn.example:443", TurnTransport::Tls),
            relay("tls.example:5349", TurnTransport::Tls),
        ]
    );
    assert_eq!(udp_only(&turn), vec![relay("turn.example:3478", TurnTransport::Udp)]);
    // A UDP relay serializes exactly as before; the others name their transport.
    assert_eq!(
        serde_json::to_value(&turn[0]).unwrap(),
        json!({"addr": "turn.example:3478", "username": "u", "password": "p"})
    );
    assert_eq!(serde_json::to_value(&turn[2]).unwrap()["transport"], "tls");
}
