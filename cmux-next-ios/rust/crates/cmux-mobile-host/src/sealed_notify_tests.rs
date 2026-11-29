use super::*;

/// The lead body alone (one phone, so no batches).
fn sealed_body(
    event: &Value,
    mac: &str,
    identity: &MacIdentity,
    phones: &[(String, String)],
    all_sealed: bool,
    ask: Option<(String, String)>,
) -> Value {
    sealed_bodies(event, mac, identity, phones, all_sealed, ask).swap_remove(0)
}

fn vectors() -> Value {
    serde_json::from_str(include_str!("../tests/fixtures/seal-vectors.json")).unwrap()
}

fn event() -> Value {
    json!({"eventId": "p-perm1", "kind": "question", "agent": "Claude", "place": "secret-repo",
           "sessionId": "s1", "permissionId": "perm/1", "title": "Deploy to prod?", "tail": ["sk-123"]})
}

#[test]
fn content_leaves_only_in_boxes_the_phone_opens() {
    let v = vectors();
    let identity = MacIdentity::from_raw(
        v["macIdentityScalar"].as_str().unwrap(),
        v["macIdentityKey"].as_str().unwrap(),
    )
    .unwrap();
    let (mac, phone) = (v["mac"].as_str().unwrap(), v["phone"].as_str().unwrap());
    let phones = vec![(phone.to_owned(), v["phonePushKey"].as_str().unwrap().to_owned())];
    let body = sealed_body(&event(), mac, &identity, &phones, true, Some(("n1".into(), "run1".into())));
    let text = body.to_string();
    for secret in ["Deploy to prod", "sk-123", "secret-repo", "Claude"] {
        assert!(!text.contains(secret), "{secret} leaked: {text}");
    }
    assert_eq!(body["eventId"], "p-perm1");
    assert_eq!(body["sessionId"], "s1");
    let entry = &body["sealed"][phone];
    let boxed = entry["box"].as_str().unwrap();
    // The Mac's identity key signed it, for this phone and event.
    let message = crate::seal::push_signature_message(mac, phone, "p-perm1", boxed);
    assert!(crate::pairing::verify(
        v["macIdentityKey"].as_str().unwrap(),
        &message,
        entry["sig"].as_str().unwrap()
    ));
    // The phone's push key opens it, with the content and the ask's secrets.
    let push =
        p256::SecretKey::from_slice(&crate::seal::unhex(v["phonePushScalar"].as_str().unwrap()).unwrap())
            .unwrap();
    let opened: Value = serde_json::from_slice(
        &crate::seal::open(&push, &crate::seal::push_context(mac, phone, "p-perm1"), boxed).unwrap(),
    )
    .unwrap();
    assert_eq!(opened["title"], "Deploy to prod?");
    assert_eq!(opened["v"], 2);
    assert_eq!(opened["mac"], mac);
    assert_eq!(opened["decisionNonce"], "n1");
    assert_eq!(opened["personInstance"], "run1");
    // When it was posted, so the phone can drop an old one's buttons.
    assert!(opened["postedAt"].as_u64().is_some_and(|t| t > 1_700_000_000));
}

#[test]
fn a_phone_without_a_push_key_keeps_the_plain_content() {
    let identity = MacIdentity::generate().unwrap();
    let push = crate::seal::random_secret().unwrap();
    let phones = vec![("p1".to_owned(), crate::seal::point_hex(&push.public_key()))];
    let body = sealed_body(&event(), "m", &identity, &phones, false, None);
    assert_eq!(body["title"], "Deploy to prod?");
    assert!(body["sealed"]["p1"]["box"].is_string());
    // No push keys at all: exactly the event.
    assert_eq!(sealed_bodies(&event(), "m", &identity, &[], true, None), vec![event()]);
}

#[test]
fn a_failed_box_never_puts_the_content_in_clear() {
    let identity = MacIdentity::generate().unwrap();
    let push = crate::seal::random_secret().unwrap();
    // The second phone's key is not a point: its box fails.
    let phones = vec![
        ("p1".to_owned(), crate::seal::point_hex(&push.public_key())),
        ("p2".to_owned(), "04zz".to_owned()),
    ];
    let body = sealed_body(&event(), "m", &identity, &phones, true, None);
    let text = body.to_string();
    assert!(!text.contains("Deploy to prod") && !text.contains("sk-123"), "{text}");
    assert!(body["sealed"]["p1"]["box"].is_string());
    assert!(body["sealed"].get("p2").is_none());
    // No identity key yet, every phone with a push key: routing ids only.
    assert_eq!(
        routing_only(&event()),
        json!({"eventId": "p-perm1", "kind": "question", "sessionId": "s1", "permissionId": "perm/1"})
    );
}

#[test]
fn a_large_notification_fits_one_box() {
    let identity = MacIdentity::generate().unwrap();
    let push = crate::seal::random_secret().unwrap();
    let phone = "a2b4c6d8-1e3f-4a5b-8c7d-9e0f1a2b3c4d";
    let phones = vec![(phone.to_owned(), crate::seal::point_hex(&push.public_key()))];
    let long = |n: usize| "é".repeat(n);
    let question = json!({"question": long(200), "header": long(30), "multiSelect": true, "allowsOther": true,
                          "options": (0..6).map(|i| json!({"label": format!("{i}{}", long(59)), "description": long(120)})).collect::<Vec<_>>()});
    let event = json!({"eventId": "p-big", "kind": "question", "agent": "Claude", "place": long(60),
                       "workspace": long(60), "sessionId": "s1", "permissionId": "p1", "title": long(200),
                       "body": long(400), "questions": [question.clone(), question.clone(), question.clone(), question],
                       "tail": (0..6).map(|i| format!("{i}{}", long(159))).collect::<Vec<_>>()});
    let body = sealed_body(&event, "m", &identity, &phones, true, Some(("n".into(), "run".into())));
    let boxed = body["sealed"][phone]["box"].as_str().unwrap();
    assert!(boxed.len() <= MAX_BOX_CHARS, "{}", boxed.len());
    let opened: Value = serde_json::from_slice(
        &crate::seal::open(&push, &crate::seal::push_context("m", phone, "p-big"), boxed).unwrap(),
    )
    .unwrap();
    // What routes and signs an answer always stays.
    for field in ["eventId", "kind", "sessionId", "permissionId", "decisionNonce", "personInstance", "title"]
    {
        assert!(opened.get(field).is_some(), "{field}");
    }
    // A small one keeps everything.
    let small = sealed_body(&super::tests::event(), "m", &identity, &phones, true, None);
    let boxed = small["sealed"][phone]["box"].as_str().unwrap();
    let opened: Value = serde_json::from_slice(
        &crate::seal::open(&push, &crate::seal::push_context("m", phone, "p-perm1"), boxed).unwrap(),
    )
    .unwrap();
    assert_eq!(opened["tail"], json!(["sk-123"]));
}

#[test]
fn twenty_five_phones_each_get_their_box_once_in_batches() {
    // Before batching, all 25 boxes went in one request, which the backend
    // refuses past 20 phones: none of the 25 phones got the push.
    let identity = MacIdentity::generate().unwrap();
    let push = crate::seal::random_secret().unwrap();
    let key = crate::seal::point_hex(&push.public_key());
    let phones: Vec<(String, String)> =
        (0..25).map(|i| (format!("00000000-0000-4000-8000-{i:012}"), key.clone())).collect();
    let bodies = sealed_bodies(&event(), "m", &identity, &phones, true, None);
    assert_eq!(bodies.len(), 2);
    let (lead, batch) = (&bodies[0], &bodies[1]);
    assert_eq!(lead["sealed"].as_object().unwrap().len(), MAX_SEALED_PER_REQUEST);
    assert!(lead.get("batch").is_none());
    assert_eq!(batch["batch"], 1);
    assert_eq!(batch["sealed"].as_object().unwrap().len(), 5);
    // The lead names exactly the batch's phones, so the backend skips them there.
    let mut named: Vec<&str> =
        lead["batchedPhones"].as_array().unwrap().iter().map(|v| v.as_str().unwrap()).collect();
    let mut in_batch: Vec<&str> = batch["sealed"].as_object().unwrap().keys().map(String::as_str).collect();
    named.sort_unstable();
    in_batch.sort_unstable();
    assert_eq!(named, in_batch);
    // Every phone has exactly one box, across the requests.
    let mut all: Vec<&str> =
        bodies.iter().flat_map(|b| b["sealed"].as_object().unwrap().keys().map(String::as_str)).collect();
    all.sort_unstable();
    all.dedup();
    assert_eq!(all.len(), 25);
    // A batch carries the routing ids and boxes only, never content.
    let text = batch.to_string();
    assert!(!text.contains("Deploy to prod") && !text.contains("sk-123"), "{text}");
    assert_eq!(batch["eventId"], "p-perm1");
    assert_eq!(batch["sessionId"], "s1");
    // Twenty phones or fewer: one request, as before.
    let bodies = sealed_bodies(&event(), "m", &identity, &phones[..20], true, None);
    assert_eq!(bodies.len(), 1);
    assert!(bodies[0].get("batchedPhones").is_none());
    // Many phones: one request per twenty.
    let many: Vec<(String, String)> =
        (0..101).map(|i| (format!("00000000-0000-4000-8000-{i:012}"), key.clone())).collect();
    let bodies = sealed_bodies(&event(), "m", &identity, &many, true, None);
    assert_eq!(bodies.len(), 6);
    assert_eq!(bodies[5]["batch"], 5);
    assert_eq!(bodies[0]["batchedPhones"].as_array().unwrap().len(), 81);
}

#[test]
fn the_ask_secrets_come_from_the_pending_prompt() {
    let info = json!({"personInstance": "run-a", "pending": [
        {"permissionId": "p0", "decisionNonce": "x"},
        {"permissionId": "p1", "decisionNonce": "n1"}]});
    assert_eq!(ask_from_info(&info, "p1"), Some(("n1".into(), "run-a".into())));
    assert_eq!(ask_from_info(&info, "p9"), None);
}
