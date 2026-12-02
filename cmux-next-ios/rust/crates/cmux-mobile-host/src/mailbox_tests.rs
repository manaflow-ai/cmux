use super::*;
use crate::pairing::{DeniedDevice, TrustedDevice};
use serde_json::json;

const MAC: &str = "6f1c2a7e-0b1d-4c55-9a43-2d8e5b7f3c10";
const PHONE: &str = "a2b4c6d8-1e3f-4a5b-8c7d-9e0f1a2b3c4d";
const NOW: u64 = 1_792_540_900;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../tests/fixtures/seal-vectors.json")).unwrap()
}

fn mac_identity() -> MacIdentity {
    let v = vectors();
    MacIdentity::from_raw(v["macIdentityScalar"].as_str().unwrap(), v["macIdentityKey"].as_str().unwrap())
        .unwrap()
}

/// The phone's identity key from the vectors, as ring signs with it.
fn phone_signer() -> MacIdentity {
    let v = vectors();
    MacIdentity::from_raw(v["phoneIdentityScalar"].as_str().unwrap(), v["phoneIdentityKey"].as_str().unwrap())
        .unwrap()
}

fn trust() -> DeviceTrust {
    DeviceTrust {
        devices: vec![TrustedDevice {
            id: PHONE.into(),
            identity_key: vectors()["phoneIdentityKey"].as_str().unwrap().into(),
            approval_key: String::new(),
            ..Default::default()
        }],
        denied: vec![],
    }
}

/// A reply signed by the phone and sealed to the Mac, as the phone makes it.
fn sealed(mut reply: Value, signer: &MacIdentity) -> MailboxItem {
    let id = reply["id"].as_str().unwrap().to_owned();
    let from = reply["phone"].as_str().unwrap().to_owned();
    let mac = reply["mac"].as_str().unwrap().to_owned();
    let signature = signer.sign(&signed_message(&mac, &from, &reply)).unwrap();
    reply["sig"] = json!(signature);
    let boxed = crate::seal::seal(
        &mac_identity().box_secret().public_key(),
        &crate::seal::reply_context(&mac, &from, &id),
        reply.to_string().as_bytes(),
    )
    .unwrap();
    MailboxItem { id, from, sealed: boxed, at: None, seq: None }
}

fn text_reply(id: &str) -> Value {
    json!({"v": 1, "id": id, "mac": MAC, "phone": PHONE, "kind": "completed",
           "target": {"sessionId": "s1"}, "action": {"type": "text", "text": "ship it"},
           "nonce": format!("nonce{id}0123456789abcdef").replace('-', ""),
           "issuedAt": NOW - 10, "expiresAt": NOW + 290})
}

fn checked(item: &MailboxItem, spent: &SpentReplies) -> Result<Reply, Rejection> {
    check(item, MAC, &mac_identity(), &trust(), spent, NOW)
}

#[test]
fn the_vector_reply_opens_and_verifies() {
    let v = vectors();
    let item = MailboxItem {
        id: v["reply"]["id"].as_str().unwrap().into(),
        from: PHONE.into(),
        sealed: v["reply"]["box"].as_str().unwrap().into(),
        at: None,
        seq: None,
    };
    // The canonical form and digest agree with Python's.
    let mut unsigned: Value = serde_json::from_str(v["reply"]["plaintext"].as_str().unwrap()).unwrap();
    unsigned.as_object_mut().unwrap().remove("sig");
    let message = signed_message(MAC, PHONE, &unsigned);
    assert_eq!(crate::seal::hex(&message), v["reply"]["signatureMessage"].as_str().unwrap());
    let reply = check(&item, MAC, &mac_identity(), &trust(), &SpentReplies::memory(), 1_792_540_900).unwrap();
    assert_eq!(reply.kind, "completed");
    assert_eq!(reply.text.as_deref(), Some("ship it\n\"now\""));
    assert_eq!(reply.target.session_id.as_deref(), Some("s1"));
}

#[test]
fn a_signed_sealed_reply_passes_once_and_a_repeat_answers_its_first_outcome() {
    let spent = SpentReplies::memory();
    let item = sealed(text_reply("r-1"), &phone_signer());
    assert!(checked(&item, &spent).is_ok());
    // Another copy while the first is still being applied: not settled, tried again.
    assert!(matches!(checked(&item, &spent), Err(Rejection::Unavailable(_))));
    spent.settle("r-1", None);
    assert_eq!(checked(&item, &spent), Err(Rejection::Repeat(None)));
    // A new id with the same nonce is a replay with no outcome of its own.
    let mut again = text_reply("r-2");
    again["nonce"] = text_reply("r-1")["nonce"].clone();
    assert_eq!(checked(&sealed(again, &phone_signer()), &spent), Err(Rejection::Replayed));
    // A refused reply repeats its refusal, never an "applied".
    let refused = sealed(text_reply("r-3"), &phone_signer());
    assert!(checked(&refused, &spent).is_ok());
    spent.settle("r-3", Some("not_pending"));
    assert_eq!(checked(&refused, &spent), Err(Rejection::Repeat(Some("not_pending".into()))));
    // A released claim (it could not be applied yet) passes again.
    let later = sealed(text_reply("r-4"), &phone_signer());
    let reply = checked(&later, &spent).unwrap();
    spent.release(&reply.id, &reply.phone, &reply.nonce);
    assert!(checked(&later, &spent).is_ok());
}

#[test]
fn a_phone_clock_a_little_ahead_is_allowed() {
    let spent = SpentReplies::memory();
    let mut ahead = text_reply("skew-1");
    ahead["issuedAt"] = json!(NOW + 30);
    ahead["expiresAt"] = json!(NOW + 30 + MAX_LIFETIME);
    assert!(checked(&sealed(ahead, &phone_signer()), &spent).is_ok());
    let mut far = text_reply("skew-2");
    far["issuedAt"] = json!(NOW + CLOCK_SKEW + 1);
    far["expiresAt"] = json!(NOW + CLOCK_SKEW + 1 + MAX_LIFETIME);
    assert_eq!(checked(&sealed(far, &phone_signer()), &spent), Err(Rejection::Expired));
}

#[test]
fn a_deny_may_leave_the_option_to_the_mac() {
    let mut deny = text_reply("deny-1");
    deny["kind"] = json!("permission");
    deny["target"] = json!({"sessionId": "s1", "permissionId": "p1"});
    deny["action"] = json!({"type": "deny"});
    let reply = checked(&sealed(deny, &phone_signer()), &SpentReplies::memory()).unwrap();
    assert_eq!((reply.action, reply.option_id), (ActionKind::Deny, None));
}

#[test]
fn an_ack_is_signed_by_the_mac_identity_key() {
    let message = ack_message(MAC, "r-1", false, Some("not_pending"));
    assert_eq!(message, crate::seal::joined(ACK_DOMAIN, &[MAC, "r-1", "0", "not_pending"]));
    let signature = mac_identity().sign(&message).unwrap();
    assert!(crate::pairing::verify(mac_identity().public_key(), &message, &signature));
    assert!(!crate::pairing::verify(
        mac_identity().public_key(),
        &ack_message(MAC, "r-1", true, None),
        &signature
    ));
}

#[test]
fn each_check_rejects_with_its_reason() {
    let spent = SpentReplies::memory();
    // 1. Sealed to another Mac's key, or the backend names another sender or id.
    let mut item = sealed(text_reply("r-3"), &phone_signer());
    let mut other = item.clone();
    other.from = "e1e2e3e4-0000-4000-8000-000000000000".into();
    assert_eq!(checked(&other, &spent), Err(Rejection::Unsealed));
    let mut other = item.clone();
    other.id = "r-other".into();
    assert_eq!(checked(&other, &spent), Err(Rejection::Unsealed));
    let stranger = MacIdentity::generate().unwrap();
    let foreign = crate::seal::seal(
        &stranger.box_secret().public_key(),
        &crate::seal::reply_context(MAC, PHONE, "r-3"),
        b"{}",
    )
    .unwrap();
    assert_eq!(checked(&MailboxItem { sealed: foreign, ..item.clone() }, &spent), Err(Rejection::Unsealed));
    // 2. A phone the Mac does not pair, or refused.
    let mut unpaired = trust();
    unpaired.devices.clear();
    assert_eq!(check(&item, MAC, &mac_identity(), &unpaired, &spent, NOW), Err(Rejection::NotPaired));
    let mut refused = trust();
    refused
        .denied
        .push(DeniedDevice { id: PHONE.into(), identity_key: refused.devices[0].identity_key.clone() });
    assert_eq!(check(&item, MAC, &mac_identity(), &refused, &spent, NOW), Err(Rejection::NotPaired));
    // 3. Signed by another key, or changed after signing.
    let forged = sealed(text_reply("r-4"), &MacIdentity::generate().unwrap());
    assert_eq!(checked(&forged, &spent), Err(Rejection::BadSignature));
    // 4. Expired, or valid for too long.
    let mut late = text_reply("r-5");
    late["expiresAt"] = json!(NOW - 1);
    assert_eq!(checked(&sealed(late, &phone_signer()), &spent), Err(Rejection::Expired));
    let mut long = text_reply("r-6");
    long["issuedAt"] = json!(NOW);
    long["expiresAt"] = json!(NOW + MAX_LIFETIME + 1);
    assert_eq!(checked(&sealed(long, &phone_signer()), &spent), Err(Rejection::Expired));
    // None of the rejected ones were spent: the good one still passes once.
    assert!(checked(&item, &spent).is_ok());
    item.sealed.push('A');
    assert!(checked(&item, &spent).is_err());
}

#[test]
fn a_reply_must_name_what_its_kind_needs() {
    let spent = SpentReplies::memory();
    let cases = [
        (
            json!({"kind": "permission", "target": {"sessionId": "s1"}, "action": {"type": "deny", "optionId": "no"}}),
            false,
        ),
        (
            json!({"kind": "permission", "target": {"sessionId": "s1", "permissionId": "p1"}, "action": {"type": "deny", "optionId": "no"}}),
            true,
        ),
        (
            json!({"kind": "question", "target": {"sessionId": "s1", "permissionId": "p1"}, "action": {"type": "answers", "optionId": "a"}}),
            false,
        ),
        (
            json!({"kind": "question", "target": {"sessionId": "s1", "permissionId": "p1"}, "action": {"type": "text", "text": "x"}}),
            false,
        ),
        (
            json!({"kind": "chief", "target": {"conversationId": "conv_A"}, "action": {"type": "text", "text": "hi"}}),
            true,
        ),
        (json!({"kind": "chief", "target": {}, "action": {"type": "text", "text": "hi"}}), false),
        (
            json!({"kind": "terminal", "target": {"tabId": "s7", "notificationId": "12"}, "action": {"type": "text", "text": "y"}}),
            true,
        ),
        (
            json!({"kind": "terminal", "target": {"tabId": "t7", "notificationId": "12"}, "action": {"type": "text", "text": "y"}}),
            false,
        ),
        (
            json!({"kind": "terminal", "target": {"tabId": "s7", "notificationId": "12"}, "action": {"type": "text", "text": "x".repeat(MAX_TEXT_BYTES + 1)}}),
            false,
        ),
        (
            json!({"kind": "completed", "target": {"sessionId": "s1"}, "action": {"type": "text", "text": "  "}}),
            false,
        ),
        (
            json!({"kind": "shell", "target": {"sessionId": "s1"}, "action": {"type": "text", "text": "ls"}}),
            false,
        ),
    ];
    for (index, (fields, ok)) in cases.into_iter().enumerate() {
        let mut reply = text_reply(&format!("k-{index}"));
        for (key, value) in fields.as_object().unwrap() {
            reply[key] = value.clone();
        }
        let result = checked(&sealed(reply, &phone_signer()), &spent);
        assert_eq!(result.is_ok(), ok, "case {index}: {result:?}");
        if !ok {
            assert!(matches!(result, Err(Rejection::Refused(_))), "case {index}: {result:?}");
        }
    }
}

#[test]
fn spent_replies_and_outcomes_survive_a_restart_until_they_expire() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("mailbox-spent.json");
    let first = SpentReplies::load(path.clone());
    assert_eq!(first.claim("r", PHONE, "n", NOW + 60, NOW), Claim::Fresh);
    first.settle("r", None);
    let again = SpentReplies::load(path.clone());
    assert_eq!(again.claim("r", PHONE, "other", NOW + 60, NOW), Claim::Settled("applied".into()));
    assert_eq!(again.claim("other", PHONE, "n", NOW + 60, NOW), Claim::Seen { in_progress: false });
    // After its expiry the record is dropped (an expired reply fails check 4 anyway).
    assert_eq!(SpentReplies::load(path).claim("r", PHONE, "n", NOW + 600, NOW + 61), Claim::Fresh);
}

/// Review 2, N3: a claim the store could not write is not applied (a restart would
/// forget it, and a kept copy could be replayed).
#[test]
fn a_claim_that_cannot_be_saved_is_not_applied() {
    let dir = tempfile::tempdir().unwrap();
    // A folder this user can read but not write: the store loads (empty), then can't save.
    use std::os::unix::fs::PermissionsExt as _;
    let locked = dir.path().join("locked");
    std::fs::create_dir(&locked).unwrap();
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o500)).unwrap();
    let spent = SpentReplies::load(locked.join("mailbox-spent.json"));
    assert_eq!(spent.claim("r", PHONE, "n", NOW + 60, NOW), Claim::Unreadable);
    assert_eq!(spent.claim_link_reply("r", NOW), Claim::Unreadable);
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn an_unreadable_spent_store_applies_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("mailbox-spent.json");
    std::fs::write(&path, b"{not json").unwrap();
    let spent = SpentReplies::load(path);
    assert_eq!(spent.claim("r", PHONE, "n", NOW + 60, NOW), Claim::Unreadable);
    assert_eq!(spent.claim_link_reply("r", NOW), Claim::Unreadable);
    assert!(matches!(
        checked(&sealed(text_reply("u-1"), &phone_signer()), &spent),
        Err(Rejection::Unavailable(_))
    ));
    // The file of an older hostd (`{key: until}`) still reads.
    let old = dir.path().join("old.json");
    std::fs::write(&old, serde_json::to_vec(&json!({"id:r": NOW + 60})).unwrap()).unwrap();
    assert_eq!(
        SpentReplies::load(old).claim("r", PHONE, "n", NOW + 60, NOW),
        Claim::Seen { in_progress: false }
    );
}

#[test]
fn a_reply_that_came_over_a_link_is_not_applied_again_from_the_mailbox() {
    // The phone's link failed mid-send and it posted the same reply to the mailbox.
    let spent = SpentReplies::memory();
    assert_eq!(spent.claim_link_reply("r-link", NOW), Claim::Fresh);
    spent.settle("r-link", None);
    let item = sealed(text_reply("r-link"), &phone_signer());
    assert_eq!(checked(&item, &spent), Err(Rejection::Repeat(None)));
    // The other way round: the mailbox applied it, then the link copy arrives.
    let spent = SpentReplies::memory();
    assert!(checked(&sealed(text_reply("r-box"), &phone_signer()), &spent).is_ok());
    spent.settle("r-box", None);
    assert_eq!(spent.claim_link_reply("r-box", NOW), Claim::Settled("applied".into()));
    // And a link copy twice; a released one passes again.
    assert_eq!(spent.claim_link_reply("r-twice", NOW), Claim::Fresh);
    assert_eq!(spent.claim_link_reply("r-twice", NOW + 1), Claim::Seen { in_progress: true });
    spent.release_link_reply("r-twice");
    assert_eq!(spent.claim_link_reply("r-twice", NOW + 2), Claim::Fresh);
}

struct Recorder(Mutex<Vec<String>>, Mutex<Vec<Result<(), Rejection>>>);

impl Recorder {
    fn new(results: Vec<Result<(), Rejection>>) -> Arc<Self> {
        Arc::new(Self(Mutex::default(), Mutex::new(results)))
    }
}

impl Applier for Recorder {
    fn apply<'a>(&'a self, reply: &'a Reply) -> BoxFuture<'a, Result<(), Rejection>> {
        self.0.lock().unwrap().push(reply.id.clone());
        let mut results = self.1.lock().unwrap();
        let result = if results.len() > 1 { results.remove(0) } else { results[0].clone() };
        Box::pin(async move { result })
    }
}

fn mailbox(applier: Arc<Recorder>) -> Mailbox {
    Mailbox {
        mac: MAC.into(),
        trust: watch::channel(Some(trust())).1,
        identity: watch::channel(Some(mac_identity())).1,
        spent: Arc::new(SpentReplies::memory()),
        cursor: Arc::new(MailboxCursor::memory()),
        order: MailboxOrder::default(),
        applier,
        key_wait: std::time::Duration::from_secs(2),
    }
}

/// The fields an ack's signature covers (ECDSA signatures differ each time).
fn verified(results: &[MailboxResult]) -> Vec<(String, bool, Option<String>)> {
    results
        .iter()
        .map(|r| {
            let message = ack_message(MAC, &r.id, r.applied, r.reason.as_deref());
            assert!(
                crate::pairing::verify(mac_identity().public_key(), &message, r.sig.as_deref().unwrap()),
                "{r:?}"
            );
            (r.id.clone(), r.applied, r.reason.clone())
        })
        .collect()
}

#[tokio::test]
async fn the_mailbox_acks_every_settled_item_signed_and_applies_only_checked_ones() {
    let recorder = Recorder::new(vec![Ok(())]);
    let mailbox = mailbox(recorder.clone());
    let good = sealed(text_reply("m-1"), &phone_signer());
    let forged = sealed(text_reply("m-2"), &MacIdentity::generate().unwrap());
    let handled = mailbox.handle(vec![good.clone(), forged, good], NOW).await;
    assert!(handled.later.is_empty());
    assert_eq!(
        verified(&handled.results),
        vec![
            ("m-1".into(), true, None),
            ("m-2".into(), false, Some("bad_signature".into())),
            // The repeat answers the first outcome again.
            ("m-1".into(), true, None),
        ]
    );
    assert_eq!(*recorder.0.lock().unwrap(), vec!["m-1".to_owned()]);
    // A target that no longer waits: settled, and its repeat says so too.
    let stale = super::Mailbox { applier: Recorder::new(vec![Err(Rejection::NotPending)]), ..mailbox };
    let item = sealed(text_reply("m-3"), &phone_signer());
    let handled = stale.handle(vec![item.clone(), item], NOW).await;
    assert_eq!(
        verified(&handled.results),
        vec![
            ("m-3".into(), false, Some("not_pending".into())),
            ("m-3".into(), false, Some("not_pending".into()))
        ]
    );
}

#[tokio::test]
async fn a_reply_that_cannot_be_applied_yet_is_kept_and_applied_later() {
    let recorder = Recorder::new(vec![Err(Rejection::Unavailable("acpmux is down".into())), Ok(())]);
    let mailbox = mailbox(recorder.clone());
    let item = sealed(text_reply("m-5"), &phone_signer());
    let handled = mailbox.handle(vec![item.clone()], NOW).await;
    assert_eq!((handled.results.len(), handled.later.clone()), (0, vec![item.clone()]));
    // Not spent: the next try applies it.
    let handled = mailbox.handle(vec![item], NOW).await;
    assert_eq!(verified(&handled.results), vec![("m-5".into(), true, None)]);
}

#[tokio::test]
async fn a_hostd_that_just_started_waits_for_the_apps_keys() {
    let recorder = Recorder::new(vec![Ok(())]);
    let (identity_tx, identity) = watch::channel(None);
    let mailbox = Mailbox { identity, ..mailbox(recorder.clone()) };
    let item = sealed(text_reply("m-6"), &phone_signer());
    // The key arrives while the item waits: it is applied, not refused "unsealed".
    let handled = {
        let handle = mailbox.handle(vec![item.clone()], NOW);
        let send = async {
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            identity_tx.send(Some(mac_identity())).unwrap();
        };
        tokio::join!(handle, send).0
    };
    assert_eq!(verified(&handled.results), vec![("m-6".into(), true, None)]);
    // No key at all within the wait: kept for later, not acknowledged.
    let (_none_tx, none) = watch::channel(None);
    let blind = Mailbox {
        identity: none,
        spent: Arc::new(SpentReplies::memory()),
        order: MailboxOrder::default(),
        key_wait: std::time::Duration::from_millis(100),
        ..mailbox
    };
    let handled = blind.handle(vec![sealed(text_reply("m-7"), &phone_signer())], NOW).await;
    assert_eq!((handled.results.len(), handled.later.len()), (0, 1));
}

// Store and forward (`mailbox-send-v1`): `send`, `compose`, `seq` and the cursor.

/// A `send` item with `seq`, as a store-and-forward hub delivers it.
fn send_reply(id: &str) -> Value {
    json!({"v": 1, "id": id, "mac": MAC, "phone": PHONE, "kind": "send",
           "target": {"sessionId": "s1"}, "action": {"type": "text", "text": "run the tests"},
           "nonce": format!("nonce{id}0123456789abcdef").replace('-', ""),
           "issuedAt": NOW - 10, "expiresAt": NOW + 3_600})
}

fn queued(id: &str, seq: u64) -> MailboxItem {
    MailboxItem { seq: Some(seq), ..sealed(send_reply(id), &phone_signer()) }
}

fn applied_ids(recorder: &Recorder) -> Vec<String> {
    recorder.0.lock().unwrap().clone()
}

#[test]
fn send_and_compose_live_a_day_and_every_other_kind_ten_minutes() {
    assert_eq!((max_lifetime("send"), max_lifetime("compose")), (86_400, 86_400));
    assert_eq!((max_lifetime("completed"), max_lifetime("permission"), max_lifetime("x")), (600, 600, 600));
    let spent = SpentReplies::memory();
    let mut day = send_reply("life-1");
    day["issuedAt"] = json!(NOW);
    day["expiresAt"] = json!(NOW + MAX_SEND_LIFETIME);
    assert!(checked(&sealed(day, &phone_signer()), &spent).is_ok());
    let mut longer = send_reply("life-2");
    longer["issuedAt"] = json!(NOW);
    longer["expiresAt"] = json!(NOW + MAX_SEND_LIFETIME + 1);
    assert_eq!(checked(&sealed(longer, &phone_signer()), &spent), Err(Rejection::Expired));
    // A phone clock a little ahead, as for a reply.
    let mut ahead = send_reply("life-3");
    ahead["issuedAt"] = json!(NOW + CLOCK_SKEW);
    ahead["expiresAt"] = json!(NOW + CLOCK_SKEW + MAX_SEND_LIFETIME);
    assert!(checked(&sealed(ahead, &phone_signer()), &spent).is_ok());
    // An old kind keeps 600 s, even sent to a Mac that takes a day for a send.
    let mut old = text_reply("life-4");
    old["issuedAt"] = json!(NOW);
    old["expiresAt"] = json!(NOW + MAX_LIFETIME + 1);
    assert_eq!(checked(&sealed(old, &phone_signer()), &spent), Err(Rejection::Expired));
    let mut hour = text_reply("life-5");
    hour["expiresAt"] = json!(NOW + 3_600);
    assert_eq!(checked(&sealed(hour, &phone_signer()), &spent), Err(Rejection::Expired));
}

#[test]
fn send_and_compose_must_name_what_they_need() {
    let spent = SpentReplies::memory();
    let send = |fields: Value| {
        let mut reply = send_reply(&format!("f-{}", crate::seal::sha256_hex(fields.to_string().as_bytes())));
        for (key, value) in fields.as_object().unwrap() {
            reply[key] = value.clone();
        }
        checked(&sealed(reply, &phone_signer()), &spent)
    };
    // A send: steer defaults to true; false is kept; a session and text are needed.
    let reply = send(json!({})).unwrap();
    assert_eq!((reply.kind.as_str(), reply.steer, reply.queue), ("send", true, None));
    assert!(!send(json!({"action": {"type": "text", "text": "later", "steer": false}})).unwrap().steer);
    for bad in [
        json!({"target": {}}),
        json!({"action": {"type": "text", "text": "x", "steer": "yes"}}),
        json!({"action": {"type": "text", "text": " "}}),
        json!({"action": {"type": "queue", "op": "remove", "promptId": "q1"}}),
    ] {
        assert!(matches!(send(bad.clone()), Err(Rejection::Refused(_))), "{bad}");
    }
    // A compose: each op with what it needs.
    let compose = |action: Value| send(json!({"kind": "compose", "action": action}));
    let update =
        compose(json!({"type": "queue", "op": "update", "promptId": "q1", "text": "new words", "index": 3}))
            .unwrap();
    assert_eq!(
        update.queue,
        Some(QueueAction {
            op: "update".into(),
            prompt_id: "q1".into(),
            text: Some("new words".into()),
            index: None
        })
    );
    let moved =
        compose(json!({"type": "queue", "op": "move", "promptId": "q1", "index": 0, "text": "x"})).unwrap();
    assert_eq!(
        moved.queue.unwrap(),
        QueueAction { op: "move".into(), prompt_id: "q1".into(), text: None, index: Some(0) }
    );
    assert!(compose(json!({"type": "queue", "op": "remove", "promptId": "q1"})).is_ok());
    assert!(compose(json!({"type": "queue", "op": "send_now", "promptId": "q1"})).is_ok());
    for bad in [
        json!({"type": "queue", "op": "update", "promptId": "q1"}),
        json!({"type": "queue", "op": "move", "promptId": "q1"}),
        json!({"type": "queue", "op": "remove"}),
        json!({"type": "queue", "op": "interrupt", "promptId": "q1"}),
        json!({"type": "queue", "op": "remove", "promptId": ""}),
        json!({"type": "text", "text": "hi"}),
    ] {
        assert!(matches!(compose(bad.clone()), Err(Rejection::Refused(_))), "{bad}");
    }
}

#[test]
fn the_cursor_survives_a_restart_never_moves_back_and_is_private() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("mailbox-cursor.json");
    let cursor = MailboxCursor::load(path.clone());
    assert_eq!(cursor.get(PHONE), Some(0));
    assert!(cursor.advance(PHONE, 4));
    assert!(cursor.advance(PHONE, 2));
    let again = MailboxCursor::load(path.clone());
    assert_eq!((again.get(PHONE), again.get("other")), (Some(4), Some(0)));
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    // An unreadable file reads as nothing and applies nothing.
    std::fs::write(&path, b"{not json").unwrap();
    let broken = MailboxCursor::load(path);
    assert_eq!(broken.get(PHONE), None);
    assert!(!broken.advance(PHONE, 9));
}

#[tokio::test]
async fn a_redelivered_item_is_never_applied_twice_and_answers_its_first_outcome() {
    let recorder = Recorder::new(vec![Ok(())]);
    let mailbox = mailbox(recorder.clone());
    let first = mailbox.handle(vec![queued("q-1", 1)], NOW).await;
    assert_eq!(verified(&first.results), vec![("q-1".into(), true, None)]);
    assert_eq!(mailbox.cursor.get(PHONE), Some(1));
    // The ack was lost: the hub sends it again on the next socket.
    let again = mailbox.handle(vec![queued("q-1", 1)], NOW + 5).await;
    assert_eq!(verified(&again.results), vec![("q-1".into(), true, None)]);
    assert_eq!(applied_ids(&recorder), vec!["q-1".to_owned()]);
    // A refused item repeats its refusal.
    let stale = Mailbox { applier: Recorder::new(vec![Err(Rejection::NotPending)]), ..mailbox };
    stale.handle(vec![queued("q-2", 2)], NOW).await;
    let again = stale.handle(vec![queued("q-2", 2)], NOW).await;
    assert_eq!(verified(&again.results), vec![("q-2".into(), false, Some("not_pending".into()))]);
    assert_eq!(stale.cursor.get(PHONE), Some(2));
}

#[tokio::test]
async fn a_duplicate_in_one_frame_is_applied_once() {
    let recorder = Recorder::new(vec![Ok(())]);
    let mailbox = mailbox(recorder.clone());
    let handled = mailbox.handle(vec![queued("d-1", 1), queued("d-1", 1)], NOW).await;
    assert_eq!(verified(&handled.results), vec![("d-1".into(), true, None), ("d-1".into(), true, None)]);
    assert_eq!(applied_ids(&recorder), vec!["d-1".to_owned()]);
}

#[tokio::test]
async fn a_phones_items_apply_in_seq_order_across_gaps_and_never_behind_the_cursor() {
    let recorder = Recorder::new(vec![Ok(())]);
    let mailbox = mailbox(recorder.clone());
    // Out of order in one frame: applied 1 then 3 (2 expired at the hub: a gap is fine).
    let handled = mailbox.handle(vec![queued("o-3", 3), queued("o-1", 1)], NOW).await;
    assert_eq!(handled.results.len(), 2);
    assert_eq!(applied_ids(&recorder), vec!["o-1".to_owned(), "o-3".to_owned()]);
    assert_eq!(mailbox.cursor.get(PHONE), Some(3));
    // An item under the cursor the Mac never saw: not applied, `replayed`.
    let late = mailbox.handle(vec![queued("o-2", 2)], NOW).await;
    assert_eq!(verified(&late.results), vec![("o-2".into(), false, Some("replayed".into()))]);
    // A gap after it: applied.
    mailbox.handle(vec![queued("o-7", 7)], NOW).await;
    assert_eq!(applied_ids(&recorder), vec!["o-1".to_owned(), "o-3".to_owned(), "o-7".to_owned()]);
    assert_eq!(mailbox.cursor.get(PHONE), Some(7));
}

#[tokio::test]
async fn an_item_that_cannot_settle_holds_its_phones_later_items_only() {
    // Another paired phone, whose items go on.
    let other_phone = MacIdentity::generate().unwrap();
    const OTHER: &str = "b3b4c6d8-1e3f-4a5b-8c7d-9e0f1a2b3c4d";
    let mut both = trust();
    both.devices.push(TrustedDevice {
        id: OTHER.into(),
        identity_key: other_phone.public_key().to_owned(),
        approval_key: String::new(),
        ..Default::default()
    });
    let other_item = |id: &str, seq: u64| {
        let mut reply = send_reply(id);
        reply["phone"] = json!(OTHER);
        MailboxItem { seq: Some(seq), ..sealed(reply, &other_phone) }
    };
    let recorder = Recorder::new(vec![Err(Rejection::Unavailable("acpmux is down".into())), Ok(())]);
    let mailbox = Mailbox { trust: watch::channel(Some(both)).1, ..mailbox(recorder.clone()) };
    let handled = mailbox.handle(vec![queued("h-1", 1), queued("h-2", 2), other_item("x-1", 1)], NOW).await;
    // h-1 could not settle: h-2 was not even tried; the other phone's item was applied.
    assert_eq!(verified(&handled.results), vec![("x-1".into(), true, None)]);
    let later: Vec<_> = handled.later.iter().map(|i| i.id.clone()).collect();
    assert_eq!(later, vec!["h-1".to_owned(), "h-2".to_owned()]);
    assert_eq!(applied_ids(&recorder), vec!["h-1".to_owned(), "x-1".to_owned()]);
    assert_eq!(mailbox.cursor.get(PHONE), Some(0));
    // A later frame never overtakes the held item.
    let next = mailbox.handle(vec![queued("h-3", 3)], NOW).await;
    assert_eq!((next.results.len(), next.later.len()), (0, 1));
    // The retry settles h-1, then the rest in order.
    let retry = mailbox.handle(vec![queued("h-2", 2), queued("h-3", 3), queued("h-1", 1)], NOW).await;
    assert_eq!(retry.results.len(), 3);
    assert!(retry.later.is_empty());
    assert_eq!(
        applied_ids(&recorder),
        vec!["h-1", "x-1", "h-1", "h-2", "h-3"].into_iter().map(str::to_owned).collect::<Vec<_>>()
    );
    assert_eq!(mailbox.cursor.get(PHONE), Some(3));
}

#[tokio::test]
async fn an_item_with_no_seq_goes_by_its_id_alone() {
    // An older hub: no `seq`, the cursor neither read nor moved.
    let recorder = Recorder::new(vec![Ok(())]);
    let mailbox = mailbox(recorder.clone());
    mailbox.cursor.advance(PHONE, 50);
    let item = sealed(send_reply("n-1"), &phone_signer());
    let handled = mailbox.handle(vec![item.clone(), item], NOW).await;
    assert_eq!(verified(&handled.results), vec![("n-1".into(), true, None), ("n-1".into(), true, None)]);
    assert_eq!(applied_ids(&recorder), vec!["n-1".to_owned()]);
    assert_eq!(mailbox.cursor.get(PHONE), Some(50));
}

#[tokio::test]
async fn a_crash_between_the_spent_claim_and_the_cursor_never_applies_twice() {
    let dir = tempfile::tempdir().unwrap();
    let spent_path = dir.path().join("mailbox-spent.json");
    let cursor_path = dir.path().join("mailbox-cursor.json");
    let restarted = |recorder: Arc<Recorder>| Mailbox {
        spent: Arc::new(SpentReplies::load(spent_path.clone())),
        cursor: Arc::new(MailboxCursor::load(cursor_path.clone())),
        ..mailbox(recorder)
    };
    // Applied and settled in the spent file, then hostd died before the cursor was written.
    let before = SpentReplies::load(spent_path.clone());
    let reply = verify(&queued("c-1", 1), MAC, &mac_identity(), &trust(), NOW).unwrap();
    claim(&reply, &before, NOW).unwrap();
    before.settle("c-1", None);
    let recorder = Recorder::new(vec![Ok(())]);
    let handled = restarted(recorder.clone()).handle(vec![queued("c-1", 1)], NOW).await;
    assert_eq!(verified(&handled.results), vec![("c-1".into(), true, None)]);
    assert!(applied_ids(&recorder).is_empty());
    // The redelivery moved the cursor on (written before the ack).
    assert_eq!(MailboxCursor::load(cursor_path.clone()).get(PHONE), Some(1));
    // Claimed, then hostd died mid-apply (no outcome): never applied again, `replayed`.
    let reply = verify(&queued("c-2", 2), MAC, &mac_identity(), &trust(), NOW).unwrap();
    claim(&reply, &SpentReplies::load(spent_path.clone()), NOW).unwrap();
    let handled = restarted(recorder.clone()).handle(vec![queued("c-2", 2)], NOW).await;
    assert_eq!(verified(&handled.results), vec![("c-2".into(), false, Some("replayed".into()))]);
    assert!(applied_ids(&recorder).is_empty());
    assert_eq!(MailboxCursor::load(cursor_path).get(PHONE), Some(2));
}

#[tokio::test]
async fn an_unreadable_cursor_applies_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("mailbox-cursor.json");
    std::fs::write(&path, b"[").unwrap();
    let recorder = Recorder::new(vec![Ok(())]);
    let mailbox = Mailbox { cursor: Arc::new(MailboxCursor::load(path)), ..mailbox(recorder.clone()) };
    let handled =
        mailbox.handle(vec![queued("u-1", 1), sealed(text_reply("u-2"), &phone_signer())], NOW).await;
    assert_eq!((handled.results.len(), handled.later.len()), (0, 2));
    assert!(applied_ids(&recorder).is_empty());
}
