use super::*;

#[test]
fn the_account_home_has_no_scope() {
    assert_eq!(scope(Some("/Users/leo"), Some("/Users/leo")), None);
    assert_eq!(scope(Some("/Users/leo/"), Some("/Users/leo")), None);
}

#[test]
fn unknown_homes_have_no_scope() {
    assert_eq!(scope(None, Some("/Users/leo")), None);
    assert_eq!(scope(Some("/tmp/x"), None), None);
    assert_eq!(scope(Some(""), Some("/Users/leo")), None);
}

#[test]
fn another_home_has_its_own_stable_scope() {
    let a = scope(Some("/tmp/cmux-fresh-a/home"), Some("/Users/leo")).unwrap();
    let b = scope(Some("/tmp/cmux-fresh-b/home"), Some("/Users/leo")).unwrap();
    assert_ne!(a, b);
    assert_eq!(a.len(), 8);
    assert!(a.bytes().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()));
    assert_eq!(Some(a), scope(Some("/tmp/cmux-fresh-a/home/"), Some("/Users/leo")));
}

#[test]
fn the_scope_of_an_environment_reads_its_home() {
    let mut env = Env::new();
    assert_eq!(scope_of(&env), None);
    env.insert("HOME".into(), "/nonexistent-home-for-scope-test".into());
    if account_home().is_some() {
        assert!(scope_of(&env).is_some());
    }
}

#[test]
fn a_remembered_socket_fits_only_its_own_scope() {
    let account = "/var/folders/x/T/cmux-tui-501/cmux-app-nightly.sock";
    let scoped = "/var/folders/x/T/cmux-tui-501-fd1b36f3/cmux-app-nightly.sock";
    // The account's app keeps its own socket and refuses a scoped app's.
    assert!(remembered_socket_fits(account, None, 501));
    assert!(!remembered_socket_fits(scoped, None, 501));
    // An app on another HOME refuses the account app's socket (the dock rows' failure) and keeps its own.
    assert!(!remembered_socket_fits(account, Some("fd1b36f3"), 501));
    assert!(remembered_socket_fits(scoped, Some("fd1b36f3"), 501));
    assert!(!remembered_socket_fits(scoped, Some("0badcafe"), 501));
    // The digest directory of a long path, another user's directory, and no directory at all.
    assert!(remembered_socket_fits(
        "/tmp/cmux-tui-hashed-501-fd1b36f3/0123abcd.sock",
        Some("fd1b36f3"),
        501
    ));
    assert!(!remembered_socket_fits(account, None, 502));
    assert!(!remembered_socket_fits("s.sock", None, 501));
    assert!(!remembered_socket_fits("", None, 501));
}
