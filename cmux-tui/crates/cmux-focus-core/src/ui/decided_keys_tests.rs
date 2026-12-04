use super::*;

fn key(timestamp: f64, key_code: u16, modifiers: u64, characters: &str) -> KeySignature {
    KeySignature { timestamp, key_code, modifiers, characters: Some(characters.into()) }
}

#[test]
fn a_copy_of_a_decided_key_is_recognized_by_its_signature() {
    let mut decided = DecidedKeys::default();
    decided.add(&key(1.5, 0, 0x10_0000 | 0x8, "a"));
    assert!(decided.contains(&key(1.5, 0, 0x10_0000, "a")), "device bits do not count");
    assert!(!decided.contains(&key(1.5, 0, 0x10_0000, "b")));
    assert!(!decided.contains(&key(1.6, 0, 0x10_0000, "a")));
}

#[test]
fn a_synthesized_key_matches_by_identity_only() {
    let mut decided = DecidedKeys::default();
    decided.add(&key(0.0, 0, 0, "a"));
    assert!(decided.is_empty());
    assert!(!decided.contains(&key(0.0, 0, 0, "a")));
}

#[test]
fn only_the_last_sixteen_are_kept() {
    let mut decided = DecidedKeys::default();
    for n in 1..=20 {
        decided.add(&key(f64::from(n), 0, 0, "a"));
    }
    assert_eq!(decided.len(), LIMIT);
    assert!(!decided.contains(&key(4.0, 0, 0, "a")));
    assert!(decided.contains(&key(5.0, 0, 0, "a")));
}
