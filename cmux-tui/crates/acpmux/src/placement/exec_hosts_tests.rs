use super::*;
use serde_json::json;

fn registry() -> Value {
    let mut r = json!({
        "machines": {
            "mac-a": {"aliases": ["mbp"], "hardware": "M6"},
            "mac-b": {"hardware": "M4"},
            "lin-1": {},
            "lin-2": {"os": "linux"},
            "mac-exec": {"os": "macos"},
        },
        "role_holders": {
            "agent-exec-source": ["mac-a"],
            "agent-exec": ["lin-1", "lin-2", "mac-exec", "mac-a"],
        }
    });
    super::super::fold_role_holders(&mut r);
    r
}

#[test]
fn a_source_by_role_or_alias_gets_the_role_holders_split_by_os_and_never_itself() {
    let r = registry();
    let t = targets_in(Some(&r), None, "mac-a").unwrap();
    assert_eq!(t.linux, vec!["lin-1", "lin-2"]);
    assert_eq!(t.mac, vec!["mac-exec"]);
    assert_eq!(targets_in(Some(&r), None, "MBP"), Some(t));
}

#[test]
fn a_host_named_nowhere_keeps_todays_behaviour() {
    let r = registry();
    assert_eq!(targets_in(Some(&r), None, "mac-b"), None);
    assert_eq!(targets_in(None, None, "mac-a"), None);
}

#[test]
fn settings_turn_a_source_on_or_off_and_name_the_target_without_a_role() {
    let r = registry();
    let off = json!({"execRouter": {"source": false}});
    assert_eq!(targets_in(Some(&r), Some(&off), "mac-a"), None);
    let on = json!({"execRouter": {"source": true}});
    assert!(targets_in(Some(&r), Some(&on), "mac-b").is_some());
    let bare = json!({"machines": {"mac-b": {}}});
    let named = json!({"execRouter": {"source": true, "target": "big-1"}});
    let t = targets_in(Some(&bare), Some(&named), "mac-b").unwrap();
    assert_eq!(t.linux, vec!["big-1"]);
    let list = json!({"execRouter": {"source": true, "target": ["big-1", "mac-b", " "]}});
    assert_eq!(targets_in(Some(&bare), Some(&list), "mac-b").unwrap().linux, vec!["big-1"]);
    let none = json!({"execRouter": {"source": true}});
    assert_eq!(targets_in(Some(&bare), Some(&none), "mac-b"), None);
}

#[test]
fn rust_and_go_go_to_linux_apple_work_to_a_mac_and_ignored_input_runs_stay() {
    let both = Targets { linux: vec!["l".into()], mac: vec!["m".into()] };
    let linux = Targets { linux: vec!["l".into()], mac: vec![] };
    assert_eq!(
        class_of("cargo test -p acpmux", &both, false),
        Some(("a Rust test run", Os::Linux))
    );
    assert_eq!(class_of("go build ./...", &both, false).map(|c| c.1), Some(Os::Linux));
    assert_eq!(class_of("swift build", &both, false).map(|c| c.1), Some(Os::Mac));
    assert_eq!(class_of("xcodebuild -scheme X", &linux, false), None);
    assert_eq!(
        class_of("cargo build --target aarch64-apple-darwin", &both, false).map(|c| c.1),
        Some(Os::Mac)
    );
    assert_eq!(class_of("cargo build --target aarch64-apple-darwin", &linux, false), None);
    for light in
        ["bun test", "npm test", "pytest -q", "cargo check", "cargo --version", "git status"]
    {
        assert_eq!(class_of(light, &both, false), None, "{light}");
    }
    assert_eq!(class_of("ls -la", &linux, true).map(|c| c.1), Some(Os::Linux));
    assert_eq!(routed_programs(&linux), vec!["cargo", "go"]);
}

#[test]
fn the_pick_is_stable_per_checkout_and_passes_over_a_down_host() {
    let hosts: Vec<String> = ["a", "b", "c", "d"].iter().map(|s| s.to_string()).collect();
    let first = pick(&hosts, "w1", |_| false).unwrap();
    assert_eq!(pick(&hosts, "w1", |_| false).unwrap(), first);
    let other = pick(&hosts, "w1", |h| h == first).unwrap();
    assert_ne!(other, first);
    // Every host down: still one, so the failure is the host's own answer.
    assert!(pick(&hosts, "w1", |_| true).is_some());
    assert_eq!(pick(&[], "w1", |_| false), None);
}

#[test]
fn the_environment_keeps_the_portable_part_and_moves_checkout_paths() {
    let env: Vec<Vec<u8>> = [
        "PATH=/opt/homebrew/bin:/usr/bin",
        "HOME=/Users/me",
        "RUST_BACKTRACE=1",
        "CARGO_TARGET_DIR=/Users/me/src/repo/target",
        "CARGO_HOME=/Users/me/.cargo",
        "MY_FLAG=yes",
        "__CF_USER_TEXT_ENCODING=0x1F5",
        "SDK=/Library/Developer",
    ]
    .iter()
    .map(|s| s.as_bytes().to_vec())
    .collect();
    let (sent, held) =
        portable(&env, &["SSH_AUTH_SOCK".into()], "/Users/me", "/Users/me/src/repo", "/h/w");
    let sent: Vec<String> = sent.into_iter().map(|b| String::from_utf8(b).unwrap()).collect();
    assert_eq!(sent, vec!["RUST_BACKTRACE=1", "CARGO_TARGET_DIR=/h/w/target", "MY_FLAG=yes"]);
    for name in
        ["PATH", "HOME", "CARGO_HOME", "SDK", "__CF_USER_TEXT_ENCODING", "SSH_AUTH_SOCK", "TMPDIR"]
    {
        assert!(held.iter().any(|h| h == name), "{name} held: {held:?}");
    }
}

#[test]
fn output_paths_are_rewritten_back_to_the_checkout() {
    assert_eq!(
        rewrite(b"error at /h/w/src/a.rs and /h/w/b", b"/h/w", b"/Users/me/repo"),
        b"error at /Users/me/repo/src/a.rs and /Users/me/repo/b".to_vec()
    );
    assert_eq!(rewrite(b"none", b"/h/w", b"/x"), b"none".to_vec());
    assert_eq!(rewrite(b"", b"/h/w", b"/x"), b"".to_vec());
}

/// The target's setup script, run by a real `sh` in a scratch home: it makes the store and the
/// working copy once, prints the copy's path, and removes a copy unused for a day.
#[cfg(unix)]
#[test]
fn the_setup_script_makes_the_mirror_once_and_evicts_an_old_copy() {
    let tmp = tempfile::tempdir().unwrap();
    let run = || {
        let out = std::process::Command::new("sh")
            .arg("-c")
            .arg(SETUP)
            .args(["sh", "s1", "w1"])
            .env("HOME", tmp.path())
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    let w = run();
    assert!(w.ends_with(".acpmux/exec-mirror/w-w1"), "{w}");
    let alt = std::fs::read_to_string(format!("{w}/.git/objects/info/alternates")).unwrap();
    assert!(alt.trim().ends_with("s-s1.git/objects"), "{alt}");
    // An old copy beside it goes; ours stays.
    let old = tmp.path().join(".acpmux/exec-mirror/w-old/.git");
    std::fs::create_dir_all(&old).unwrap();
    let stamp = old.join("acpmux-used");
    std::fs::write(&stamp, "").unwrap();
    let day_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(2 * 86_400);
    std::fs::File::options().write(true).open(&stamp).unwrap().set_modified(day_ago).unwrap();
    assert_eq!(run(), w);
    assert!(!old.exists());
    assert!(std::path::Path::new(&w).join(".git").exists());
}
