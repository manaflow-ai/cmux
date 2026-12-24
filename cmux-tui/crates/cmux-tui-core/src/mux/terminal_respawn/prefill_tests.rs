use super::*;

fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|arg| arg.to_string()).collect()
}

#[test]
fn known_harnesses_resume_valid_sessions_only() {
    assert_eq!(
        resume_command("claude", "abc-123", None).as_deref(),
        Some("claude --resume abc-123")
    );
    assert_eq!(resume_command("codex", "s.1_2", None).as_deref(), Some("codex resume s.1_2"));
    assert_eq!(resume_command("claude", "abc;rm -rf", None), None);
    assert_eq!(resume_command("claude", &"a".repeat(129), None), None);
    assert_eq!(
        resume_command("muse", "01a14ec1-9cca-7b72-832c-5148ab7bcd41", None).as_deref(),
        Some("muse resume 01a14ec1-9cca-7b72-832c-5148ab7bcd41")
    );
    assert_eq!(
        resume_command("opencode", "ses_d9bb0c53", None).as_deref(),
        Some("opencode --session ses_d9bb0c53")
    );
    assert_eq!(resume_command("opencode", "a;b", None), None);
}

/// 2026-12-11: loginwindow SIGTERMed the owner daemon at
/// an update's relaunch, and the opencode in a surviving shell with it.
#[cfg(unix)]
#[test]
fn an_agent_lost_while_away_names_the_owner_stop_only_when_recent() {
    let stop = r#"{"at_ms":1000,"daemon_pid":76725,"event":"daemon_signal","sender":{"name":"loginwindow","parent_name":null,"ppid":1},"sender_pid":414,"sender_uid":0,"signal":15}"#;
    let log = format!("{stop}\n{{\"event\":\"terminal_respawned\",\"at_ms\":1500}}\nnot json\n");
    assert_eq!(owner_stop_in(&log, 4000).as_deref(), Some("SIGTERM from loginwindow"));
    assert_eq!(owner_stop_in(&log, 1000 + OWNER_STOP_WINDOW_MS + 1), None);
    assert_eq!(owner_stop_in(&log, 999), None);
    assert_eq!(owner_stop_in("{\"event\":\"terminal_respawned\"}\n", 4000), None);
    let unnamed = stop.replace("loginwindow", "");
    assert_eq!(owner_stop_in(&unnamed, 4000).as_deref(), Some("SIGTERM"));
    let (title, body) = lost_agent_notice("opencode", Some("SIGTERM from loginwindow"));
    assert_eq!(title, "opencode resumed");
    assert_eq!(
        body,
        "opencode ended while cmux restarted (SIGTERM from loginwindow). cmux started its session again in this tab."
    );
    assert_eq!(lost_agent_notice("antigravity", None).0, "agy resumed");
}

#[test]
fn a_muse_resume_starts_the_cli_with_its_flags() {
    let launch = AgentLaunch {
        args: strings(&["--model", "muse-wonder-1.0"]),
        env: vec![],
        wrapper: vec![],
    };
    assert_eq!(
        resume_command("muse", "s1", Some(&launch)).as_deref(),
        Some("muse resume s1 --model muse-wonder-1.0")
    );
}

#[test]
fn a_resume_starts_the_cli_with_its_flags_and_account() {
    let launch = |args: &[&str], env: &[(&str, &str)]| AgentLaunch {
        args: strings(args),
        env: env.iter().map(|(key, value)| (key.to_string(), value.to_string())).collect(),
        wrapper: vec![],
    };
    let claude = launch(
        &["--dangerously-skip-permissions", "--model", "claude-sonnet-5-5"],
        &[("CLAUDE_CONFIG_DIR", "/Users/a/Claude Work")],
    );
    assert_eq!(
        resume_command("claude", "abc-123", Some(&claude)).as_deref(),
        Some(
            "CLAUDE_CONFIG_DIR='/Users/a/Claude Work' claude --resume abc-123 \
                 --dangerously-skip-permissions --model claude-sonnet-5-5"
        )
    );
    let codex = launch(&["-m", "gpt-5.5"], &[("CODEX_HOME", "/Users/a/.codex-2")]);
    assert_eq!(
        resume_command("codex", "s1", Some(&codex)).as_deref(),
        Some("CODEX_HOME=/Users/a/.codex-2 codex resume s1 -m gpt-5.5")
    );
}

/// https://github.com/manaflow-ai/cmux/issues/55601: an `sr2 claude` terminal
/// resumes through `sr2`, with its flags, and runs by itself, approvals off
/// included: the person started it that way.
#[test]
fn a_wrapped_agent_resumes_through_its_launcher_and_runs() {
    let launch = AgentLaunch {
        args: strings(&["--dangerously-skip-permissions"]),
        env: vec![],
        wrapper: strings(&["sr2"]),
    };
    assert_eq!(
        resume_command("claude", "abc-123", Some(&launch)).as_deref(),
        Some("sr2 claude --resume abc-123 --dangerously-skip-permissions")
    );
    let codex = AgentLaunch { args: strings(&["--yolo"]), env: vec![], wrapper: strings(&["sr2"]) };
    assert_eq!(
        resume_command("codex", "s1", Some(&codex)).as_deref(),
        Some("sr2 codex resume s1 --yolo")
    );
    let record = StoredRelaunch {
        cwd: None,
        kind: RelaunchKind::Shell,
        shell_path: Some("/bin/zsh".into()),
        program: None,
        argv: None,
        env: vec![],
        agent: Some(("claude".into(), "abc-123".into())),
        agent_launch: Some(launch),
    };
    let prefill = agent_prefill(&record, true).expect("a known agent resumes");
    assert!(prefill.run, "it runs, with no Return to type");
    assert_eq!(
        prefill.input(&mut screen(PROMPT), true, false).as_deref(),
        Some("sr2 claude --resume abc-123 --dangerously-skip-permissions\r")
    );
    assert_eq!(agent_prefill(&record, false), None, "Resume Agents After Restart off");
}

/// A 60-column screen that received `bytes`.
fn screen(bytes: &[u8]) -> ghostty_vt::Terminal {
    let mut term = ghostty_vt::Terminal::new(60, 5, 1_000, Default::default()).unwrap();
    term.vt_write(bytes);
    term
}

const PROMPT: &[u8] = b"restored\r\n\x1b]133;A\x07user@host:~$ \x1b]133;B\x07";

#[test]
fn a_resume_runs_only_at_an_empty_marked_prompt_of_the_shell_itself() {
    let prefill = Prefill {
        kind: Prefilled::Harness,
        text: "claude --resume a".into(),
        run: true,
        note: None,
    };
    // The shell's own prompt, marked by shell integration, nothing typed on it.
    assert_eq!(
        prefill.input(&mut screen(PROMPT), true, false).as_deref(),
        Some("claude --resume a\r")
    );
    // Else nothing is written; the marker line shows the command.
    // A program the shell's startup files started holds the terminal (tmux, ssh, a question).
    assert_eq!(prefill.input(&mut screen(PROMPT), false, false), None);
    // No mark: a startup question, or a shell without integration.
    let question: &[u8] = b"Update oh-my-zsh now? [Y/n] ";
    assert_eq!(prefill.input(&mut screen(question), true, false), None);
    // The person typed on the new prompt before it was written: never touch their line.
    let typed = [PROMPT, b"git sta".as_slice()].concat();
    assert_eq!(prefill.input(&mut screen(&typed), true, false), None);
    // The prompt went back to output (a command runs).
    let running = [PROMPT, b"make\r\n\x1b]133;C\x07building".as_slice()].concat();
    assert_eq!(prefill.input(&mut screen(&running), true, false), None);
}

#[test]
fn what_does_not_run_by_itself_is_typed_without_return() {
    let resume =
        Prefill { kind: Prefilled::Resume, text: "npm run dev".into(), run: false, note: None };
    assert_eq!(
        resume.input(&mut screen(PROMPT), true, false).as_deref(),
        Some("npm run dev"),
        "a person's resume command waits for Return"
    );
    let typed = [PROMPT, b"git sta".as_slice()].concat();
    assert_eq!(resume.input(&mut screen(&typed), true, false), None);
}

#[test]
fn a_freed_shells_last_command_is_typed_without_return() {
    let last = last_command_prefill("  cargo test -p core  ").expect("one line is typed");
    assert_eq!(last.kind, Prefilled::LastCommand);
    assert_eq!(last.input(&mut screen(PROMPT), true, false).as_deref(), Some("cargo test -p core"));
    assert_eq!(last.input(&mut screen(PROMPT), false, false), None, "not over a foreground job");
    let typed = [PROMPT, b"git sta".as_slice()].concat();
    assert_eq!(last.input(&mut screen(&typed), true, false), None);
    assert_eq!(last_command_prefill("cat <<EOF\nhi\nEOF"), None, "never a multi-line one");
    assert_eq!(last_command_prefill("   "), None);
}

#[test]
fn only_posix_shells_run_the_resume() {
    for shell in ["/bin/zsh", "/opt/homebrew/bin/bash", "-zsh", "sh", "/bin/dash", "ksh"] {
        assert!(posix_shell(shell), "{shell}");
    }
    for shell in ["/opt/homebrew/bin/fish", "/bin/tcsh", "/usr/local/bin/nu", "csh", "elvish", ""] {
        assert!(!posix_shell(shell), "{shell}");
    }
}

#[test]
fn argv_is_quoted_for_one_shell_line() {
    let argv = ["git", "commit", "-m", "it's done", ""].map(String::from);
    assert_eq!(shell_quoted(&argv).as_deref(), Some("git commit -m 'it'\\''s done' ''"));
    assert_eq!(shell_quoted(&["echo".into(), "a\nb".into()]), None);
    assert_eq!(shell_quoted(&[]), None);
}

/// powerlevel10k's prompt after a resize, as zsh 5.9 with Ghostty's integration wrote it: the
/// input mark comes once, after the prompt, so the redraw's own `❯` reads as typed input
/// (2026-12-24: four freed agent tabs came back as bare shells, `input_on_prompt`).
const REDRAWN_PROMPT: &str = "~/dev\r\n❯ \x1b]133;P;k=i\x07\x1b]133;B\x07\r\x1b[A\x1b[J~/dev\r\n❯ ";

#[test]
fn a_prompt_redrawn_after_its_input_mark_still_gets_the_resume_when_nobody_typed() {
    let prefill = Prefill {
        kind: Prefilled::Program,
        text: "claude --resume a".into(),
        run: true,
        note: None,
    };
    let mut term = screen(REDRAWN_PROMPT.as_bytes());
    assert_eq!(term.latest_input_text(0).as_deref().map(str::trim), Some("❯"), "the repro");
    assert_eq!(prefill.input(&mut term, true, true).as_deref(), Some("claude --resume a\r"));
    // Something was written to the shell: the cells decide, and a doubt keeps the prompt alone.
    assert_eq!(prefill.input(&mut term, true, false), None);
    // Never without the shell's own marked prompt, touched or not.
    assert_eq!(prefill.input(&mut term, false, true), None);
    assert_eq!(prefill.input(&mut screen(b"question? "), true, true), None);
}

/// Replays carry the prompt phase but lose input marks. A line editor can
/// have a draft on both sides of its cursor even when input looks absent.
#[test]
fn prefill_leaves_restored_prompts_alone_until_a_live_mark() {
    let prefill = Prefill {
        kind: Prefilled::Harness,
        text: "claude --resume a".into(),
        run: true,
        note: None,
    };
    let mut source = screen(PROMPT);
    let mut rebuilt = screen(&source.vt_replay().unwrap().into_self_contained_bytes());
    rebuilt.restore_prompt_phase(true);
    assert!(rebuilt.prompt_is_marked());
    assert_eq!(prefill.input(&mut rebuilt, true, false), None);
    rebuilt.vt_write(b"draft\x1b[2D");
    assert_eq!(rebuilt.latest_input_text(0), None);
    assert_eq!(prefill.input(&mut rebuilt, true, false), None);
    assert_eq!(skipped(&mut rebuilt, true), "no_marked_prompt");
    let last = last_command_prefill("cargo test").unwrap();
    assert_eq!(last.input(&mut rebuilt, true, false), None);

    rebuilt.vt_write(b"\r\n\x1b]133;A\x07$ \x1b]133;B\x07");
    assert_eq!(prefill.input(&mut rebuilt, true, false).as_deref(), Some("claude --resume a\r"));
    assert_eq!(last.input(&mut rebuilt, true, false).as_deref(), Some("cargo test"));
    rebuilt.vt_write(b"new draft");
    assert_eq!(prefill.input(&mut rebuilt, true, false), None);
}

#[test]
fn prefill_preserves_a_draft_carried_across_a_resize() {
    let mut source = screen(PROMPT);
    source.vt_write(b"draft\x1b[2D");
    let mut rebuilt = screen(&source.vt_replay().unwrap().into_self_contained_bytes());
    rebuilt.carry_prompt_phase_from(&source);
    assert!(rebuilt.prompt_is_marked());
    assert!(rebuilt.prompt_phase_is_restored());
    let resume =
        Prefill { kind: Prefilled::Resume, text: "npm run dev".into(), run: false, note: None };
    assert_eq!(resume.input(&mut rebuilt, true, false), None);
    assert_eq!(Prefill { run: true, ..resume }.input(&mut rebuilt, true, false), None);
}

/// agy resumes as `agy --conversation <id>` with its flags; a conversation
/// whose model is known resumes on it, in place of any `--model`/`--effort`
/// it started with (a1420, 2026-12-02).
#[test]
fn an_agy_session_resumes_its_conversation_on_its_own_model() {
    let id = "a12907f0-4506-48bd-abec-f72c05ac2b51";
    assert_eq!(
        resume_command("antigravity", id, None).as_deref(),
        Some(format!("agy --conversation {id}").as_str())
    );
    let launch = AgentLaunch {
        args: strings(&["--model", "Claude Opus 5.5 (Medium)", "--effort=low", "--sandbox"]),
        env: vec![],
        wrapper: vec![],
    };
    assert_eq!(
        resume_command("antigravity", id, Some(&launch)).as_deref(),
        Some(
            format!(
                "agy --conversation {id} --model 'Claude Opus 5.5 (Medium)' --effort=low --sandbox"
            )
            .as_str()
        ),
        "without a known model the flags it started with stay"
    );
}

#[test]
fn an_agy_model_from_its_conversation_replaces_the_started_model_and_effort() {
    let launch = AgentLaunch {
        args: strings(&[
            "--model",
            "Claude Opus 5.5 (Medium)",
            "--dangerously-skip-permissions",
            "--effort=low",
            "--effort",
            "max",
            "--sandbox",
        ]),
        env: vec![],
        wrapper: strings(&["sr2"]),
    };
    assert_eq!(
        resume_command_on("antigravity", "c1", Some(&launch), Some("Gemini 4 Neon (High)"))
            .as_deref(),
        Some(
            "sr2 agy --conversation c1 --model 'Gemini 4 Neon (High)' \
             --dangerously-skip-permissions --sandbox"
        )
    );
    assert_eq!(
        resume_command_on("antigravity", "c1", None, Some("Gemini 4 Neon (High)")).as_deref(),
        Some("agy --conversation c1 --model 'Gemini 4 Neon (High)'")
    );
    // The model never reaches another harness.
    assert_eq!(
        resume_command_on("claude", "c1", None, Some("Gemini 4 Neon (High)")).as_deref(),
        Some("claude --resume c1")
    );
}

#[test]
fn classic_resume_runs_imported_sessions_when_global_resume_is_enabled() {
    let mut agent = cmux_classic_import::model::Agent {
        harness: "codex".into(),
        session_id: "abc-123".into(),
        account_directory: Some("/account one".into()),
        working_directory: None,
        auto_resume: true,
    };
    let text = "CODEX_HOME='/account one' codex resume abc-123";
    let running = classic_prefill(&agent, true).unwrap();
    assert_eq!(running.input(&mut screen(PROMPT), true, false), Some(format!("{text}\r")));
    assert_eq!(running.input(&mut screen(PROMPT), false, false), None);
    assert_eq!(running.input(&mut screen(b"question"), true, false), None);
    assert!(!classic_prefill(&agent, false).unwrap().run);
    agent.auto_resume = false;
    let imported = classic_prefill(&agent, true).unwrap();
    assert_eq!(
        imported.input(&mut screen(PROMPT), true, false).as_deref(),
        Some(format!("{text}\r")).as_deref()
    );
    assert_eq!(
        classic_prefill(&agent, false).unwrap().input(&mut screen(PROMPT), true, false),
        None
    );
    agent.session_id = "bad\ncommand".into();
    assert!(classic_prefill(&agent, true).is_none());
    agent.session_id = "--last".into();
    assert!(classic_prefill(&agent, true).is_none());
}

#[test]
fn classic_agy_uses_its_conversation_without_an_account_override() {
    let mut agent = cmux_classic_import::model::Agent {
        harness: "antigravity".into(),
        session_id: "a12907f0-4506-48bd-abec-f72c05ac2b51".into(),
        account_directory: None,
        working_directory: None,
        auto_resume: true,
    };
    let text = format!("agy --conversation {}", agent.session_id);
    let running = classic_prefill(&agent, true).unwrap();
    assert_eq!(running.input(&mut screen(PROMPT), true, false), Some(format!("{text}\r")));
    agent.auto_resume = false;
    assert_eq!(
        classic_prefill(&agent, true).unwrap().input(&mut screen(PROMPT), true, false),
        Some(format!("{text}\r"))
    );
    agent.account_directory = Some("/ignored".into());
    assert!(classic_prefill(&agent, true).is_none());
}

#[test]
fn classic_builtins_resume_only_the_saved_id_at_a_shell_prompt() {
    for (kind, command) in [
        ("claude", "claude --resume"),
        ("codex", "codex resume"),
        ("muse", "muse resume"),
        ("antigravity", "agy --conversation"),
        ("grok", "grok -r"),
        ("pi", "pi --session"),
        ("omp", "omp --session"),
        ("campfire", "campfire --session"),
        ("amp", "amp threads continue"),
        ("cursor", "cursor-agent --resume"),
        ("gemini", "gemini --resume"),
        ("kiro", "kiro-cli chat --resume-id"),
        ("opencode", "opencode --session"),
        ("rovodev", "acli rovodev run --restore"),
        ("hermes-agent", "hermes --resume"),
        ("copilot", "copilot --resume"),
        ("codebuddy", "codebuddy --resume"),
        ("factory", "droid --resume"),
        ("qoder", "qodercli --resume"),
        ("kimi", "kimi --resume"),
    ] {
        let mut agent = cmux_classic_import::model::Agent {
            harness: kind.into(),
            session_id: "saved-123".into(),
            account_directory: None,
            working_directory: None,
            auto_resume: true,
        };
        let running = classic_prefill(&agent, true).unwrap();
        let text = format!("{command} saved-123");
        assert_eq!(running.input(&mut screen(PROMPT), true, false), Some(format!("{text}\r")));
        assert!(!classic_prefill(&agent, false).unwrap().run);
        agent.auto_resume = false;
        let imported = classic_prefill(&agent, true).unwrap();
        assert_eq!(imported.input(&mut screen(PROMPT), true, false), Some(format!("{text}\r")));
        agent.auto_resume = true;
        for invalid in ["--last", "..", "a;b", "a\nb", "/tmp/session", "$(id)"] {
            agent.session_id = invalid.into();
            assert!(classic_prefill(&agent, true).is_none(), "{kind}: {invalid}");
        }
        if kind == "gemini" {
            for selector in ["latest", "1"] {
                agent.session_id = selector.into();
                assert!(classic_prefill(&agent, true).is_none());
            }
        }
    }
}

/// A real zsh with cmux's shell integration and `zshrc`, in a home of its own.
#[cfg(unix)]
fn zsh_with(name: &str, zshrc: &str) -> Option<(std::path::PathBuf, Arc<Mux>, Arc<Surface>)> {
    let zsh = ["/bin/zsh", "/usr/bin/zsh"].into_iter().find(|p| Path::new(p).is_file())?;
    let home = std::env::temp_dir().join(format!(
        "cmux-tui-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(home.join(".zshenv"), "setopt NO_GLOBAL_RCS\n").unwrap();
    std::fs::write(home.join(".zshrc"), zshrc).unwrap();
    let launch = crate::shell_integration::integrate_under(
        &home,
        vec![zsh.to_string()],
        vec![
            ("HOME".into(), home.to_string_lossy().into_owned()),
            ("ZDOTDIR".into(), home.to_string_lossy().into_owned()),
            ("HISTFILE".into(), home.join("history").to_string_lossy().into_owned()),
        ],
    );
    assert!(
        launch.env.iter().any(|(key, _)| key == "GHOSTTY_ZSH_ZDOTDIR"),
        "zsh starts without cmux's integration, so it never marks a prompt"
    );
    let mux = Mux::new_for_test(name, SurfaceOptions::default());
    let surface = Surface::spawn(
        1,
        SurfaceOptions {
            command: Some(launch.command),
            extra_env: launch.env,
            cols: 80,
            rows: 20,
            ..SurfaceOptions::default()
        },
        Arc::downgrade(&mux),
    )
    .unwrap();
    Some((home, mux, surface))
}

/// The classic import case end to end, with a real zsh and cmux's shell
/// integration: the shell prints a line, its startup files then run silently
/// for 2 s, then it draws its prompt. The resume is typed on that prompt and
/// runs.
#[cfg(unix)]
#[test]
fn a_new_zsh_that_starts_slowly_still_gets_its_resume() {
    let zshrc = "print 'Last login: test'\nsleep 2\nPS1='prompt> '\n";
    let Some((home, _mux, surface)) = zsh_with("prefill-slow-zsh", zshrc) else { return };
    let prefill = Prefill {
        kind: Prefilled::Harness,
        text: "echo resumed-$((40+2))".into(),
        run: true,
        note: None,
    };
    let typed = prefill.type_on_prompt(&surface, PromptWait::NewShell, || {});
    let deadline = Instant::now() + Duration::from_secs(10);
    let text = loop {
        let text = surface.try_with_terminal(|term| term.viewport_text()).unwrap().unwrap();
        if text.contains("resumed-42") || Instant::now() >= deadline {
            break text;
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    drop(surface);
    let _ = std::fs::remove_dir_all(&home);
    assert_eq!(typed, Ok(()), "{text:?}");
    assert!(text.contains("resumed-42"), "the resume did not run: {text:?}");
}

/// 2026-12-24, end to end: a theme that rebuilds PS1 after the integration (powerlevel10k) gets
/// its input mark once, after the prompt. Showing the freed tab resizes the new shell, zsh draws
/// the prompt again, and the prompt's own `❯` reads as typed input. The resume must still run.
#[cfg(unix)]
#[test]
fn a_resize_before_the_resume_does_not_read_a_theme_prompt_as_typed_input() {
    let zshrc = "_theme() { PS1=$'folder\\n❯ ' }\nprecmd_functions+=(_theme)\n";
    let Some((home, _mux, surface)) = zsh_with("prefill-theme-zsh", zshrc) else { return };
    let deadline = Instant::now() + Duration::from_secs(30);
    while !surface.try_with_terminal(|term| live_prompt(term)).unwrap() {
        assert!(Instant::now() < deadline, "no prompt");
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(surface.resize(50, 20).unwrap());
    let input = loop {
        let input = surface.try_with_terminal(|term| term.latest_input_text(0)).unwrap();
        if input.is_some() || Instant::now() >= deadline {
            break input;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    assert_eq!(input.as_deref().map(str::trim), Some("❯"), "the repro: the prompt as input");
    assert!(!surface.input_was_written(), "nobody typed");
    let prefill = Prefill {
        kind: Prefilled::Program,
        text: "echo resumed-$((40+2))".into(),
        run: true,
        note: None,
    };
    let typed = prefill.type_on_prompt(&surface, PromptWait::NewShell, || {});
    let text = loop {
        let text = surface.try_with_terminal(|term| term.viewport_text()).unwrap().unwrap();
        if text.contains("resumed-42") || Instant::now() >= deadline {
            break text;
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    assert!(surface.input_was_written(), "the resume itself is input: it is never typed twice");
    drop(surface);
    let _ = std::fs::remove_dir_all(&home);
    assert_eq!(typed, Ok(()), "{text:?}");
    assert!(text.contains("resumed-42"), "the resume did not run: {text:?}");
}
