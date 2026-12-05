//! The sealed-only boundary of a push's `context` (`sealed_notify::SEALED_ONLY_FIELDS`):
//! the command, file, last message, folder and branch reach a phone only inside its box.
//! Every body that can leave in clear (no sealer, no trust, no phone with a push key, no
//! identity key yet, a phone without a push key beside boxed ones, the batches) is checked
//! for the key and for a distinctive detail, and the box is opened to show it is there.

use std::sync::Arc;

use cmux_mobile_link::api::{NotifyContext, NotifyEvent};
use serde_json::{Value, json};
use tokio::sync::watch;

use crate::pairing::{DeviceTrust, MacIdentity, TrustedDevice};
use crate::push_keys::PushKeys;
use crate::sealed_notify::{Sealer, clear_body, sealed_bodies};

const SECRET: &str = "SECRET-DETAIL rm -rf";

/// An event as the notifiers make it: content, ids and the sealed-only context.
fn event() -> Value {
    serde_json::to_value(NotifyEvent {
        context: Some(NotifyContext {
            action: Some("command".into()),
            detail: Some(format!("{SECRET} /var/data")),
            tool: Some("Bash".into()),
            reason: Some("SECRET-REASON wipe the cache".into()),
            folder: Some("SECRET-FOLDER".into()),
            branch: Some("SECRET-BRANCH".into()),
        }),
        ..base_event()
    })
    .unwrap()
}

/// The same event as the host made it before `context` existed: content and ids only.
fn base_event() -> NotifyEvent {
    NotifyEvent {
        event_id: "p-ctx".into(),
        kind: "permission".into(),
        agent: Some("Claude Code".into()),
        session_id: Some("s1".into()),
        permission_id: Some("perm1".into()),
        title: Some("Bash".into()),
        tail: vec!["Running the migration".into(), "3 of 4 done".into()],
        state: Some("waiting".into()),
        ..NotifyEvent::default()
    }
}

/// No sealed-only text in `body`, by key and by value.
fn assert_clear(body: &Value, what: &str) {
    let text = body.to_string();
    assert!(body.get("context").is_none(), "{what}: context key in clear: {text}");
    for secret in [SECRET, "SECRET-REASON", "SECRET-FOLDER", "SECRET-BRANCH"] {
        assert!(!text.contains(secret), "{what}: {secret} in clear: {text}");
    }
}

fn phone_key() -> (p256::SecretKey, String) {
    let push = crate::seal::random_secret().unwrap();
    let key = crate::seal::point_hex(&push.public_key());
    (push, key)
}

/// The opened box of `phone` in `body`.
fn opened(body: &Value, mac: &str, phone: &str, push: &p256::SecretKey) -> Value {
    let boxed = body["sealed"][phone]["box"].as_str().unwrap();
    let plain = crate::seal::open(push, &crate::seal::push_context(mac, phone, "p-ctx"), boxed).unwrap();
    serde_json::from_slice(&plain).unwrap()
}

#[test]
fn clear_body_drops_only_the_sealed_only_fields() {
    let body = clear_body(&event());
    assert_clear(&body, "clear_body");
    // The rest stays as it was (the plain content an older phone reads).
    assert_eq!(body["title"], "Bash");
    assert_eq!(body["agent"], "Claude Code");
    assert_eq!(body["eventId"], "p-ctx");
    assert_eq!(clear_body(&json!("not an object")), json!("not an object"));
}

#[test]
fn no_phone_with_a_push_key_sends_no_context() {
    let identity = MacIdentity::generate().unwrap();
    let bodies = sealed_bodies(&event(), "m", &identity, &[], true, None);
    assert_eq!(bodies.len(), 1);
    assert_clear(&bodies[0], "no phones");
}

#[test]
fn a_phone_without_a_push_key_reads_the_plain_content_but_never_the_context() {
    let identity = MacIdentity::generate().unwrap();
    let (push, key) = phone_key();
    let bodies = sealed_bodies(&event(), "m", &identity, &[("p1".into(), key)], false, None);
    assert_eq!(bodies.len(), 1);
    assert_clear(&bodies[0], "not all sealed");
    assert_eq!(bodies[0]["title"], "Bash");
    // The box carries it.
    let content = opened(&bodies[0], "m", "p1", &push);
    assert_eq!(content["context"]["detail"], format!("{SECRET} /var/data"));
    assert_eq!(content["context"]["folder"], "SECRET-FOLDER");
}

#[test]
fn every_phone_sealed_sends_ids_only_and_the_box_has_the_context() {
    let identity = MacIdentity::generate().unwrap();
    let (push, key) = phone_key();
    let bodies = sealed_bodies(&event(), "m", &identity, &[("p1".into(), key)], true, None);
    assert_clear(&bodies[0], "all sealed");
    assert!(bodies[0].get("title").is_none());
    let content = opened(&bodies[0], "m", "p1", &push);
    assert_eq!(content["context"]["action"], "command");
    assert_eq!(content["context"]["tool"], "Bash");
    assert_eq!(content["context"]["branch"], "SECRET-BRANCH");
}

#[test]
fn batches_carry_no_context() {
    let identity = MacIdentity::generate().unwrap();
    let (push, key) = phone_key();
    let phones: Vec<(String, String)> =
        (0..25).map(|i| (format!("00000000-0000-4000-8000-{i:012}"), key.clone())).collect();
    for all_sealed in [true, false] {
        let bodies = sealed_bodies(&event(), "m", &identity, &phones, all_sealed, None);
        assert_eq!(bodies.len(), 2);
        for (index, body) in bodies.iter().enumerate() {
            assert_clear(body, &format!("25 phones, all_sealed {all_sealed}, body {index}"));
        }
        let last = &phones[24].0;
        assert_eq!(opened(&bodies[1], "m", last, &push)["context"]["reason"], "SECRET-REASON wipe the cache");
    }
}

#[test]
fn a_large_context_is_cut_in_the_box_never_moved_out_of_it() {
    let identity = MacIdentity::generate().unwrap();
    let (push, key) = phone_key();
    let mut big = event();
    big["context"]["detail"] = json!(format!("{SECRET} {}", "x".repeat(4000)));
    big["body"] = json!("b".repeat(100));
    let bodies = sealed_bodies(&big, "m", &identity, &[("p1".into(), key)], false, None);
    assert_clear(&bodies[0], "large, not all sealed");
    let content = opened(&bodies[0], "m", "p1", &push);
    let detail = content["context"]["detail"].as_str().unwrap();
    assert!(detail.starts_with(SECRET));
    assert!(detail.chars().count() <= crate::sealed_notify::CONTEXT_DETAIL_FIT);
}

/// A sealer with `phones` paired (`keyed` of them gave a push key) and `identity` loaded or not.
fn sealer(phones: usize, keyed: usize, identity: bool, trust: bool) -> Sealer {
    let (_, key) = phone_key();
    let ids: Vec<String> = (0..phones).map(|i| format!("00000000-0000-4000-8000-{i:012}")).collect();
    let keys = PushKeys::memory();
    for id in ids.iter().take(keyed) {
        keys.set(id, "identity", &key);
    }
    let devices = ids
        .iter()
        .map(|id| TrustedDevice { id: id.clone(), identity_key: "identity".into(), ..Default::default() })
        .collect();
    let trust = trust.then_some(DeviceTrust { devices, denied: vec![] });
    Sealer {
        mac: "m".into(),
        identity: watch::channel(identity.then(|| MacIdentity::generate().unwrap())).1,
        trust: watch::channel(trust).1,
        push_keys: Arc::new(keys),
        acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:9".into(), token: None },
    }
}

#[tokio::test]
async fn the_sealer_never_sends_the_context_in_clear() {
    // `completed`: no ask, so no acpmux round trip for its secrets.
    let mut done = event();
    done["kind"] = json!("completed");
    for (what, sealer) in [
        ("no trust yet", sealer(1, 1, true, false)),
        ("no phone gave a push key", sealer(2, 0, true, true)),
        ("no identity key, every phone keyed", sealer(2, 2, false, true)),
        ("no identity key, one phone without a key", sealer(2, 1, false, true)),
        ("one phone without a key", sealer(2, 1, true, true)),
        ("every phone keyed", sealer(2, 2, true, true)),
        ("25 phones", sealer(25, 25, true, true)),
    ] {
        let bodies = sealer.bodies(done.clone()).await;
        assert!(!bodies.is_empty(), "{what}");
        for (index, body) in bodies.iter().enumerate() {
            assert_clear(body, &format!("{what}, body {index}"));
        }
    }
}

/// `body` without its boxes (their ciphertext is random): what a reader without a push key sees.
fn without_boxes(body: &Value) -> String {
    let mut body = body.clone();
    if let Some(fields) = body.as_object_mut() {
        fields.remove("sealed");
    }
    body.to_string()
}

/// Everything that can be read in clear is byte for byte what the host sent before `context`
/// existed (the same event without it): the whole body when nothing is sealed, the plain fields
/// beside the boxes for a phone without a push key, and the ids alone when every phone seals.
#[tokio::test]
async fn clear_bodies_are_byte_for_byte_what_they_were_without_a_context() {
    let with = event();
    let without = serde_json::to_value(base_event()).unwrap();
    // A NotifyEvent without a context serializes with no `context` key at all.
    assert!(without.get("context").is_none());
    assert_eq!(clear_body(&with).to_string(), without.to_string());
    let identity = MacIdentity::generate().unwrap();
    let (_, key) = phone_key();
    let one: Vec<(String, String)> = vec![("p1".into(), key.clone())];
    let many: Vec<(String, String)> =
        (0..25).map(|i| (format!("00000000-0000-4000-8000-{i:012}"), key.clone())).collect();
    for (what, phones, all_sealed) in
        [("no phones", &[][..], true), ("one keyed of two", &one[..], false), ("all keyed", &one[..], true)]
            .into_iter()
            .chain([("25 phones, not all", &many[..], false), ("25 phones, all", &many[..], true)])
    {
        let a = sealed_bodies(&with, "m", &identity, phones, all_sealed, None);
        let b = sealed_bodies(&without, "m", &identity, phones, all_sealed, None);
        assert_eq!(a.len(), b.len(), "{what}");
        for (index, (a, b)) in a.iter().zip(&b).enumerate() {
            assert_eq!(without_boxes(a), without_boxes(b), "{what}, body {index}");
        }
    }
    // The sealer's own paths (`completed`: no ask, so no acpmux round trip).
    let mut done = with.clone();
    done["kind"] = json!("completed");
    let mut done_without = without.clone();
    done_without["kind"] = json!("completed");
    for (what, make) in [
        ("no trust yet", (1, 1, true, false)),
        ("no phone gave a push key", (2, 0, true, true)),
        ("no identity key, every phone keyed", (2, 2, false, true)),
        ("no identity key, one phone without a key", (2, 1, false, true)),
        ("one phone without a key", (2, 1, true, true)),
        ("every phone keyed", (2, 2, true, true)),
    ] {
        let s = sealer(make.0, make.1, make.2, make.3);
        let a = s.bodies(done.clone()).await;
        let b = s.bodies(done_without.clone()).await;
        assert_eq!(a.len(), b.len(), "{what}");
        for (index, (a, b)) in a.iter().zip(&b).enumerate() {
            assert_eq!(without_boxes(a), without_boxes(b), "{what}, body {index}");
        }
    }
}
