use super::*;
use crate::pairing::TrustedDevice;

fn trust(devices: &[(&str, &str)]) -> DeviceTrust {
    DeviceTrust {
        devices: devices
            .iter()
            .map(|(id, key)| TrustedDevice {
                id: (*id).into(),
                identity_key: (*key).into(),
                approval_key: String::new(),
                ..Default::default()
            })
            .collect(),
        denied: vec![],
    }
}

#[test]
fn only_phones_still_paired_with_the_same_identity_count() {
    let keys = PushKeys::memory();
    keys.set("p1", "id1", "push1");
    keys.set("p2", "id2", "push2");
    keys.set("p3", "id3", "push3");
    // p2 re-keyed its identity; p3 was removed.
    let paired = keys.for_paired(&trust(&[("p1", "id1"), ("p2", "other")]));
    assert_eq!(paired, vec![("p1".to_owned(), "push1".to_owned())]);
    keys.remove("p1");
    assert!(keys.for_paired(&trust(&[("p1", "id1")])).is_empty());
}

#[test]
fn every_paired_phone_keeps_its_push_key_however_many() {
    // Past the old cap of 64, the key set longest ago was dropped and that
    // phone got the generic banner instead of its sealed content.
    let keys = PushKeys::memory();
    let phones: Vec<String> = (0..200).map(|i| format!("p{i:03}")).collect();
    for phone in &phones {
        keys.set(phone, "id", &format!("push-{phone}"));
    }
    let paired: Vec<(&str, &str)> = phones.iter().map(|p| (p.as_str(), "id")).collect();
    let sealed = keys.for_paired(&trust(&paired));
    assert_eq!(sealed.len(), 200);
    assert_eq!(sealed[0], ("p000".to_owned(), "push-p000".to_owned()));
}

#[test]
fn a_file_from_before_still_loads() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("push-keys.json");
    std::fs::write(&path, r#"{"p1":{"identityKey":"id1","pushKey":"push1","updated":7}}"#).unwrap();
    let keys = PushKeys::load(path);
    assert_eq!(keys.for_paired(&trust(&[("p1", "id1")])), vec![("p1".to_owned(), "push1".to_owned())]);
}

#[test]
fn the_file_is_private_and_survives_a_restart() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("push-keys.json");
    PushKeys::load(path.clone()).set("p1", "id1", "push1");
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let again = PushKeys::load(path);
    assert_eq!(again.for_paired(&trust(&[("p1", "id1")])), vec![("p1".to_owned(), "push1".to_owned())]);
}
