use super::*;

/// An added account's private home: `.gemini` is the account's store, the person's other
/// entries are linked in (so tools keep their files), and neither the person's `.gemini` nor
/// their keychains are there, so `agy` can never read or replace the default login's sign-in.
/// Made again, it keeps what it has and re-points a `.gemini` that moved.
#[test]
fn a_private_home_holds_the_accounts_store_and_never_the_persons_keychain() {
    let root = tempfile::tempdir().unwrap();
    let person = root.path().join("person");
    std::fs::create_dir_all(person.join(".gemini/antigravity-cli")).unwrap();
    std::fs::create_dir_all(person.join(".ssh")).unwrap();
    std::fs::write(person.join(".gitconfig"), "[user]\n").unwrap();
    std::fs::create_dir_all(person.join("Library/Keychains")).unwrap();
    std::fs::create_dir_all(person.join("Library/Preferences")).unwrap();
    let store = root.path().join("accounts/antigravity-2");

    let home = prepare(&store, &person, false).unwrap();
    assert_eq!(home, root.path().join("accounts/.agy-homes/antigravity-2"));
    assert_eq!(std::fs::read_link(home.join(".gemini")).unwrap(), store);
    assert_eq!(std::fs::read_link(home.join(".ssh")).unwrap(), person.join(".ssh"));
    assert_eq!(std::fs::read_link(home.join(".gitconfig")).unwrap(), person.join(".gitconfig"));
    assert_eq!(
        std::fs::read_link(home.join("Library/Preferences")).unwrap(),
        person.join("Library/Preferences")
    );
    let keychains = home.join("Library/Keychains");
    assert!(std::fs::symlink_metadata(&keychains).unwrap().is_dir(), "its own, not a link");
    assert_eq!(std::fs::read_dir(&keychains).unwrap().count(), 0, "none of the person's");

    // The token `agy` writes with no keychain item lands in the account's store.
    let token = home.join(".gemini/antigravity-cli/antigravity-oauth-token");
    std::fs::create_dir_all(token.parent().unwrap()).unwrap();
    std::fs::write(&token, "{}").unwrap();
    assert!(store.join("antigravity-cli/antigravity-oauth-token").is_file());
    assert!(!person.join(".gemini/antigravity-cli/antigravity-oauth-token").exists());

    std::fs::remove_file(home.join(".gemini")).unwrap();
    std::os::unix::fs::symlink(person.join(".gemini"), home.join(".gemini")).unwrap();
    std::fs::write(person.join(".zshrc"), "").unwrap();
    prepare(&store, &person, false).unwrap();
    assert_eq!(std::fs::read_link(home.join(".gemini")).unwrap(), store, "re-pointed");
    assert_eq!(std::fs::read_link(home.join(".zshrc")).unwrap(), person.join(".zshrc"));
}

/// The private home sits beside the account stores, named for the account.
#[test]
fn a_private_home_is_named_for_its_account() {
    assert_eq!(
        private_home_of(Path::new("/h/.cmux/accounts/antigravity-3")),
        Path::new("/h/.cmux/accounts/.agy-homes/antigravity-3")
    );
}
