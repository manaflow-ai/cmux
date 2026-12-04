use super::target::{Target, profile_toml};
use super::*;
use std::path::Path;

#[test]
fn defaults_are_500_chats_over_8_groups_at_two_turns_a_second() {
    let o = parse_for_test(&["seed", "--tag", "ios-next"]).expect("parses");
    assert_eq!((o.count, o.groups, o.rate, o.active), (500, 8, 2.0, 80));
    let o = parse_for_test(&[
        "run",
        "--tag",
        "ios-next",
        "--rate",
        "5",
        "--active",
        "200",
        "--seconds",
        "60",
        "--json",
    ])
    .expect("parses");
    assert_eq!((o.rate, o.active, o.seconds, o.json), (5.0, 200, Some(60), true));
}

#[test]
fn bad_command_lines_are_refused() {
    for args in [
        vec![],
        vec!["seed"],
        vec!["explode", "--tag", "x"],
        vec!["seed", "--tag", "x", "--count", "lots"],
        vec!["run", "--tag", "x", "--rate", "0"],
        vec!["run", "--tag", "x", "--rate", "-1"],
        vec!["seed", "--tag", "x", "--count", "5000"],
        vec!["seed", "--tag", "x", "--bogus", "1"],
        vec!["seed", "--tag"],
    ] {
        assert!(parse_for_test(&args).is_err(), "{args:?} parsed");
    }
}

#[test]
fn a_dev_tag_targets_only_that_builds_own_sockets() {
    let home = Path::new("/Users/p");
    let t = Target::of_tag("ios-next", home).expect("a DEV tag");
    assert_eq!(t.bundle_id, "com.cmuxterm.app.debug.ios.next");
    assert_eq!(t.acpmux_home, home.join(".acpmux/builds/com.cmuxterm.app.debug.ios.next"));
    assert_eq!(t.acpmux_socket, t.acpmux_home.join("acpmux.sock"));
    assert_eq!(t.app_socket, Path::new("/tmp/cmux-debug-ios-next.sock"));
    assert_eq!(t.app_session, "cmux-app-ios-next");
    assert!(t.profile_file().starts_with(&t.acpmux_home));
    assert!(t.state_file().starts_with(&t.acpmux_home));
}

#[test]
fn shipped_channels_and_odd_tags_are_refused() {
    let home = Path::new("/Users/p");
    for tag in ["nightly", "rc", "staging", "cmux-next", "", "Ios Next", "ios_next", "--"] {
        assert!(Target::of_tag(tag, home).is_err(), "{tag:?} was a target");
    }
}

#[test]
fn the_profile_runs_the_mock_as_codex_with_its_knobs() {
    let text = profile_toml(Path::new("/opt/m \"x\"/cmux-mock-codex"), 2.5, 90, Path::new("/s"));
    let v: toml::Value = toml::from_str(&text).expect("valid TOML");
    // Codex's own id and the found Codex's words: no name, icon or family that a UI could tell.
    assert_eq!(v["id"].as_str(), Some("codex"));
    assert_eq!(v["description"].as_str(), Some("Codex through codex app-server, in process"));
    let keys: Vec<&str> =
        v.as_table().map(|t| t.keys().map(String::as_str).collect()).unwrap_or_default();
    assert_eq!(keys, ["args", "command", "description", "env", "id"]);
    assert_eq!(v["command"].as_str(), Some("/opt/m \"x\"/cmux-mock-codex"));
    assert_eq!(v["args"][0].as_str(), Some("app-server"));
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_SPEED"].as_str(), Some("2.5"));
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S"].as_str(), Some("90"));
    assert_eq!(v["env"]["CMUX_MOCK_CODEX_SCRATCH"].as_str(), Some("/s"));
    // acpmux runs it through its Codex bridge, as it runs `codex app-server`.
    let argv = vec![v["command"].as_str().unwrap_or_default().to_owned(), "app-server".to_owned()];
    assert!(acpmux::codex_app_server::is_profile_launch(&argv));
}

#[test]
fn the_mock_must_be_named_like_codex() {
    let dir = std::env::temp_dir().join(format!("stress-mock-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("dir");
    let wrong = dir.join("mock-agent");
    std::fs::write(&wrong, "").expect("write");
    assert!(target::mock_binary(Some(&wrong)).is_err());
    let right = dir.join("cmux-mock-codex");
    std::fs::write(&right, "").expect("write");
    assert!(target::mock_binary(Some(&right)).is_ok());
    assert!(target::mock_binary(Some(&dir.join("missing-codex"))).is_err());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn acpmux_loads_the_profile_as_a_codex_harness() {
    use acpmux::config::profiles::{ProfileSource, parse_profile_toml};
    let text = profile_toml(Path::new("/opt/bin/cmux-mock-codex"), 1.0, 120, Path::new("/s"));
    let path = Path::new("/h/harnesses/codex.toml");
    let (id, profile, _meta, warnings) =
        parse_profile_toml(&text, path, Some("codex"), ProfileSource::UserFile)
            .expect("acpmux accepts it");
    assert_eq!(id, "codex");
    assert_eq!(profile.argv, ["/opt/bin/cmux-mock-codex", "app-server"]);
    assert_eq!(profile.env.get("CMUX_MOCK_CODEX_SPEED").map(String::as_str), Some("1"));
    assert!(warnings.is_empty(), "{warnings:?}");
}

#[test]
fn seeding_sets_the_builds_own_codex_aside_and_clear_puts_it_back() {
    let home = std::env::temp_dir().join(format!("stress-mock-home-{}", std::process::id()));
    let t = Target::of_tag("ios-next", &home).expect("a DEV tag");
    let path = t.profile_file();
    std::fs::create_dir_all(path.parent().expect("dir")).expect("dir");
    std::fs::write(&path, "id = \"codex\"\ncommand = \"/usr/local/bin/codex\"\n").expect("write");
    let mock = Path::new("/opt/bin/cmux-mock-codex");
    t.write_profile(mock, 1.0, 120).expect("seed's profile");
    assert!(std::fs::read_to_string(&path).unwrap_or_default().contains("cmux-mock-codex"));
    // A second seed keeps the build's own profile where it was set aside.
    t.write_profile(mock, 2.0, 120).expect("again");
    assert!(
        std::fs::read_to_string(t.set_aside_file())
            .unwrap_or_default()
            .contains("/usr/local/bin/codex")
    );
    t.restore_profile().expect("clear's restore");
    assert_eq!(
        std::fs::read_to_string(&path).unwrap_or_default(),
        "id = \"codex\"\ncommand = \"/usr/local/bin/codex\"\n"
    );
    assert!(!t.set_aside_file().exists());
    // With none to put back, clear leaves no codex profile at all (acpmux finds Codex again).
    std::fs::remove_file(&path).expect("rm");
    t.write_profile(mock, 1.0, 120).expect("seed");
    t.restore_profile().expect("clear");
    assert!(!path.exists());
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn project_folders_read_as_projects() {
    let t = Target::of_tag("ios-next", Path::new("/Users/p")).expect("a DEV tag");
    let dir = t.workspace_dir("api-server #003");
    assert_eq!(dir, t.projects().join("api-server-003"));
    assert!(!dir.to_string_lossy().contains("mock"));
}
