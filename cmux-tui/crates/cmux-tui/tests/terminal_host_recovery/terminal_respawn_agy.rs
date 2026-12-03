//! Antigravity (`agy`) after a reboot (a1420, 2026-12-02): the automatic
//! restart resumed claude, codex and muse, but an agy session came back as a
//! bare shell. Now an agy session its hooks reported resumes in its original
//! tab with `agy --conversation <id>`, on the model and effort its
//! conversation last ran (`agy_model::last_model_of`, the label agy keeps in
//! `conversations/<id>.db`) and with the permission flag it started with:
//! a resume without `--model` would take agy's global default, which any
//! other session's `/model` pick rewrites.

use super::*;

const AGY_SESSION: &str = "a12907f0-4506-48bd-abec-f72c05ac2b51";

/// A protobuf varint.
fn varint(mut value: usize) -> Vec<u8> {
    let mut bytes = Vec::new();
    while value >= 0x80 {
        bytes.push(u8::try_from(value & 0x7f).unwrap() | 0x80);
        value >>= 7;
    }
    bytes.push(u8::try_from(value).unwrap());
    bytes
}

/// One protobuf length-delimited field.
fn field(number: usize, value: &[u8]) -> Vec<u8> {
    let mut bytes = varint((number << 3) | 2);
    bytes.extend(varint(value.len()));
    bytes.extend_from_slice(value);
    bytes
}

/// `home`'s agy conversation file for [`AGY_SESSION`]: an older turn on
/// `older` and the newest on `newest` (`gen_metadata`, label at field 1.21).
fn write_conversation(home: &Path, older: &str, newest: &str) {
    let dir = home.join(".gemini/antigravity-cli/conversations");
    fs::create_dir_all(&dir).unwrap();
    let db = rusqlite::Connection::open(dir.join(format!("{AGY_SESSION}.db"))).unwrap();
    db.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)", []).unwrap();
    for (idx, label) in [(1, older), (2, newest)] {
        let mut inner = field(19, b"gemini-4-neon");
        inner.extend(field(21, label.as_bytes()));
        db.execute(
            "INSERT INTO gen_metadata (idx, data) VALUES (?1, ?2)",
            rusqlite::params![idx, field(1, &inner)],
        )
        .unwrap();
    }
    // agy's global default is another session's last pick.
    let settings = home.join(".gemini/antigravity-cli/settings.json");
    fs::write(settings, r#"{"model": "Claude Opus 5.5 (Medium)"}"#).unwrap();
}

#[cfg(unix)]
#[test]
fn a_respawned_terminal_resumes_its_agy_session_on_its_own_model() {
    use std::os::unix::fs::PermissionsExt as _;
    let _exclusive = exclusive_process_test();
    let mut harness = RecoveryHarness::start_unstarted("respawn-agy");
    let home = harness.dir.join("agy-home");
    write_conversation(&home, "Gemini 4 Carbon (Low)", "Gemini 4 Neon (High)");
    let bin_dir = harness.dir.join("agent-bin");
    fs::create_dir_all(&bin_dir).expect("agent bin dir");
    let path = std::env::var("PATH").unwrap_or_default();
    harness.extra_env.extend([
        ("PATH".to_string(), format!("{}:{path}", bin_dir.display())),
        ("HOME".to_string(), home.display().to_string()),
    ]);
    harness.restart();
    let name = "agy";
    let (terminal_id, incarnation, surface) = start_default_shell(&harness, name);
    let public_id = tab_named(&harness, name)["terminal_resource_id"]
        .as_str()
        .expect("tab has no public terminal id")
        .to_string();
    // An `agy` that reports its session start as its hook does and keeps
    // running; `agy --conversation <id> ...` prints what it got.
    let agy = format!(
        "#!/bin/sh\n\
         case \" $* \" in *' --conversation '*) echo \"resumed:$*\"; exec sleep 600;; esac\n\
         printf '%s\\n' '{{\"conversation_id\":\"{AGY_SESSION}\"}}' | CMUX_TUI_SOCKET='{socket}' \
         CMUX_TUI_TERMINAL_ID='{public_id}' '{bin}' __agent-hook antigravity SessionStart\n\
         echo agy-running\n\
         sleep 600\n",
        socket = harness.socket.display(),
        bin = bin(),
    );
    let agy_path = bin_dir.join("agy");
    fs::write(&agy_path, agy).expect("write agy");
    fs::set_permissions(&agy_path, fs::Permissions::from_mode(0o755)).expect("chmod");
    send_line(&harness.socket, surface, "agy --dangerously-skip-permissions");
    wait_for_screen(&harness.socket, surface, "agy-running");
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let agents = request(&harness.socket, serde_json::json!({"cmd":"list-agents"}));
        let claimed = agents["agents"].as_array().into_iter().flatten().any(|agent| {
            agent["surface"].as_u64() == Some(surface) && agent["agent"] == "antigravity"
        });
        if claimed {
            break;
        }
        assert!(Instant::now() < deadline, "the hook never reached the terminal: {agents}");
        std::thread::sleep(Duration::from_millis(50));
    }

    kill_current_shell_and_host(&harness, &terminal_id);
    wait_for_respawn(&harness, &terminal_id, &incarnation);
    let after = tab_named(&harness, name)["surface"].as_u64().expect("surface");
    let compact = |text: &str| text.split_whitespace().collect::<String>();
    let expected = format!(
        "resumed:--conversation{AGY_SESSION}--modelGemini4Neon(High)--dangerously-skip-permissions"
    );
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    while !compact(&screen(&harness, after)).contains(&expected) {
        assert!(
            Instant::now() < deadline,
            "agy did not resume on its own model: {}",
            screen(&harness, after)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    let lines = wait_for_respawn_lines(&harness, &terminal_id, 1);
    assert_eq!(lines.first().map(|line| line["prefilled"].clone()), Some("harness".into()));
    // The same tab, not a new one.
    assert_eq!(tab_named(&harness, name)["terminal_id"], terminal_id.as_str());
}
