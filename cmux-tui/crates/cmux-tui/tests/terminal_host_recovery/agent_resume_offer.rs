//! The offer to turn on an agent CLI's hooks (`agent-resume-offer`,
//! cmux-tui-core mux/agent_resume_offer.rs): a shell that starts a known
//! agent CLI without cmux's hooks makes the daemon tell the app, which shows
//! one toast for that CLI. Each script plays a shell: its prompt, the typed
//! line as input cells (OSC 133 `B`), the command start (`C`), the command's
//! output and its end, then it waits for a line before the next command, so
//! each command start reaches the daemon on its own, as a person's commands
//! do. The app's view is the daemon's event stream: the offers are queued in
//! command order, so an offer that must not come is shown absent by a later
//! command's offer arriving first.

use super::*;

/// A daemon with its own HOME (the agents' hook files) and settings file.
fn offer_harness(name: &str, settings: &str) -> (RecoveryHarness, PathBuf, PathBuf) {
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
    (harness, home, config)
}

/// A step that rings the bell instead of running a command: the daemon's
/// terminal publisher handles a terminal's command starts and bells in output
/// order, so once the bell's notification is listed, every command before it
/// was weighed for an offer.
const BELL: &str = "\u{7}";

/// The script of a shell that runs each of `commands` in turn: command `i`
/// prints `ran-i` and ends, and the next one starts after a line is sent.
/// A [`BELL`] step prints `ran-i` with the bell and no shell marks.
fn shell_script(commands: &[&str]) -> String {
    let mut script = String::new();
    for (index, command) in commands.iter().enumerate() {
        if index > 0 {
            script.push_str("read step; ");
        }
        if *command == BELL {
            script.push_str(&format!("printf '\\aran-{index}\\r\\n'; "));
            continue;
        }
        script.push_str(&format!(
            "printf '\\033]133;A\\007$ \\033]133;B\\007{command}\\r\\n\\033]133;C\\007ran-{index}\\r\\n\\033]133;D;0\\007'; "
        ));
    }
    script.push_str("sleep 600");
    script
}

/// One terminal running a scripted shell, and the app's event stream.
struct OfferShell<'h> {
    harness: &'h RecoveryHarness,
    surface: u64,
    events: mpsc::Receiver<String>,
    ran: usize,
}

impl<'h> OfferShell<'h> {
    /// Subscribes, then starts the shell; its first command has run on return.
    fn start(harness: &'h RecoveryHarness, name: &str, commands: &[&str]) -> Self {
        let stream = transport::connect(&harness.socket).unwrap();
        let mut writer = stream.try_clone_box().unwrap();
        let mut reader = BufReader::new(stream);
        writeln!(writer, "{}", serde_json::json!({"id": 1, "cmd": "subscribe"})).unwrap();
        let (sender, events) = mpsc::channel();
        std::thread::spawn(move || {
            let _writer = writer;
            let mut line = String::new();
            while reader.read_line(&mut line).is_ok_and(|read| read > 0) {
                let _ = sender.send(std::mem::take(&mut line));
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
        assert!(wait_for_screen(&harness.socket, surface, "ran-0").contains("ran-0"));
        Self { harness, surface, events, ran: 0 }
    }

    /// Runs the next command and waits until the daemon read its output.
    fn run_next(&mut self) {
        self.ran += 1;
        request(
            &self.harness.socket,
            serde_json::json!({"id": 3, "cmd": "send", "surface": self.surface, "text": "\n"}),
        );
        let marker = format!("ran-{}", self.ran);
        assert!(wait_for_screen(&self.harness.socket, self.surface, &marker).contains(&marker));
    }

    /// Runs the next step, a [`BELL`], and waits until the daemon listed its
    /// notification: every command before it was weighed for an offer.
    fn ring(&mut self) {
        self.run_next();
        let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
        for round in 0.. {
            let listed = resource_request(
                &self.harness.socket,
                &format!("offer-bell-{round}"),
                "notification.list",
                serde_json::json!({"machine": "current", "session": "current"}),
                None,
            );
            if listed.as_array().is_some_and(|all| all.iter().any(|n| n["title"] == "Bell")) {
                return;
            }
            assert!(Instant::now() < deadline, "the bell posted no notification");
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// Runs every command left, then returns the first offer the app heard.
    fn first_offer(&mut self, commands: usize) -> serde_json::Value {
        while self.ran + 1 < commands {
            self.run_next();
        }
        let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let line = self.events.recv_timeout(left).expect("no agent-resume-offer event");
            let event: serde_json::Value = serde_json::from_str(&line).unwrap_or_default();
            if event["event"] == "agent-resume-offer" {
                assert_eq!(event["surface"], self.surface, "{event}");
                assert!(
                    event["terminal_id"].as_str().is_some_and(|id| id.starts_with("term_")),
                    "{event}"
                );
                return event;
            }
        }
    }
}

#[test]
fn an_agent_without_hooks_is_offered_and_claude_never() {
    let _exclusive = exclusive_process_test();
    let (harness, _, _) = offer_harness("agent-resume-offer", "{}");
    // Claude Code's shim hooks every session; `ls` is no agent.
    let commands = ["claude", "ls -la", "agy --chat"];
    let offer =
        OfferShell::start(&harness, "agent-resume-offer", &commands).first_offer(commands.len());
    assert_eq!(offer["agent"], "antigravity", "{offer}");
    assert_eq!(offer["name"], "Antigravity", "{offer}");
}

#[test]
fn never_is_kept_per_agent() {
    let _exclusive = exclusive_process_test();
    let settings = r#"{"sessions": {"agentResumeNeverAsk": ["antigravity"]}}"#;
    let (harness, _, _) = offer_harness("agent-resume-never", settings);
    let commands = ["agy", "FOO=1 opencode"];
    let offer =
        OfferShell::start(&harness, "agent-resume-never", &commands).first_offer(commands.len());
    assert_eq!(offer["agent"], "opencode", "Never for Antigravity holds: {offer}");
}

#[test]
fn an_agent_whose_hooks_are_on_is_not_offered() {
    let _exclusive = exclusive_process_test();
    let (harness, home, _) = offer_harness("agent-resume-installed", "{}");
    let hooks = home.join(".gemini/config/hooks.json");
    fs::create_dir_all(hooks.parent().unwrap()).unwrap();
    fs::write(&hooks, r#"{"cmux": {}}"#).unwrap();
    let commands = ["agy", "amp"];
    let offer = OfferShell::start(&harness, "agent-resume-installed", &commands)
        .first_offer(commands.len());
    assert_eq!(offer["agent"], "amp", "Antigravity's hooks are on: {offer}");
}

#[test]
fn dont_ask_for_any_agent_offers_nothing_until_turned_back_on() {
    let _exclusive = exclusive_process_test();
    let (harness, _, config) =
        offer_harness("agent-resume-off", r#"{"sessions": {"askAgentResume": false}}"#);
    let commands = ["agy", BELL, "opencode"];
    let mut shell = OfferShell::start(&harness, "agent-resume-off", &commands);
    // The daemon reads the choice when it weighs a command start: Antigravity
    // was weighed while every offer was off (the bell after it was listed),
    // OpenCode after the person turned it back on.
    shell.ring();
    fs::write(&config, r#"{"sessions": {"askAgentResume": true}}"#).unwrap();
    let offer = shell.first_offer(commands.len());
    assert_eq!(offer["agent"], "opencode", "Don't ask for any agent held for agy: {offer}");
}
