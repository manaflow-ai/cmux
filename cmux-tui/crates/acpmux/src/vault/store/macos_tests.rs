use super::*;
use security_framework::os::macos::keychain::CreateOptions;

#[test]
fn an_item_refusal_in_a_writable_keychain_is_other_build() {
    let directory = tempfile::tempdir().unwrap();
    let keychain = CreateOptions::new()
        .password("fixture-password")
        .create(directory.path().join("access.keychain"))
        .unwrap();
    let items = SubscriptionItems::in_keychain(keychain);
    items.write("fixture", "value").unwrap();
    let account = account("fixture");
    assert_eq!(without_ui(|| items.failure(INTERACTION_NOT_ALLOWED, &account)), Ok(OTHER_BUILD));
    assert_eq!(without_ui(|| items.failure(AUTH_FAILED, &account)), Ok(OTHER_BUILD));
    assert_eq!(without_ui(|| items.failure(INTERACTION_NOT_ALLOWED, "elsewhere")), Ok(LOCKED));
}

/// Detector for the unattended-screen panel (2026-12-16): the store check asks a
/// keychain that takes no write and returns `false` at once with interaction off,
/// never waiting on a SecurityAgent panel. A prompt here would hang the test.
#[test]
fn a_locked_keychain_fails_the_store_check_without_a_panel() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("locked.keychain");
    let keychain = CreateOptions::new().password("fixture-password").create(&path).unwrap();
    let items = SubscriptionItems::in_keychain(keychain);
    assert!(items.takes_a_write_without_ui(), "an unlocked keychain takes the probe");
    let locked = std::process::Command::new("/usr/bin/security")
        .arg("lock-keychain")
        .arg(&path)
        .status()
        .unwrap();
    assert!(locked.success());
    let started = std::time::Instant::now();
    assert!(!items.takes_a_write_without_ui(), "a locked keychain fails the check");
    assert!(started.elapsed() < std::time::Duration::from_secs(5), "no panel waited on");
}
