use std::time::{Duration, SystemTime};

use super::*;

/// cmux#76577 kept `login [status|forget]` in USAGE but dropped its dispatch, so
/// `cmux github login status` answered "unknown verb login". Every verb USAGE names must route.
#[test]
fn every_verb_usage_lists_is_dispatched() {
    let usage = crate::github_cli::USAGE.trim_start_matches("usage: cmux github ");
    let verbs: Vec<&str> =
        usage.split(" | ").filter_map(|alt| alt.split_whitespace().next()).collect();
    assert!(verbs.contains(&"login"), "{verbs:?}");
    for verb in verbs {
        assert!(
            crate::github_cli::route(verb).is_some(),
            "USAGE lists `{verb}` but run() refuses it"
        );
    }
    assert!(crate::github_cli::route("nope").is_none());
}

#[test]
fn a_machine_with_no_carried_login_says_so_and_that_sync_is_off() {
    let tmp = tempfile::tempdir().unwrap();
    let s = state(tmp.path(), true, SystemTime::now());
    assert_eq!(s.held, None);
    let out = report(&s);
    assert!(out.contains("gh login sync: off everywhere"), "{out}");
    assert!(out.contains("this machine holds no synced gh login"), "{out}");
    assert_eq!(report_json(&s)["held_here"], false);
}

#[test]
fn a_leftover_carried_login_is_named_without_reading_it_and_forget_removes_it() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().unwrap();
    let path = carried_path(tmp.path());
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let secret = "gho_not_a_real_token_for_the_test";
    std::fs::write(&path, secret).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let later = SystemTime::now() + Duration::from_secs(3 * 86_400);
    let s = state(tmp.path(), true, later);
    let held = s.held.clone().expect("held");
    assert_eq!(held.mode, 0o600);
    let out = report(&s);
    assert!(out.contains("still holds a gh login"), "{out}");
    assert!(out.contains("3 d ago"), "{out}");
    assert!(out.contains("cmux github login forget"), "{out}");
    assert!(!out.contains(secret) && !report_json(&s).to_string().contains(secret));
    assert!(forget(tmp.path()).unwrap());
    assert!(!path.exists());
    assert!(!forget(tmp.path()).unwrap(), "a second forget finds nothing");
}

#[test]
fn a_mac_says_it_syncs_to_no_machine() {
    let tmp = tempfile::tempdir().unwrap();
    let out = report(&state(tmp.path(), false, SystemTime::now()));
    assert!(out.contains("0 machines receive it"), "{out}");
    assert_eq!(report_json(&state(tmp.path(), false, SystemTime::now()))["host"], "mac");
}
