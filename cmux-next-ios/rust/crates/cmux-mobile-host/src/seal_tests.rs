use super::*;
use serde_json::Value;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../tests/fixtures/seal-vectors.json")).unwrap()
}

fn text<'a>(v: &'a Value, pointer: &str) -> &'a str {
    v.pointer(pointer).and_then(Value::as_str).unwrap_or_else(|| panic!("{pointer}"))
}

fn secret(v: &Value, pointer: &str) -> SecretKey {
    SecretKey::from_slice(&unhex(text(v, pointer)).unwrap()).unwrap()
}

fn nonce(v: &Value, pointer: &str) -> [u8; 12] {
    unhex(text(v, pointer)).unwrap().try_into().unwrap()
}

#[test]
fn the_box_key_matches_the_vector() {
    let v = vectors();
    let key = box_key(&unhex(text(&v, "/macIdentityScalar")).unwrap()).unwrap();
    assert_eq!(hex(&key.to_bytes()), text(&v, "/macBoxScalar"));
    assert_eq!(point_hex(&key.public_key()), text(&v, "/macBoxKey"));
    let message = box_key_message(text(&v, "/mac"), text(&v, "/macBoxKey"));
    assert_eq!(hex(&message), text(&v, "/macBoxMessage"));
    assert!(crate::pairing::verify(text(&v, "/macIdentityKey"), &message, text(&v, "/macBoxSignature")));
}

#[test]
fn a_push_seals_to_the_vector_and_opens() {
    let v = vectors();
    let (mac, phone) = (text(&v, "/mac"), text(&v, "/phone"));
    let context = push_context(mac, phone, text(&v, "/push/eventId"));
    assert_eq!(hex(&context), text(&v, "/push/context"));
    let push = secret(&v, "/phonePushScalar");
    assert_eq!(point_hex(&push.public_key()), text(&v, "/phonePushKey"));
    let sealed = seal_with(
        &push.public_key(),
        &context,
        text(&v, "/push/plaintext").as_bytes(),
        &secret(&v, "/push/ephemeralScalar"),
        &nonce(&v, "/push/nonce"),
    )
    .unwrap();
    assert_eq!(sealed, text(&v, "/push/box"));
    assert_eq!(open(&push, &context, &sealed).unwrap(), text(&v, "/push/plaintext").as_bytes());
    let message = push_signature_message(mac, phone, text(&v, "/push/eventId"), &sealed);
    assert_eq!(hex(&message), text(&v, "/push/signatureMessage"));
    assert!(crate::pairing::verify(text(&v, "/macIdentityKey"), &message, text(&v, "/push/signature")));
    let statement = push_key_message(mac, phone, text(&v, "/phonePushKey"));
    assert_eq!(hex(&statement), text(&v, "/pushKeyMessage"));
    assert!(crate::pairing::verify(text(&v, "/phoneIdentityKey"), &statement, text(&v, "/pushKeySignature")));
}

#[test]
fn a_reply_opens_with_the_box_key_only_in_its_context() {
    let v = vectors();
    let (mac, phone) = (text(&v, "/mac"), text(&v, "/phone"));
    let key = box_key(&unhex(text(&v, "/macIdentityScalar")).unwrap()).unwrap();
    let context = reply_context(mac, phone, text(&v, "/reply/id"));
    assert_eq!(hex(&context), text(&v, "/reply/context"));
    let sealed = text(&v, "/reply/box");
    assert_eq!(open(&key, &context, sealed).unwrap(), text(&v, "/reply/plaintext").as_bytes());
    // Another reply id, phone or Mac: it does not open.
    for wrong in [
        reply_context(mac, phone, "other"),
        reply_context(mac, "other-phone", text(&v, "/reply/id")),
        reply_context("other-mac", phone, text(&v, "/reply/id")),
    ] {
        assert_eq!(open(&key, &wrong, sealed), Err(SealError::Unopened));
    }
    // Another key: it does not open.
    assert_eq!(open(&random_secret().unwrap(), &context, sealed), Err(SealError::Unopened));
    // One flipped byte anywhere: it does not open.
    let mut bytes = URL_SAFE_NO_PAD.decode(sealed).unwrap();
    let last = bytes.len() - 1;
    bytes[last] ^= 1;
    assert!(open(&key, &context, &URL_SAFE_NO_PAD.encode(&bytes)).is_err());
    assert_eq!(open(&key, &context, "not base64!"), Err(SealError::Malformed));
    assert_eq!(open(&key, &context, "AQ"), Err(SealError::Malformed));
}

#[test]
fn fresh_seals_round_trip_and_differ() {
    let key = random_secret().unwrap();
    let context = reply_context("m", "p", "r");
    let a = seal(&key.public_key(), &context, b"hello").unwrap();
    let b = seal(&key.public_key(), &context, b"hello").unwrap();
    assert_ne!(a, b);
    assert_eq!(open(&key, &context, &a).unwrap(), b"hello");
    assert_eq!(open(&key, &context, &b).unwrap(), b"hello");
}

#[test]
fn public_keys_parse_only_as_uncompressed_points() {
    let v = vectors();
    assert!(public_key_hex(text(&v, "/phonePushKey")).is_ok());
    assert_eq!(public_key_hex("04"), Err(SealError::BadKey));
    assert_eq!(public_key_hex(&format!("05{}", &text(&v, "/phonePushKey")[2..])), Err(SealError::BadKey));
}
