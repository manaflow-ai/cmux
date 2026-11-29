use super::*;

/// Per-chat Remote Control is gone: the app's old per-chat line parses to
/// nothing (it is ignored), and the exposure every filter reads is the
/// app-wide default, which blocks no chat.
#[test]
fn per_chat_exposure_lines_are_ignored_and_every_chat_is_reachable() {
    assert_eq!(
        Inbound::parse(
            r#"{"type":"session_exposure","session_id":"00000000-0000-7000-8000-000000000001","allowed":false}"#
        ),
        None
    );
    let state = SessionExposure::default();
    assert!(state.available && !state.configured && state.blocked.is_empty());
}

#[test]
fn parses_control_lines() {
    assert_eq!(
        Inbound::parse(r#"{"type":"token","token":"a.b.c"}"#),
        Some(Inbound::Token { token: "a.b.c".into() })
    );
    assert_eq!(
        Inbound::parse(r#"{"type":"acpmux","url":"ws://127.0.0.1:1/","token":"t"}"#),
        Some(Inbound::Acpmux { url: "ws://127.0.0.1:1/".into(), token: Some("t".into()) })
    );
    assert_eq!(
        Inbound::parse(
            r#"{"type":"devices","devices":[{"id":"p","identity_key":"04","approval_key":"04"}],"denied":[{"id":"q","identity_key":"04"}]}"#
        ),
        Some(Inbound::Devices(crate::pairing::DeviceTrust {
            devices: vec![crate::pairing::TrustedDevice {
                id: "p".into(),
                identity_key: "04".into(),
                approval_key: "04".into(),
                ..Default::default()
            }],
            denied: vec![crate::pairing::DeniedDevice { id: "q".into(), identity_key: "04".into() }],
        }))
    );
    assert_eq!(
        Inbound::parse(r#"{"type":"drop_phone","phone_device_id":"P"}"#),
        Some(Inbound::DropPhone { phone_device_id: "P".into() })
    );
    assert_eq!(
        Inbound::parse(r#"{"type":"browser","request":3,"addr":"127.0.0.1:5","secret":"s"}"#),
        Some(Inbound::Browser { request: 3, addr: "127.0.0.1:5".into(), secret: "s".into() })
    );
    assert_eq!(
        Inbound::parse(r#"{"type":"browser_gone","tab":"s4"}"#),
        Some(Inbound::BrowserGone { tab: "s4".into() })
    );
    assert_eq!(Inbound::parse(r#"{"type":"network_changed"}"#), Some(Inbound::NetworkChanged));
    assert_eq!(
        Inbound::parse(
            r#"{"type":"cloud_links","request":7,"links":[{"machine_id":"m","team_id":"t","name":"Cloud","socket":"/tmp/s","owner":true}]}"#
        ),
        Some(Inbound::CloudLinks {
            request: 7,
            paid: false,
            desktops: false,
            links: vec![CloudLink {
                machine_id: "m".into(),
                team_id: "t".into(),
                name: "Cloud".into(),
                socket: Some("/tmp/s".into()),
                owner: true,
                status: "unknown".into(),
                ran: false,
            }]
        })
    );
    assert_eq!(
        Inbound::parse(r#"{"type":"needs_you","items":[{"id":"fi_a","title":"Held","url":"https://x"}]}"#),
        Some(Inbound::NeedsYou {
            items: vec![crate::needs_you::Request {
                id: "fi_a".into(),
                title: "Held".into(),
                body: String::new(),
                kind: String::new(),
                source: String::new(),
                url: Some("https://x".into()),
                created_at_ms: 0,
            }]
        })
    );
    let appearance = Inbound::parse(
        r##"{"type":"appearance","theme":{"background":"#000000","foreground":"#ffffff","palette":["#000000","#111111","#222222","#333333","#444444","#555555","#666666","#777777"],"accent":"blue"},"wallpaper":{"path":"/tmp/w.jpg","tint_opacity":0.6}}"##,
    );
    let Some(Inbound::Appearance(appearance)) = appearance else { panic!("appearance did not parse") };
    assert_eq!(appearance.theme.accent, "blue");
    assert_eq!(appearance.wallpaper.map(|w| w.path), Some("/tmp/w.jpg".to_owned()));
    assert_eq!(
        Inbound::parse(
            r#"{"type":"tab_picture","surface":7,"part":"thumb","path":"/tmp/t.jpg","w":576,"h":360,"mime":"image/jpeg","captured_at_ms":5}"#
        ),
        Some(Inbound::TabPicture(crate::tab_snapshots::PictureFile {
            surface: 7,
            part: crate::tab_snapshots::Part::Thumb,
            path: "/tmp/t.jpg".into(),
            w: 576,
            h: 360,
            captured_at_ms: 5,
            tab: None,
        }))
    );
    assert_eq!(Inbound::parse(r#"{"type":"nope"}"#), None);
    assert_eq!(Inbound::parse("not json"), None);
}

#[test]
fn cloud_links_carry_paid_status_and_ran_and_asleep_machines_have_no_socket() {
    assert_eq!(
        Inbound::parse(
            r#"{"type":"cloud_links","request":8,"paid":true,"desktops":true,"links":[{"machine_id":"m","team_id":"t","name":"Dev box","socket":null,"owner":true,"status":"paused","ran":true}]}"#
        ),
        Some(Inbound::CloudLinks {
            request: 8,
            paid: true,
            desktops: true,
            links: vec![CloudLink {
                machine_id: "m".into(),
                team_id: "t".into(),
                name: "Dev box".into(),
                socket: None,
                owner: true,
                status: "paused".into(),
                ran: true,
            }]
        })
    );
    // An older app's line: no paid, status, ran, name, socket or owner.
    let Some(Inbound::CloudLinks { paid, desktops, links, .. }) =
        Inbound::parse(r#"{"type":"cloud_links","request":9,"links":[{"machine_id":"m","team_id":"t"}]}"#)
    else {
        panic!("a cloud_links line")
    };
    assert!(!paid);
    // An older app never turned Cloud desktops on.
    assert!(!desktops);
    assert_eq!((links[0].status.as_str(), links[0].ran, links[0].owner), ("unknown", false, false));
    assert_eq!(links[0].socket, None);
}

#[test]
fn phone_credentials_replace_the_set_and_never_print() {
    let Some(Inbound::PhoneCredentials { credentials }) =
        Inbound::parse(r#"{"type":"phone_credentials","credentials":{"AB-1":"tok"}}"#)
    else {
        panic!("a phone_credentials line")
    };
    assert!(!format!("{credentials:?}").contains("tok"));
    set_phone_credentials(credentials);
    assert_eq!(phone_credential("ab-1").as_deref(), Some("tok"));
    assert_eq!(phone_credential("AB-1").as_deref(), Some("tok"));
    set_phone_credentials(Default::default());
    assert_eq!(phone_credential("ab-1"), None, "a phone the app no longer lists has none");
}

#[test]
fn events_are_tagged_json() {
    let line = serde_json::to_string(&Event::PhoneUp {
        session_id: "s".into(),
        phone_device_id: "p".into(),
        transport: "wireguard".into(),
        path: "turn-tls".into(),
    })
    .unwrap();
    assert_eq!(
        line,
        r#"{"type":"phone_up","session_id":"s","phone_device_id":"p","transport":"wireguard","path":"turn-tls"}"#
    );
    assert_eq!(serde_json::to_string(&Event::NeedToken).unwrap(), r#"{"type":"need_token"}"#);
    let request = |registered_at_ms| Event::PairRequest {
        phone_device_id: "p".into(),
        name: "n".into(),
        identity_key: "04".into(),
        approval_key: "04".into(),
        registered_at_ms,
        bundle_id: None,
        kind: crate::peer::PeerKind::Phone,
    };
    assert_eq!(
        serde_json::to_string(&request(Some(1_791_961_929_681))).unwrap(),
        r#"{"type":"pair_request","phone_device_id":"p","name":"n","identity_key":"04","approval_key":"04","registered_at_ms":1791961929681}"#
    );
    assert!(!serde_json::to_string(&request(None)).unwrap().contains("registered_at_ms"));
    assert!(!serde_json::to_string(&request(None)).unwrap().contains("pair_token"));
    let tagged = Event::PairRequest {
        phone_device_id: "p".into(),
        name: "n".into(),
        identity_key: "04".into(),
        approval_key: "04".into(),
        registered_at_ms: None,
        bundle_id: Some("dev.cmux.mobile.my-tag".into()),
        kind: crate::peer::PeerKind::Phone,
    };
    assert_eq!(
        serde_json::to_string(&tagged).unwrap(),
        r#"{"type":"pair_request","phone_device_id":"p","name":"n","identity_key":"04","approval_key":"04","bundle_id":"dev.cmux.mobile.my-tag"}"#
    );
    assert!(!serde_json::to_string(&request(None)).unwrap().contains("bundle_id"));
    assert_eq!(serde_json::to_string(&Event::Removed).unwrap(), r#"{"type":"removed"}"#);
    assert_eq!(serde_json::to_string(&Event::DeviceNotOwned).unwrap(), r#"{"type":"device_not_owned"}"#);
    assert_eq!(
        serde_json::to_string(&Event::NeedBrowser {
            request: 1,
            tab: "s4".into(),
            url: "about:blank".into()
        })
        .unwrap(),
        r#"{"type":"need_browser","request":1,"tab":"s4","url":"about:blank"}"#
    );
    assert_eq!(
        serde_json::to_string(&Event::Waiting { reason: "x".into(), retry_in_seconds: 2 }).unwrap(),
        r#"{"type":"waiting","reason":"x","retry_in_seconds":2}"#
    );
}
