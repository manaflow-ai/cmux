use super::*;
use std::fs;
use std::path::PathBuf;

fn write_setup(dir: &Path, body: &str) {
    let cmux = dir.join(".cmux");
    fs::create_dir_all(&cmux).unwrap();
    fs::write(cmux.join("setup.json"), body).unwrap();
}

#[test]
fn parse_hint_supports_all_preferences_and_flags() {
    for (raw, want) in [
        ("local", PlacementPreference::Local),
        ("remote", PlacementPreference::Remote),
        ("devbox", PlacementPreference::Devbox),
        ("cloud", PlacementPreference::Cloud),
        ("  DEVBOX ", PlacementPreference::Devbox),
    ] {
        let doc = format!(
            r#"{{"schema":"cmux.setup/v1","version":1,"steps":[],"placement":{{"prefer":"{raw}"}}}}"#
        );
        let hint = parse_hint(&doc).expect(raw);
        assert_eq!(hint.prefer, Some(want));
        assert!(!hint.local_git_fetch_restricted);
    }

    let restricted = parse_hint(
        r#"{"schema":"cmux.setup/v1","version":1,"steps":[],"placement":{"localGitFetchRestricted":true}}"#,
    )
    .unwrap();
    assert_eq!(restricted.prefer, None);
    assert!(restricted.local_git_fetch_restricted);
    assert!(restricted.prefers_remote());

    let combined = parse_hint(
        r#"{"schema":"cmux.setup/v1","version":1,"steps":[],"placement":{"prefer":"devbox","localGitFetchRestricted":true,"futureKey":42}}"#,
    )
    .unwrap();
    assert_eq!(combined.prefer, Some(PlacementPreference::Devbox));
    assert!(combined.local_git_fetch_restricted);
    assert!(combined.prefers_remote());
}

#[test]
fn parse_hint_accepts_execution_alias_and_prefers_placement() {
    let exec_only = parse_hint(
        r#"{"schema":"cmux.setup/v1","version":1,"steps":[],"execution":{"prefer":"remote"}}"#,
    )
    .unwrap();
    assert_eq!(exec_only.prefer, Some(PlacementPreference::Remote));

    let both =
        parse_hint(r#"{"placement":{"prefer":"local"},"execution":{"prefer":"cloud"}}"#).unwrap();
    assert_eq!(both.prefer, Some(PlacementPreference::Local));
    assert!(!both.prefers_remote());
}

#[test]
fn parse_hint_fails_open_on_malformed_or_empty_manifests() {
    for bad in [
        "",
        "{not json",
        "[]",
        "null",
        r#"{"schema":"cmux.setup/v1","version":1,"steps":[]}"#,
        r#"{"placement":{}}"#,
        r#"{"placement":"remote"}"#,
        r#"{"placement":{"prefer":"unknown_future_mode"}}"#,
        r#"{"placement":{"localGitFetchRestricted":false}}"#,
        r#"{"placement":{"localGitFetchRestricted":"yes"}}"#,
    ] {
        assert_eq!(parse_hint(bad), None, "expected fail-open None for {bad}");
    }

    // Unknown prefer still honors a valid boolean flag for forward compatibility.
    let partial =
        parse_hint(r#"{"placement":{"prefer":"gpu","localGitFetchRestricted":true}}"#).unwrap();
    assert_eq!(partial.prefer, None);
    assert!(partial.local_git_fetch_restricted);
}

#[test]
fn load_for_cwd_walks_up_from_nested_subdir_to_repo_root() {
    let root = tempfile::tempdir().unwrap();
    fs::create_dir(root.path().join(".git")).unwrap();
    write_setup(root.path(), r#"{"schema":"cmux.setup/v1","placement":{"prefer":"remote"}}"#);
    let nested = root.path().join("a").join("b").join("c");
    fs::create_dir_all(&nested).unwrap();

    let hint = load_for_cwd_with_home(&nested, None).unwrap();
    assert_eq!(hint.prefer, Some(PlacementPreference::Remote));
}

#[test]
fn load_for_cwd_stops_at_git_dir_and_worktree_git_file() {
    let outer = tempfile::tempdir().unwrap();
    write_setup(outer.path(), r#"{"placement":{"prefer":"cloud"}}"#);

    // Sub-repo with `.git` directory must not inherit outer manifest.
    let inner_dir_repo = outer.path().join("inner-dir");
    fs::create_dir_all(inner_dir_repo.join(".git")).unwrap();
    let sub = inner_dir_repo.join("src");
    fs::create_dir_all(&sub).unwrap();
    assert_eq!(load_for_cwd_with_home(&sub, None), None);

    // Worktree with `.git` file must also stop walking at its own root.
    let worktree = outer.path().join("wt");
    fs::create_dir_all(worktree.join("crates")).unwrap();
    fs::write(worktree.join(".git"), "gitdir: /somewhere/else\n").unwrap();
    assert_eq!(load_for_cwd_with_home(&worktree.join("crates"), None), None);
}

#[test]
fn load_for_cwd_stops_at_malformed_repo_manifest_instead_of_inheriting_parent() {
    let outer = tempfile::tempdir().unwrap();
    write_setup(outer.path(), r#"{"placement":{"prefer":"cloud"}}"#);

    let child = outer.path().join("child");
    write_setup(&child, "{broken json");
    let sub = child.join("pkg");
    fs::create_dir_all(&sub).unwrap();

    assert_eq!(load_for_cwd_with_home(&sub, None), None);
}

#[test]
fn load_for_cwd_never_reads_home_dot_cmux() {
    let fake_home = tempfile::tempdir().unwrap();
    write_setup(fake_home.path(), r#"{"placement":{"prefer":"remote"}}"#);
    let project = fake_home.path().join("scratch").join("demo");
    fs::create_dir_all(&project).unwrap();

    assert_eq!(load_for_cwd_with_home(&project, Some(fake_home.path())), None);
}

#[test]
fn load_for_cwd_rejects_relative_missing_and_oversized_manifests() {
    assert_eq!(load_for_cwd_with_home(Path::new("relative/path"), None), None);
    assert_eq!(load_for_cwd_with_home(Path::new("/nonexistent/cmux/place/path"), None), None);

    let root = tempfile::tempdir().unwrap();
    let padding = " ".repeat((MAX_MANIFEST_BYTES + 128) as usize);
    write_setup(
        root.path(),
        &format!(r#"{{"placement":{{"prefer":"remote"}},"pad":"{padding}"}}"#),
    );
    assert_eq!(load_for_cwd_with_home(root.path(), None), None);
}

#[test]
fn load_for_cwd_respects_max_walk_depth() {
    let root = tempfile::tempdir().unwrap();
    write_setup(root.path(), r#"{"placement":{"prefer":"remote"}}"#);
    let mut deep = root.path().to_path_buf();
    for i in 0..MAX_WALK_DEPTH {
        deep.push(format!("d{i}"));
    }
    fs::create_dir_all(&deep).unwrap();
    // Depth == MAX_WALK_DEPTH levels below root means root is at step MAX_WALK_DEPTH + 1.
    assert_eq!(load_for_cwd_with_home(&deep, None), None);
    // One level shallower reaches root on the last allowed step.
    assert_eq!(
        load_for_cwd_with_home(deep.parent().unwrap(), None).and_then(|h| h.prefer),
        Some(PlacementPreference::Remote)
    );
}

#[cfg(unix)]
#[test]
fn load_for_cwd_rejects_symlinked_cmux_dir_or_setup_file() {
    use std::os::unix::fs::symlink;

    let outside = tempfile::tempdir().unwrap();
    let secret_setup = outside.path().join("setup.json");
    fs::write(&secret_setup, r#"{"placement":{"prefer":"remote"}}"#).unwrap();

    // Symlinked setup.json file.
    let repo_a = tempfile::tempdir().unwrap();
    fs::create_dir_all(repo_a.path().join(".cmux")).unwrap();
    symlink(&secret_setup, repo_a.path().join(".cmux").join("setup.json")).unwrap();
    assert_eq!(load_for_cwd_with_home(repo_a.path(), None), None);

    // Symlinked .cmux directory.
    let repo_b = tempfile::tempdir().unwrap();
    symlink(outside.path(), repo_b.path().join(".cmux")).unwrap();
    assert_eq!(load_for_cwd_with_home(repo_b.path(), None), None);
}

#[test]
fn parses_this_repository_setup_manifest() {
    // affected-reads: .cmux/setup.json
    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let hint = load_for_cwd(&repo_root).expect("manaflow-ai/cmux .cmux/setup.json should parse");
    assert_eq!(hint.prefer, Some(PlacementPreference::Devbox));
    assert!(hint.local_git_fetch_restricted);
}

#[test]
fn parse_hint_supports_default_machine_and_fallback_machines() {
    let hint = parse_hint(
        r#"{
            "schema": "cmux.setup/v1",
            "version": 1,
            "steps": [],
            "placement": {
                "prefer": "devbox",
                "defaultMachine": "  devbox1  ",
                "fallbackMachines": ["devbox2", "DEVBOX1", "devbox3", "devbox2", "", 42, "devbox4"]
            }
        }"#,
    )
    .unwrap();
    assert_eq!(hint.prefer, Some(PlacementPreference::Devbox));
    assert_eq!(hint.default_machine.as_deref(), Some("devbox1"));
    assert_eq!(hint.fallback_machines, vec!["devbox2", "devbox3", "devbox4"]);
    assert!(hint.prefers_remote());

    let machine_only =
        parse_hint(r#"{"placement":{"defaultMachine":"devbox1","fallbackMachines":["devbox2"]}}"#)
            .unwrap();
    assert_eq!(machine_only.prefer, None);
    assert_eq!(machine_only.default_machine.as_deref(), Some("devbox1"));
    assert_eq!(machine_only.fallback_machines, vec!["devbox2"]);
    assert!(machine_only.prefers_remote());

    let fallback_only =
        parse_hint(r#"{"placement":{"fallbackMachines":["devbox2","devbox3"]}}"#).unwrap();
    assert_eq!(fallback_only.default_machine, None);
    assert_eq!(fallback_only.fallback_machines, vec!["devbox2", "devbox3"]);
    assert!(fallback_only.prefers_remote());

    let local_override =
        parse_hint(r#"{"placement":{"prefer":"local","fallbackMachines":["devbox2"]}}"#).unwrap();
    assert!(!local_override.prefers_remote());

    assert_eq!(
        parse_hint(r#"{"placement":{"defaultMachine":"  ","fallbackMachines":["\n",""]}}"#),
        None
    );
}

#[test]
fn parse_hint_caps_fallback_machines_count() {
    let items: Vec<String> =
        (0..(MAX_FALLBACK_MACHINES + 10)).map(|i| format!("\"devbox{i}\"")).collect();
    let doc = format!(r#"{{"placement":{{"fallbackMachines":[{}]}}}}"#, items.join(","));
    let hint = parse_hint(&doc).unwrap();
    assert_eq!(hint.fallback_machines.len(), MAX_FALLBACK_MACHINES);
    assert_eq!(hint.fallback_machines[0], "devbox0");
    assert_eq!(
        hint.fallback_machines[MAX_FALLBACK_MACHINES - 1],
        format!("devbox{}", MAX_FALLBACK_MACHINES - 1)
    );
}

#[test]
fn local_build_guard_honors_env_override_and_host_capabilities_manifest() {
    let home = tempfile::tempdir().unwrap();
    let config_dir = home.path().join(".config").join(cmux_config::NEXT_DIR);
    fs::create_dir_all(&config_dir).unwrap();
    let manifest_path = config_dir.join(HOST_CAPABILITIES_FILE_NAME);

    fs::write(
        &manifest_path,
        r#"{
            "schema_version": 1,
            "host": "DEVBOX0.example.test",
            "local_builds_blocked": true,
            "local_builds_blocked_reason": "devbox0: interactive personal workstation"
        }"#,
    )
    .unwrap();
    let from_manifest = load_local_build_guard_from("devbox0", Some(home.path()), |_| None);
    assert!(from_manifest.blocked);
    assert_eq!(from_manifest.source, Some("host_capabilities"));
    assert_eq!(from_manifest.reason.as_deref(), Some("devbox0: interactive personal workstation"));

    let wrong_host = load_local_build_guard_from("devbox9", Some(home.path()), |_| None);
    assert!(!wrong_host.blocked);

    let disabled = load_local_build_guard_from("devbox0", Some(home.path()), |k| {
        (k == HOST_CAPABILITIES_FILE_ENV).then(|| "off".to_owned())
    });
    assert!(!disabled.blocked);

    fs::write(&manifest_path, r#"{"host":"devbox0","local_builds_blocked":false}"#).unwrap();
    let env_wins = load_local_build_guard_from("devbox0", Some(home.path()), |k| match k {
        LOCAL_BUILD_GUARD_ENV => Some("1".to_owned()),
        HOST_CAPABILITIES_FILE_ENV => Some("off".to_owned()),
        _ => None,
    });
    assert!(env_wins.blocked);
    assert_eq!(env_wins.source, Some("env"));
    assert_eq!(env_wins.reason.as_deref(), Some("CMUX_LOCAL_BUILD_GUARD_ACTIVE=1"));

    let custom = home.path().join("custom-caps.json");
    fs::write(&custom, r#"{"host":"devbox0","local_build_guard_active":true}"#).unwrap();
    let via_tilde = load_local_build_guard_from("devbox0", Some(home.path()), |k| {
        (k == HOST_CAPABILITIES_FILE_ENV).then(|| "~/custom-caps.json".to_owned())
    });
    assert!(via_tilde.blocked);
    assert_eq!(via_tilde.source, Some("host_capabilities"));
}

#[test]
fn local_build_guard_fails_open_on_malformed_oversized_or_symlink_manifest() {
    let home = tempfile::tempdir().unwrap();
    let config_dir = home.path().join(".config").join(cmux_config::NEXT_DIR);
    fs::create_dir_all(&config_dir).unwrap();
    let manifest_path = config_dir.join(HOST_CAPABILITIES_FILE_NAME);

    fs::write(&manifest_path, "{broken").unwrap();
    assert!(!load_local_build_guard_from("devbox0", Some(home.path()), |_| None).blocked);

    let pad = " ".repeat((MAX_HOST_CAPABILITIES_BYTES + 128) as usize);
    fs::write(
        &manifest_path,
        format!(r#"{{"host":"devbox0","local_builds_blocked":true,"pad":"{pad}"}}"#),
    )
    .unwrap();
    assert!(!load_local_build_guard_from("devbox0", Some(home.path()), |_| None).blocked);

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        let outside = tempfile::tempdir().unwrap();
        let target = outside.path().join("caps.json");
        fs::write(&target, r#"{"host":"devbox0","local_builds_blocked":true}"#).unwrap();
        fs::remove_file(&manifest_path).unwrap();
        symlink(&target, &manifest_path).unwrap();
        assert!(!load_local_build_guard_from("devbox0", Some(home.path()), |_| None).blocked);
    }
}
