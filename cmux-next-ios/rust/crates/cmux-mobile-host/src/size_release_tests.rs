use super::*;

#[test]
fn a_phone_close_and_a_removal_release_and_a_drop_does_not() {
    assert_eq!(ReleaseReason::for_close(&CloseInfo::new("eof", "")), Some(ReleaseReason::PhoneClosed));
    assert_eq!(ReleaseReason::for_close(&CloseInfo::new("cancelled", "")), Some(ReleaseReason::PhoneClosed));
    assert_eq!(
        ReleaseReason::for_close(&CloseInfo::new("link_closed", "removed")),
        Some(ReleaseReason::Removed)
    );
    assert_eq!(ReleaseReason::for_close(&CloseInfo::new("link_closed", "keepalive timed out")), None);
    assert_eq!(ReleaseReason::for_close(&CloseInfo::new("link_closed", "")), None);
}

#[test]
fn claims_follow_attach_resize_and_release() {
    let mut claims = SizeClaims::default();
    claims.observe(br#"{"id":1,"cmd":"attach-surface","surface":7,"cols":53,"rows":42}"#);
    claims.observe(br#"{"id":2,"cmd":"resize-surface","surface":9,"cols":53,"rows":42}"#);
    claims.observe(br#"{"id":3,"cmd":"send","surface":11,"bytes":"YQ=="}"#);
    claims.observe(br#"{"id":4,"cmd":"vt-state","surface":12}"#);
    let surfaces = |claims: &SizeClaims| {
        claims
            .release_lines()
            .into_iter()
            .map(|(id, line)| {
                let value: Value = serde_json::from_slice(&line).unwrap();
                assert_eq!(value["id"], id.as_str());
                assert_eq!(value["cmd"], "release-surface-size");
                value["surface"].as_u64().unwrap()
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(surfaces(&claims), [7, 9]);
    claims.observe(br#"{"id":5,"cmd":"release-surface-size","surface":7}"#);
    assert_eq!(surfaces(&claims), [9]);
}

#[tokio::test]
async fn pending_releases_end_on_their_answers_and_hide_them() {
    let pending = PendingReleases::default();
    let mut claims = SizeClaims::default();
    claims.observe(br#"{"cmd":"attach-surface","surface":3}"#);
    let lines = claims.release_lines();
    for (id, _) in &lines {
        pending.add(id.clone());
    }
    assert!(!pending.answer(br#"{"id":"m1","ok":true,"data":{}}"#), "the phone's own answer");
    let lookalike = serde_json::json!({"id": format!("{RELEASE_ID_PREFIX}phone"), "ok": true});
    assert!(!pending.answer(lookalike.to_string().as_bytes()), "a phone id with hostd's prefix");
    let answer = serde_json::json!({"id": lines[0].0, "ok": true, "data": {"outcome": "applied"}});
    assert!(pending.answer(answer.to_string().as_bytes()));
    // Answered: the wait ends at once.
    tokio::time::timeout(Duration::from_millis(100), pending.wait(Duration::from_secs(5)))
        .await
        .expect("an answered release does not wait");
}
