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
    let mut harness = respawn_harness_unstarted("respawn-agy");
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

/// The agent record the relaunch store keeps for internal terminal
/// `terminal_id` (`terminal_relaunch.agent_json`), read from the registry.
fn relaunch_agent(harness: &RecoveryHarness, terminal_id: &str) -> Option<String> {
    let registry = walk_files(&harness.state)
        .into_iter()
        .find(|path| path.file_name().is_some_and(|name| name == "workspace-registry.sqlite3"))
        .expect("workspace registry");
    let connection = rusqlite::Connection::open_with_flags(
        &registry,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .unwrap();
    connection
        .query_row(
            "SELECT agent_json FROM terminal_relaunch WHERE terminal_id = ?1",
            [terminal_id],
            |row| row.get::<_, Option<String>>(0),
        )
        .unwrap_or(None)
}

/// Waits until the relaunch record's agent of `terminal_id` satisfies `done`.
fn wait_for_relaunch_agent(
    harness: &RecoveryHarness,
    terminal_id: &str,
    what: &str,
    done: impl Fn(Option<&str>) -> bool,
) {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(20));
    loop {
        let agent = relaunch_agent(harness, terminal_id);
        if done(agent.as_deref()) {
            return;
        }
        if Instant::now() >= deadline {
            let terminals = resource_request(
                &harness.socket,
                "agy-hookless-terminals",
                "terminal.list",
                serde_json::json!({"machine":"current","session":"current"}),
                None,
            );
            let extras = terminals
                .as_array()
                .into_iter()
                .flatten()
                .map(|terminal| terminal["extra"].clone())
                .collect::<Vec<_>>();
            panic!("{what}: the relaunch record holds {agent:?}; terminals: {extras:?}");
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// An `agy` with no hooks: it reports nothing to cmux. It holds its
/// conversation's presence lock open the way agy 1.5 does
/// (`~/.gemini/antigravity-cli/presence/<id>.lock`), writes its pid to
/// `pid_file`, and prints a line a second, as agy's screen redraws while it
/// works. It exits 0 when `quit_file` appears, as agy does on a quit and on
/// a SIGTERM alike. `agy -r <id>` holds no lock, as a real agy that picked a
/// conversation does until its next turn. `agy --conversation <id> ...`
/// (the resume) prints what it got.
fn hookless_agy(bin_dir: &Path, pid_file: &Path, quit_file: &Path) {
    use std::os::unix::fs::PermissionsExt as _;
    let agy = format!(
        "#!/bin/sh\n\
         case \" $* \" in *' --conversation '*) echo \"resumed:$*\"; exec sleep 600;; esac\n\
         case \" $* \" in *' -r '*) ;; *)\n\
           dir=\"$HOME/.gemini/antigravity-cli/presence\"\n\
           mkdir -p \"$dir\"\n\
           exec 9>\"$dir/{AGY_SESSION}.lock\";;\n\
         esac\n\
         trap 'exit 0' TERM\n\
         echo $$ > '{pid}'\n\
         echo agy-running\n\
         while [ ! -e '{quit}' ]; do echo agy-working; sleep 1; done\n\
         exit 0\n",
        pid = pid_file.display(),
        quit = quit_file.display(),
    );
    let agy_path = bin_dir.join("agy");
    fs::write(&agy_path, agy).expect("write agy");
    fs::set_permissions(&agy_path, fs::Permissions::from_mode(0o755)).expect("chmod");
}

/// A harness whose `agy` is [`hookless_agy`] and whose HOME holds the
/// conversation's model labels: (harness, pid file, quit file).
fn hookless_agy_harness(name: &str) -> (RecoveryHarness, PathBuf, PathBuf) {
    let mut harness = respawn_harness_unstarted(name);
    let home = harness.dir.join("agy-home");
    write_conversation(&home, "Gemini 4 Carbon (Low)", "Gemini 4 Neon (High)");
    let bin_dir = harness.dir.join("agent-bin");
    fs::create_dir_all(&bin_dir).expect("agent bin dir");
    let (pid_file, quit_file) = (harness.dir.join("agy.pid"), harness.dir.join("agy.quit"));
    hookless_agy(&bin_dir, &pid_file, &quit_file);
    let path = std::env::var("PATH").unwrap_or_default();
    harness.extra_env.extend([
        ("PATH".to_string(), format!("{}:{path}", bin_dir.display())),
        ("HOME".to_string(), home.display().to_string()),
    ]);
    harness.restart();
    (harness, pid_file, quit_file)
}

/// agy with no hooks installed (step 4 of a1409's crash-resume work): the
/// daemon learns its conversation from the presence lock the agy process
/// holds open, so a reboot-like kill of the shell and its host resumes it in
/// the same tab, on the conversation's own model and with its flags.
#[cfg(unix)]
#[test]
fn a_respawned_terminal_resumes_an_agy_session_that_reported_no_hooks() {
    let _exclusive = exclusive_process_test();
    let (harness, _pid_file, _quit_file) = hookless_agy_harness("respawn-agy-hookless");
    let name = "agy-hookless";
    let (terminal_id, incarnation, surface) = start_default_shell(&harness, name);
    send_line(&harness.socket, surface, "agy --dangerously-skip-permissions");
    wait_for_screen(&harness.socket, surface, "agy-running");
    wait_for_relaunch_agent(&harness, &terminal_id, "agy's conversation", |agent| {
        agent.is_some_and(|agent| agent.contains(AGY_SESSION) && agent.contains("antigravity"))
    });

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
            "the hookless agy did not resume: {}",
            screen(&harness, after)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(tab_named(&harness, name)["terminal_id"], terminal_id.as_str());
}

/// A hookless agy keeps its conversation in the relaunch record after it
/// ends, as a shutdown's SIGTERM ends it (agy exits 0, as on a quit), so the
/// restart after the reboot still resumes it; it is forgotten once agy is
/// gone and the person runs another command in the tab. A conversation picked with
/// `-r <id>` (no lock until its next turn) is read from the command line.
#[cfg(unix)]
#[test]
fn a_hookless_agy_session_is_kept_after_it_ends_until_the_next_command() {
    const PICKED: &str = "5d0c8a3e-61f4-4b8e-9b0a-2f7c1e9d4a77";
    let _exclusive = exclusive_process_test();
    let (harness, pid_file, quit_file) = hookless_agy_harness("respawn-agy-hookless-end");
    let name = "agy-hookless-end";
    let (terminal_id, _incarnation, surface) = start_default_shell(&harness, name);
    let holds = |session: &'static str| {
        move |agent: Option<&str>| agent.is_some_and(|agent| agent.contains(session))
    };
    let still = |session: &'static str, why: &str| {
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            let agent = relaunch_agent(&harness, &terminal_id);
            assert!(holds(session)(agent.as_deref()), "{why}: the record holds {agent:?}");
            std::thread::sleep(Duration::from_millis(100));
        }
    };

    send_line(&harness.socket, surface, "agy --dangerously-skip-permissions");
    wait_for_screen(&harness.socket, surface, "agy-running");
    wait_for_relaunch_agent(&harness, &terminal_id, "agy's conversation", holds(AGY_SESSION));
    let pid: u32 = fs::read_to_string(&pid_file).unwrap().trim().parse().unwrap();
    super::pty_custody::signal_pid(pid, libc::SIGTERM);
    // No key after it: a shutdown sends none.
    still(AGY_SESSION, "a SIGTERM ended agy and its conversation was forgotten");

    fs::remove_file(&pid_file).unwrap();
    send_line(&harness.socket, surface, &format!("agy -r {PICKED}"));
    wait_for_relaunch_agent(&harness, &terminal_id, "agy -r <id>", holds(PICKED));
    fs::write(&quit_file, "").unwrap();
    still(PICKED, "agy quit and the tab sits at its prompt");

    send_line(&harness.socket, surface, "echo moved-on");
    wait_for_screen(&harness.socket, surface, "moved-on");
    wait_for_relaunch_agent(&harness, &terminal_id, "another command after agy", |agent| {
        agent.is_none()
    });
}

/// Waits until respawned tab `name` runs the agy resume of [`AGY_SESSION`]
/// on `model`, with the permission flag it started with.
fn wait_for_agy_resume(harness: &RecoveryHarness, terminal_id: &str, name: &str, model: &str) {
    let after = tab_named(harness, name)["surface"].as_u64().expect("surface");
    let compact = |text: &str| text.split_whitespace().collect::<String>();
    let expected = format!(
        "resumed:--conversation{AGY_SESSION}--model{}--dangerously-skip-permissions",
        compact(model)
    );
    let deadline = Instant::now() + test_timeout(Duration::from_secs(40));
    while !compact(&screen(harness, after)).contains(&expected) {
        assert!(
            Instant::now() < deadline,
            "agy did not resume: {} (respawn lines: {:?})",
            screen(harness, after),
            respawn_lines(harness, terminal_id)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(tab_named(harness, name)["terminal_id"], terminal_id);
}

/// An agent that a hookless agy runs as a tool inside its own tab (a
/// non-interactive `claude` with its own session, a1488, 2026-12-05): it
/// inherits the tab's terminal id, so its hooks report to the same terminal,
/// and no hook fence of agy's own stops them. Its start and end must not
/// replace or clear agy's conversation in the relaunch record: before, the
/// nested run's `SessionEnd` cleared it, and after the Mac lost power the
/// mocos tab came back as a bare shell ("previous process ended").
#[cfg(unix)]
#[test]
fn a_nested_agent_run_inside_agy_keeps_agy_resumable() {
    use std::os::unix::fs::PermissionsExt as _;
    const NESTED: &str = "3f2d2c03-5905-4cd1-8767-d76e08edb2ca";
    let _exclusive = exclusive_process_test();
    let (harness, _pid_file, _quit_file) = hookless_agy_harness("respawn-agy-nested");
    let name = "agy-nested";
    let (terminal_id, incarnation, surface) = start_default_shell(&harness, name);
    let public_id = tab_named(&harness, name)["terminal_resource_id"]
        .as_str()
        .expect("tab has no public terminal id")
        .to_string();
    let claude = |event: &str| {
        format!(
            "printf '%s\\n' '{{\"session_id\":\"{NESTED}\",\"hook_event_name\":\"{event}\",\"cwd\":\"/\"}}' \
             | CMUX_TUI_SOCKET='{socket}' CMUX_TUI_TERMINAL_ID='{public_id}' '{bin}' __agent-hook claude {event}\n",
            socket = harness.socket.display(),
            bin = bin(),
        )
    };
    // A hookless agy (its presence lock names its conversation) that, on a
    // line of input, runs a non-interactive claude as a tool: that claude's
    // own hooks report a start, a turn and an end for another session.
    let bin_dir = harness.dir.join("agent-bin");
    let agy = format!(
        "#!/bin/sh\n\
         case \" $* \" in *' --conversation '*) echo \"resumed:$*\"; exec sleep 600;; esac\n\
         dir=\"$HOME/.gemini/antigravity-cli/presence\"\n\
         mkdir -p \"$dir\"\n\
         exec 9>\"$dir/{AGY_SESSION}.lock\"\n\
         echo agy-running\n\
         read step\n\
         {start}{prompt}{stop}{end}\
         echo nested-done\n\
         exec sleep 600\n",
        start = claude("SessionStart"),
        prompt = claude("UserPromptSubmit"),
        stop = claude("Stop"),
        end = claude("SessionEnd"),
    );
    let agy_path = bin_dir.join("agy");
    fs::write(&agy_path, agy).expect("write agy");
    fs::set_permissions(&agy_path, fs::Permissions::from_mode(0o755)).expect("chmod");
    send_line(&harness.socket, surface, "agy --dangerously-skip-permissions");
    wait_for_screen(&harness.socket, surface, "agy-running");
    wait_for_relaunch_agent(&harness, &terminal_id, "agy's conversation", |agent| {
        agent.is_some_and(|agent| agent.contains(AGY_SESSION) && agent.contains("antigravity"))
    });

    send_line(&harness.socket, surface, "go");
    wait_for_screen(&harness.socket, surface, "nested-done");
    // The nested hooks are applied within this window; the record must keep
    // naming agy's conversation, with agy's flags.
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        let agent = relaunch_agent(&harness, &terminal_id);
        assert!(
            agent.as_deref().is_some_and(|agent| agent.contains(AGY_SESSION)
                && agent.contains("--dangerously-skip-permissions")
                && !agent.contains(NESTED)),
            "a nested claude run replaced or cleared agy's record: {agent:?}"
        );
        std::thread::sleep(Duration::from_millis(100));
    }

    kill_current_shell_and_host(&harness, &terminal_id);
    wait_for_respawn(&harness, &terminal_id, &incarnation);
    wait_for_agy_resume(&harness, &terminal_id, name, "Gemini 4 Neon (High)");
}

/// After a reboot every tab's shell starts at once on a loaded Mac, and
/// startup files that run a job hold the terminal for seconds before the
/// first prompt. A tab that ran agy when the Mac died has no restored prompt
/// to type on, and the resume was checked once at the first quiet moment
/// (a1488, 2026-12-05: two agy tabs came back with only the marker line,
/// `not_typed` / `shell_not_foreground`). It now waits for the shell's own
/// prompt.
#[cfg(unix)]
#[test]
fn an_agy_tab_resumes_after_a_slow_shell_startup() {
    let _exclusive = exclusive_process_test();
    let (harness, _pid_file, _quit_file) = hookless_agy_harness("respawn-agy-slow-startup");
    let name = "agy-slow-startup";
    let (terminal_id, incarnation, surface) = start_default_shell(&harness, name);
    send_line(&harness.socket, surface, "agy --dangerously-skip-permissions");
    wait_for_screen(&harness.socket, surface, "agy-running");
    wait_for_relaunch_agent(&harness, &terminal_id, "agy's conversation", |agent| {
        agent.is_some_and(|agent| agent.contains(AGY_SESSION))
    });
    // From now on the shell's startup prints, runs a job that holds the
    // terminal, and its first prompt hook runs another one (a prompt theme's
    // `git status` on a loaded Mac) after shell integration marked the prompt.
    let home = harness.dir.join("agy-home");
    let slow_once = "slow_once() { [ -e \"$HOME/.slow-done\" ] && return; : > \"$HOME/.slow-done\"; \
                     sleep 4; printf 'prompt-hook-done\\n'; }\n";
    let startup = "printf 'startup-begin\\n'; sleep 2; printf 'startup-end\\n'\n";
    fs::write(
        home.join(".bashrc"),
        format!("{startup}{slow_once}PROMPT_COMMAND=\"${{PROMPT_COMMAND:+$PROMPT_COMMAND; }}slow_once\"\n"),
    )
    .expect("write .bashrc");
    fs::write(home.join(".zshrc"), format!("{startup}{slow_once}precmd_functions+=(slow_once)\n"))
        .expect("write .zshrc");

    kill_current_shell_and_host(&harness, &terminal_id);
    wait_for_respawn(&harness, &terminal_id, &incarnation);
    wait_for_agy_resume(&harness, &terminal_id, name, "Gemini 4 Neon (High)");
    let after = tab_named(&harness, name)["surface"].as_u64().expect("surface");
    let text = screen(&harness, after);
    eprintln!(
        "slow startup: shell {:?}; respawn lines {:?}; screen:\n{text}",
        std::env::var("SHELL"),
        respawn_lines(&harness, &terminal_id)
    );
    assert!(text.contains("prompt-hook-done"), "{text}");
}
