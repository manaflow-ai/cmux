use super::{Device, Hub, Renewal, Sent, Shared, fake_hub_with, link};
use serde_json::{Value, json};
use std::io::Write;
use std::sync::Arc;

pub(super) fn answer_put(out: &mut impl Write, body: Vec<u8>, sent: &Sent) {
    let mut sent = sent.lock().unwrap();
    let first = sent.is_empty();
    sent.push(String::from_utf8(body).unwrap());
    if first {
        let text = r#"{"error":{"code":"unavailable","message":"try again"}}"#;
        write!(
            out,
            "HTTP/1.1 503 Service Unavailable\r\nContent-Length: {}\r\n\r\n{text}",
            text.len()
        )
        .unwrap();
    } else {
        out.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}").unwrap();
    }
}

#[test]
fn screen_share_readiness_retries_failed_put_and_sends_changed_grants() {
    let home = tempfile::tempdir().unwrap();
    let viewer = Arc::new(Device::generate("Studio").unwrap());
    let (origin, _, received) = fake_hub_with(viewer, false);
    let hub = Hub::with_renewal(
        &origin,
        Device::generate("Mac").unwrap(),
        None,
        Renewal::Machine { credential: "test".into() },
    )
    .unwrap();
    let shared = Shared::new(home.path().to_path_buf(), hub);
    let mut sent = None;
    link::send_screen_share(&shared, &mut sent);
    assert!(received.lock().unwrap().is_empty());

    let mut report = json!({"schema": "cmux.screen-share.status/1", "state": "needs_grant",
        "missing": ["screen_recording"], "session": "this_user", "checkedAtMs": 10});
    shared.set_screen_share(report.clone());
    link::send_screen_share(&shared, &mut sent);
    assert_eq!(shared.link().screen_share_sent, Some(false));
    assert!(sent.is_none());
    link::send_screen_share(&shared, &mut sent);
    assert_eq!(shared.link().screen_share_sent, Some(true));
    assert_eq!(sent.as_ref(), Some(&report));

    report["checkedAtMs"] = json!(11);
    shared.set_screen_share(report.clone());
    link::send_screen_share(&shared, &mut sent);
    assert_eq!(shared.status_json()["screenShare"], report);
    assert_eq!(received.lock().unwrap().len(), 2);

    report["missing"] = json!([]);
    report["state"] = json!("granted");
    shared.set_screen_share(report.clone());
    link::send_screen_share(&shared, &mut sent);
    let received = received.lock().unwrap();
    assert_eq!(received.len(), 3);
    assert_eq!(serde_json::from_str::<Value>(received.last().unwrap()).unwrap(), report);
}
