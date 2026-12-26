use serde_json::json;

use super::*;

fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| value.to_string()).collect()
}

#[test]
fn secret_words_match_in_any_case_and_position() {
    for key in [
        "CMUX_API_TOKEN",
        "cmux_tag_password",
        "Session_Cookie",
        "AWS_SECRET",
        "MY_KEY",
        "X_AUTH",
        "GIT_CREDENTIALS",
    ] {
        assert!(names_secret(key), "{key} must count as a secret");
    }
    for key in ENV_KEYS {
        assert!(!names_secret(key), "allowlisted {key} must not count as a secret");
    }
}

#[test]
fn launch_env_keeps_only_named_keys() {
    let env = [
        ("CMUX_SOCKET_PATH", "/tmp/app.sock"),
        ("COLORTERM", "truecolor"),
        ("TERM_PROGRAM_VERSION", "1.3.2"),
        ("CMUX_API_TOKEN", "secret"),
        ("CMUX_SURFACE_ID", "surface"),
        ("PATH", "/usr/bin"),
    ]
    .map(|(key, value)| (key.to_string(), value.to_string()));
    let record = RelaunchRecord::from_launch(Some("/tmp"), None, "/bin/zsh", &env);
    assert_eq!(
        record.env,
        vec![
            ("CMUX_SOCKET_PATH".to_string(), "/tmp/app.sock".to_string()),
            ("COLORTERM".to_string(), "truecolor".to_string()),
        ]
    );
    assert_eq!(record.kind, RelaunchKind::Shell);
    assert_eq!(record.shell_path.as_deref(), Some("/bin/zsh"));
    assert_eq!(record.cwd.as_deref(), Some("/tmp"));
}

/// A restored shell keeps the locale the app gave it (#86640).
#[test]
fn launch_env_keeps_the_locale() {
    let env = [("LANG", "ko_KR.UTF-8"), ("LC_CTYPE", "en_US.UTF-8"), ("LC_TIME", "C")]
        .map(|(key, value)| (key.to_string(), value.to_string()));
    let record = RelaunchRecord::from_launch(None, None, "/bin/zsh", &env);
    assert_eq!(record.env, env);
}

/// A classic import's history belongs to whichever shell of the terminal
/// prints it first; a printed one is gone, and no other file is ever named.
#[test]
fn an_unprinted_history_file_is_kept_for_the_next_shell() {
    let root = std::env::temp_dir().join(format!("relaunch-replay-{}", std::process::id()));
    let folder = root.join("cmux-next-scrollback");
    std::fs::create_dir_all(&folder).unwrap();
    let (file, other) = (folder.join("history"), root.join("history"));
    std::fs::write(&file, "$ ls").unwrap();
    std::fs::write(&other, "$ ls").unwrap();
    let env = |path: &Path| {
        let env = [(REPLAY_FILE_KEY.to_string(), path.to_str().unwrap().to_string())];
        RelaunchRecord::from_launch(None, None, "/bin/zsh", &env).env
    };
    let kept = env(&file);
    assert_eq!(kept.len(), 1);
    assert!(env(&other).is_empty(), "only a file of the app's own folder");
    let mut registry = WorkspaceRegistry::in_memory("replay-file").unwrap();
    let record = RelaunchRecord::from_launch(None, None, "/bin/zsh", &kept);
    registry.record_terminal_relaunch("terminal", &record).unwrap();
    let read = |registry: &WorkspaceRegistry| {
        registry.terminal_relaunch_record("terminal").unwrap().unwrap().env
    };
    assert_eq!(read(&registry), kept);
    std::fs::remove_file(&file).unwrap();
    assert!(read(&registry).is_empty(), "the shell printed it");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn integration_flags_stay_a_shell_and_commands_keep_only_their_basename() {
    let shell =
        |argv: &[&str]| RelaunchRecord::from_launch(None, Some(&strings(argv)), "/bin/sh", &[]);
    let bash = shell(&["/opt/homebrew/bin/bash", "--posix"]);
    assert_eq!(
        (bash.kind, bash.shell_path.as_deref()),
        (RelaunchKind::Shell, Some("/opt/homebrew/bin/bash"))
    );
    assert_eq!(
        shell(&["/usr/local/bin/nu", "--execute", "use ghostty *"]).kind,
        RelaunchKind::Shell
    );
    for argv in [
        &["/bin/zsh", "-lc", "export X=1; make"][..],
        &["/bin/bash", "script.sh"][..],
        &["/usr/local/bin/nu", "--execute", "rm -rf /"][..],
        &["/usr/bin/python3", "-m", "http.server"][..],
    ] {
        let record = shell(argv);
        assert_eq!(record.kind, RelaunchKind::Command, "{argv:?}");
        assert_eq!(record.shell_path, None);
        let expected = Path::new(argv[0]).file_name().unwrap().to_str().unwrap();
        assert_eq!(record.program.as_deref(), Some(expected));
    }
}

#[test]
fn a_relative_launch_directory_is_not_recorded() {
    let record = RelaunchRecord::from_launch(Some("relative/dir"), None, "/bin/sh", &[]);
    assert_eq!(record.cwd, None);
}

#[test]
fn replay_drops_a_gone_directory_and_a_term_without_its_terminfo() {
    let tab = json!({
        "cwd": "/nonexistent/relaunch-replay",
        "relaunch": {"env": {
            "TERM": "xterm-ghostty", "TERMINFO": "/nonexistent/terminfo",
            "COLORTERM": "truecolor", "TERM_PROGRAM_VERSION": "1.3.2", "CMUX_API_TOKEN": "secret",
        }},
    });
    let (cwd, env) = replay(&tab);
    assert_eq!(cwd, None);
    assert_eq!(env, vec![("COLORTERM".to_string(), "truecolor".to_string())]);

    let tab = json!({"cwd": "/tmp", "relaunch": {"env": {"TERM": "xterm-256color"}}});
    let (cwd, env) = replay(&tab);
    assert_eq!(cwd.as_deref(), Some("/tmp"));
    assert_eq!(env, vec![("TERM".to_string(), "xterm-256color".to_string())]);
}

/// https://github.com/manaflow-ai/cmux/issues/55601: a stored launcher reads
/// back for the resume, filtered again as on write.
#[test]
fn a_stored_agent_launcher_reads_back_filtered() {
    let record = serde_json::json!({
        "harness": "claude",
        "session_id": "abc-123",
        "args": ["--dangerously-skip-permissions"],
        "wrapper": ["sr2"],
    });
    let launch = stored_agent_launch(&record).unwrap();
    assert_eq!(launch.wrapper, vec!["sr2".to_string()]);
    assert_eq!(launch.args, vec!["--dangerously-skip-permissions".to_string()]);
    for wrapper in [
        serde_json::json!(["node"]),
        serde_json::json!(["sr2", "--api-key=sk-ant-abcdefghijklmnopqrst"]),
        serde_json::json!(["sr2\nrm -rf ~"]),
        serde_json::json!([1]),
    ] {
        let mut record = record.clone();
        record["wrapper"] = wrapper.clone();
        assert!(stored_agent_launch(&record).unwrap().wrapper.is_empty(), "{wrapper}");
    }
    let mut older = record;
    older.as_object_mut().unwrap().remove("wrapper");
    assert!(stored_agent_launch(&older).unwrap().wrapper.is_empty(), "a record from before");
}
