use super::*;

/// A real login-Keychain round trip: written here with acpmux's kind, read back, deleted. Run by
/// hand on a Mac with an unlocked login Keychain
/// (`cargo test -p acpmux model_key_keychain -- --ignored`).
#[test]
#[ignore = "uses the login Keychain"]
fn model_key_keychain_round_trip_is_acpmux_only() {
    let account = super::super::new_account("test");
    store(&account, "cmux test key", "sk-test-value").unwrap();
    assert!(matches!(read(&account), Ok(Read::Value(v)) if v.as_str() == "sk-test-value"));
    assert_eq!(kind(&account), Some(Some(KIND.to_owned())));
    assert!(matches!(delete(&account), Deleted::Gone));
    assert!(matches!(read(&account), Ok(Read::Legacy)));
}

/// The probe's FIRE (11-28): the token item `security` wrote in a Keychain this process's
/// search list did not have yet read as not found, and the Cloud start refused the connection.
#[test]
fn not_found_here_goes_to_security() {
    let never = || -> Option<Option<String>> { panic!("not found needs no attribute search") };
    assert!(matches!(read_refused(ITEM_NOT_FOUND, never), Ok(Read::Legacy)));
    assert!(matches!(delete_refused(ITEM_NOT_FOUND, never), Deleted::Legacy));
}

#[test]
fn a_refusal_still_tells_security_items_from_another_build() {
    let ours = || Some(Some(KIND.to_owned()));
    let securitys = || Some(None);
    assert!(matches!(read_refused(INTERACTION_NOT_ALLOWED, ours), Err(e) if e == OTHER_BUILD));
    assert!(matches!(read_refused(INTERACTION_NOT_ALLOWED, securitys), Ok(Read::Legacy)));
    assert!(matches!(read_refused(AUTH_FAILED, || None), Err(e) if e == LOCKED));
    assert!(matches!(delete_refused(AUTH_FAILED, ours), Deleted::Kept(OTHER_BUILD)));
    assert!(matches!(delete_refused(AUTH_FAILED, securitys), Deleted::Legacy));
}
