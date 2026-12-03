//! The offer to turn on an agent CLI's hooks (`agent-resume-offer`,
//! cmux-tui-core mux/agent_resume_offer.rs): a shell that starts a known
//! agent CLI without cmux's hooks makes the daemon tell the app, which shows
//! one toast for that CLI. Each script plays a shell: its prompt, the typed
//! line as input cells (OSC 133 `B`) and the command start (`C`). The app's
//! view is the daemon's event stream; an offer that must not come is shown
//! absent by a later command's offer arriving first.

use super::*;

/// A daemon with its own HOME (the agents' hook files) and settings file.
fn offer_harness(name: &str, settings: &str) -> (RecoveryHarness, PathBuf) {
    let mut harness = RecoveryHarness::start_unstarted(name);
    let home = harness.dir.join("home");
    fs::create_dir_all(&home).expect("home");
    let config = harness.dir.join("cmux-next.json");
    fs::write(&config, settings).expect("write settings");
    harness.extra_env.extend([
        ("HOME".to_string(), home.display().to_string()),
        ("CMUX_NEXT_CONFIG_FILE".to_string(), config.display().to_string()),
    ]);
    harness.restart();
    (harness, home)
}

/// The script of a shell that runs each of `commands` in turn, then waits.
fn shell_script(commands: &[&str]) -> String {
    let mut script = String::new();
    for command in commands {
        script.push_str(&format!(
            "printf '\\033]133;A\\007$ \\033]133;B\\007{command}\\r\\n\\033]133;C\\007'; \
             printf '\\033]133;D;0\\007'; "
        ));
    }
    script.push_str("printf 'all-started\\r\\n'; sleep 600");
    script
}

/// Runs `commands` in one terminal and returns the first `agent-resume-offer`
/// event, read on the app's event stream.
fn first_offer(harness: &RecoveryHarness, name: &str, commands: &[&str]) -> serde_json::Value {
    let stream = transport::connect(&harness.socket).unwrap();
    let mut writer = stream.try_clone_box().unwrap();
    let mut reader = BufReader::new(stream);
    writeln!(writer, "{}", serde_json::json!({"id": 1, "cmd": "subscribe"})).unwrap();
    let (events, received) = mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        while reader.read_line(&mut line).is_ok_and(|read| read > 0) {
            let _ = events.send(std::mem::take(&mut line));
        }
    });
    let created = request(
        &harness.socket,
        serde_json::json!({
            "id": 2,
            "cmd": "run",
            "argv": ["/bin/sh", "-c", shell_script(commands)],
            "new_workspace": true,
            "name": name,
            "cols": 80,
            "rows": 12,
        }),
    );
    let surface = created["surface"].as_u64().unwrap();
    assert!(wait_for_screen(&harness.socket, surface, "all-started").contains("all-started"));
    let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let line = received.recv_timeout(left).expect("no agent-resume-offer event");
        let event: serde_json::Value = serde_json::from_str(&line).unwrap_or_default();
        if event["event"] == "agent-resume-offer" {
            assert_eq!(event["terminal_id"], created["terminal_id"], "{event}");
            return event;
        }
    }
}

#[test]
fn an_agent_without_hooks_is_offered_and_claude_never() {
    let _exclusive = exclusive_process_test();
    let (harness, _) = offer_harness("agent-resume-offer", "{}");
    // Claude Code's shim hooks every session; `ls` is no agent.
    let offer = first_offer(&harness, "agent-resume-offer", &["claude", "ls -la", "agy --chat"]);
    assert_eq!(offer["agent"], "antigravity", "{offer}");
    assert_eq!(offer["name"], "Antigravity", "{offer}");
}

#[test]
fn never_and_dont_ask_are_kept_per_agent() {
    let _exclusive = exclusive_process_test();
    let settings = r#"{"sessions": {"agentResumeNeverAsk": ["antigravity"]}}"#;
    let (harness, _) = offer_harness("agent-resume-never", settings);
    let offer = first_offer(&harness, "agent-resume-never", &["agy", "FOO=1 opencode"]);
    assert_eq!(offer["agent"], "opencode", "Never for Antigravity holds: {offer}");
}

#[test]
fn an_agent_whose_hooks_are_on_is_not_offered() {
    let _exclusive = exclusive_process_test();
    let (harness, home) = offer_harness("agent-resume-installed", "{}");
    let hooks = home.join(".gemini/config/hooks.json");
    fs::create_dir_all(hooks.parent().unwrap()).unwrap();
    fs::write(&hooks, r#"{"cmux": {}}"#).unwrap();
    let offer = first_offer(&harness, "agent-resume-installed", &["agy", "amp"]);
    assert_eq!(offer["agent"], "amp", "Antigravity's hooks are on: {offer}");
}

#[test]
fn dont_ask_for_any_agent_offers_nothing() {
    let _exclusive = exclusive_process_test();
    let settings = r#"{"sessions": {"askAgentResume": false}}"#;
    let (harness, _) = offer_harness("agent-resume-off", settings);
    let stream = transport::connect(&harness.socket).unwrap();
    let mut writer = stream.try_clone_box().unwrap();
    let mut reader = BufReader::new(stream);
    writeln!(writer, "{}", serde_json::json!({"id": 1, "cmd": "subscribe"})).unwrap();
    let (events, received) = mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        while reader.read_line(&mut line).is_ok_and(|read| read > 0) {
            let _ = events.send(std::mem::take(&mut line));
        }
    });
    let created = request(
        &harness.socket,
        serde_json::json!({
            "id": 2, "cmd": "run", "argv": ["/bin/sh", "-c", shell_script(&["agy", "opencode"])],
            "new_workspace": true, "name": "agent-resume-off", "cols": 80, "rows": 12,
        }),
    );
    let surface = created["surface"].as_u64().unwrap();
    assert!(wait_for_screen(&harness.socket, surface, "all-started").contains("all-started"));
    // With every offer off there is no later offer to wait for: any offer
    // would follow the commands within the publisher's next pass.
    let deadline = Instant::now() + Duration::from_secs(3);
    while let Ok(line) = received.recv_timeout(deadline.saturating_duration_since(Instant::now()))
    {
        assert!(!line.contains("agent-resume-offer"), "Don't ask for any agent holds: {line}");
    }
}
