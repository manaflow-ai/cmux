use super::*;

#[test]
fn antigravity_private_keychain_only_login_and_disconnect() {
    let root = tempfile::tempdir().unwrap();
    let store = root.path().join("accounts/antigravity-2");
    let other = root.path().join("accounts/antigravity-3");
    let person = root.path().join("person");
    for path in [&store, &other] {
        let home = super::super::antigravity_home::prepare(path, &person, true).unwrap();
        let (_, file) = location(path).unwrap();
        assert!(!present(path));
        assert!(
            Command::new("/usr/bin/security")
                .args([
                    "add-generic-password",
                    "-s",
                    "gemini",
                    "-a",
                    "antigravity",
                    "-w",
                    "fixture"
                ])
                .arg(file)
                .env("HOME", home)
                .status_within(Duration::from_secs(3))
                .unwrap()
                .success()
        );
        assert!(super::super::signed_in_at(super::super::Agent::Antigravity, path));
    }
    super::super::antigravity::sign_out_in(&super::super::Cli::default(), Some(&store)).unwrap();
    assert!(!super::super::signed_in_at(super::super::Agent::Antigravity, &store));
    assert!(present(&other));
    assert!(!present(&person.join(".gemini")));
}
