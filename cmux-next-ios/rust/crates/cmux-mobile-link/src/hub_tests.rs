use super::*;

#[test]
fn hub_url_shapes() {
    let session = uuid::Uuid::from_u128(0x5e55_104e_0000_4000_8000_0000_0000_0001);
    let device = "00112233-4455-6677-8899-aabbccddeeff";
    assert_eq!(
        hub_url("https://api.example.dev/", &session, device, HubSide::Viewer).unwrap(),
        "wss://api.example.dev/v1/hub/5e55104e-0000-4000-8000-000000000001?deviceId=00112233-4455-6677-8899-aabbccddeeff&role=viewer"
    );
    assert!(
        hub_url("http://h", &session, device, HubSide::Source(HubRole::Vm)).unwrap().ends_with("role=vm")
    );
    assert!(hub_url("ftp://h", &session, device, HubSide::Viewer).is_err());
    assert!(hub_url("http://h", &session, "not-a-uuid", HubSide::Viewer).is_err());
}

#[test]
fn the_hub_is_tried_only_with_two_sources() {
    assert!(hub_wanted(true, true));
    assert!(!hub_wanted(true, false));
    assert!(!hub_wanted(false, true));
}

#[test]
fn notices_parse() {
    assert_eq!(
        notice(r#"{"type":"source","role":"mac","online":false}"#),
        Some(HubNotice::Source { role: HubRole::Mac, online: false })
    );
    assert_eq!(
        notice(r#"{"type":"error","code":"bad_frame:kind"}"#),
        Some(HubNotice::Fallback(HubFallback::KindRefused))
    );
    assert_eq!(
        notice(r#"{"type":"error","code":"bad_hub:role"}"#),
        Some(HubNotice::Error("bad_hub:role".into()))
    );
    assert_eq!(notice(r#"{"type":"joined","hub":1}"#), None);
}
