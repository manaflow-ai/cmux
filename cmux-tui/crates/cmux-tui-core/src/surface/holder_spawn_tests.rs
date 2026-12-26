use super::*;

/// A frontend's shell on the holder starts through login(1), as on the
/// hosted path: a login shell whose `$0` starts with `-`, with
/// `.zprofile`, a utmpx record and "Last login" as its first paint. The
/// surface still records the shell's own argv, and the marker never
/// reaches the shell.
#[cfg(target_os = "macos")]
#[test]
fn a_marked_frontend_shell_starts_through_login_as_on_the_hosted_path() {
    let shell = vec!["/bin/zsh".to_string()];
    let opts = SurfaceOptions {
        command: Some(shell.clone()),
        extra_env: vec![(crate::login_shell::MARKER.to_string(), "1".to_string())],
        ..SurfaceOptions::default()
    };
    let Some(expected) = crate::login_shell::wrap(&shell, &opts.extra_env) else {
        // An isolated HOME or no /usr/bin/login: the hosted path does
        // not wrap either.
        eprintln!("login(1) start not available here; nothing to compare");
        return;
    };
    let command = holder_command(&opts);
    assert_eq!(command.spawn_argv, expected);
    assert_eq!(command.spawn_argv[0], "/usr/bin/login");
    assert_eq!(command.spawn_argv.last(), Some(&"/bin/zsh".to_string()));
    assert_eq!(command.argv, shell, "the recorded command stays the shell's");
    let marker = format!("{}=", crate::login_shell::MARKER);
    assert!(
        !command.env.iter().any(|entry| entry.starts_with(marker.as_bytes())),
        "the marker reaches the shell"
    );
}

/// `echo $TERM_PROGRAM` in a cmux terminal says `cmux`, with cmux's own
/// version, whatever Ghostty identity the daemon inherited (a Cloud
/// daemon starts with `TERM_PROGRAM=ghostty` and a Ghostty version) or an
/// older app passed in the launch env.
#[test]
fn holder_children_identify_as_cmux() {
    let launch = crate::shell_integration::ShellLaunch {
        command: vec!["/bin/zsh".to_string()],
        env: vec![
            ("TERM_PROGRAM".to_string(), "ghostty".to_string()),
            ("TERM_PROGRAM_VERSION".to_string(), "1.3.2".to_string()),
        ],
    };
    let inherited = BTreeMap::from([
        (OsString::from("TERM_PROGRAM"), OsString::from("ghostty")),
        (OsString::from("TERM_PROGRAM_VERSION"), OsString::from("1.3.2")),
    ]);

    let environment = holder_environment(&launch, &SurfaceOptions::default(), inherited);

    assert_eq!(environment.get(OsStr::new("TERM_PROGRAM")), Some(&OsString::from("cmux")));
    assert_eq!(
        environment.get(OsStr::new("TERM_PROGRAM_VERSION")),
        Some(&OsString::from(env!("CARGO_PKG_VERSION")))
    );
    assert_eq!(environment.get(OsStr::new("COLORTERM")), Some(&OsString::from("truecolor")));
}

/// The daemon has a cmux token from the shell that started it. An agent cmux starts in a terminal
/// does not get it, unless its launch sets it; a terminal a person opens keeps its environment.
#[test]
fn an_agent_cmux_starts_gets_no_cmux_token_and_a_persons_terminal_is_unchanged() {
    use crate::agent_start_launch::{ARG0, SHELL_FLAG};
    let words = |words: &[&str]| words.iter().map(|word| (*word).to_owned()).collect::<Vec<_>>();
    let has = |command: Vec<String>, env: &[(&str, &str)]| {
        let env = env.iter().map(|(key, value)| (key.to_string(), value.to_string())).collect();
        let launch = crate::shell_integration::ShellLaunch { command, env };
        let inherited = ["CMUX_TOKEN", "CMUX_FORUM_KEY", "GITHUB_TOKEN"]
            .map(|name| (OsString::from(name), OsString::from("made-up")));
        let child = holder_environment(&launch, &SurfaceOptions::default(), inherited.into());
        ["CMUX_TOKEN", "CMUX_FORUM_KEY", "GITHUB_TOKEN"]
            .into_iter()
            .filter(|name| child.contains_key(OsStr::new(name)))
            .collect::<Vec<_>>()
    };
    let agent = words(&["/bin/zsh", SHELL_FLAG, "claude \"$@\"", ARG0, "--resume", "id"]);
    assert_eq!(has(agent.clone(), &[]), ["GITHUB_TOKEN"]);
    assert_eq!(has(agent, &[("CMUX_TOKEN", "on purpose")]), ["CMUX_TOKEN", "GITHUB_TOKEN"]);
    for person in [words(&["/bin/zsh"]), words(&["claude"]), words(&["/bin/zsh", "-lc", "claude"])]
    {
        assert_eq!(has(person, &[]), ["CMUX_TOKEN", "CMUX_FORUM_KEY", "GITHUB_TOKEN"]);
    }
}

/// Reattaching a holder terminal replays its prologue and ring tail through
/// the live parser. Queries (like DA1 `\x1b[c`), bells, and notifications in
/// those historical bytes must be suppressed so stale `\x1b[?62;22c` replies
/// are never injected into the live shell, while live queries at or past the
/// reattach offset are still answered.
#[test]
fn holder_replay_suppresses_terminal_query_replies_and_bells() {
    use cmux_holder::link::TerminalSink;

    #[derive(Clone, Default)]
    struct Capture(Arc<Mutex<Vec<u8>>>);
    impl Write for Capture {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let mux = Mux::new_for_test("holder-replay-suppress-da1", SurfaceOptions::default());
    let events = mux.subscribe();
    let surface = Surface::spawn_for_test(
        1,
        SurfaceOptions { cols: 80, rows: 10, ..SurfaceOptions::default() },
        Arc::downgrade(&mux),
    )
    .unwrap();
    let pty = surface.as_pty().unwrap();

    // Wire a real libghostty-vt terminal with `on_pty_write` and `on_bell`,
    // matching `Surface::spawn_local`.
    let pending_responses: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));
    let pending_bells = PendingBells::default();
    let callbacks = Callbacks {
        on_pty_write: Some(Box::new({
            let pending = pending_responses.clone();
            move |bytes| pending.lock().unwrap().extend_from_slice(bytes)
        })),
        on_bell: Some(pending_bells.callback()),
        ..Default::default()
    };
    let live_term = Terminal::new(80, 10, 1000, callbacks).unwrap();
    **pty.term.lock().unwrap() = live_term;
    let writer = Capture::default();
    surface.replace_input_writer_for_test(Box::new(writer.clone()));

    let historical = b"codex done\r\n\x1b[c\x1b[c\x1b[c\x07\x1b]9;old note\x07prompt> ";
    let end = 100 + historical.len() as u64;
    let sink = crate::holder_runtime::HolderSink::new(100);
    sink.set_replay_until(end);
    sink.prologue(100, b"pro\x1b[c\r\n");
    sink.data(100, historical);
    // Live output queued right behind the replay must still be answered.
    sink.data(end, b"\x1b[c");

    let mut parser = local_output::LocalOutput::new(
        Arc::default(),
        pending_responses,
        pending_bells,
        None,
        None,
        Some(sink.clone()),
    );
    let mut publish_read = || {
        let count = parser.read(pty, |buf| Ok(sink.read_for_test(buf))).unwrap();
        let pending = parser.take_pending();
        parser.publisher().publish(&surface, pending);
        count
    };
    assert!(publish_read() > 0);
    assert_eq!(sink.confirmed(), end);
    assert!(writer.0.lock().unwrap().is_empty());
    assert_eq!(publish_read(), 3);

    let written = writer.0.lock().unwrap().clone();
    assert_eq!(
        written,
        b"\x1b[?62;22c",
        "only the single live DA1 query after reattach end may reply, got {:?}",
        String::from_utf8_lossy(&written)
    );
    let viewport = surface.with_terminal(|term| term.viewport_text().unwrap()).unwrap();
    assert!(viewport.contains("codex done") && viewport.contains("prompt>"), "{viewport:?}");
    let saw_bell = std::iter::from_fn(|| events.try_recv().ok())
        .any(|event| matches!(event, MuxEvent::Bell(_)));
    assert!(!saw_bell, "replayed BEL must not emit a bell event");
}

/// A respawned shell's seed (the old screen) can end inside a sequence: the
/// old program's last bytes were `ESC [`. The new shell's first live byte must
/// not finish it: `ESC [` + a live `c` is DA1, answered into the new shell as
/// typed input (https://github.com/manaflow-ai/cmux/issues/86067). A live
/// query of the shell's own is still answered.
#[test]
fn a_seed_cut_inside_a_query_is_not_finished_by_the_new_shell() {
    use cmux_holder::link::TerminalSink;

    #[derive(Clone, Default)]
    struct Capture(Arc<Mutex<Vec<u8>>>);
    impl Write for Capture {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let mux = Mux::new_for_test("holder-seed-cut-query", SurfaceOptions::default());
    let surface = Surface::spawn_for_test(
        1,
        SurfaceOptions { cols: 80, rows: 10, ..SurfaceOptions::default() },
        Arc::downgrade(&mux),
    )
    .unwrap();
    let pty = surface.as_pty().unwrap();
    let pending_responses: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));
    let callbacks = Callbacks {
        on_pty_write: Some(Box::new({
            let pending = pending_responses.clone();
            move |bytes| pending.lock().unwrap().extend_from_slice(bytes)
        })),
        ..Default::default()
    };
    **pty.term.lock().unwrap() = Terminal::new(80, 10, 1000, callbacks).unwrap();
    let writer = Capture::default();
    surface.replace_input_writer_for_test(Box::new(writer.clone()));

    // What `HolderService::spawn` hands a new shell's sink.
    let sink = crate::holder_runtime::HolderSink::new(0);
    sink.seed(b"old screen\r\n\x1b[");
    sink.data(0, b"c$ ");

    let mut parser = local_output::LocalOutput::new(
        Arc::default(),
        pending_responses,
        PendingBells::default(),
        None,
        None,
        Some(sink.clone()),
    );
    let mut publish_read = || {
        let count = parser.read(pty, |buf| Ok(sink.read_for_test(buf))).unwrap();
        let pending = parser.take_pending();
        parser.publisher().publish(&surface, pending);
        count
    };
    while sink.confirmed() < 3 {
        assert!(publish_read() > 0, "the seed and the live bytes are read");
    }
    let written = writer.0.lock().unwrap().clone();
    assert!(
        written.is_empty(),
        "the live byte finished the seed's open query: {:?}",
        String::from_utf8_lossy(&written)
    );

    // Control: the shell's own query is answered.
    sink.data(3, b"\x1b[c");
    assert_eq!(publish_read(), 3);
    assert_eq!(writer.0.lock().unwrap().as_slice(), b"\x1b[?62;22c");
}

/// Closing journal capture during a read revokes it. The reader must
/// stop before consuming more bytes, including any buffered live tail.
#[test]
fn holder_replay_stops_when_shutdown_revokes_the_read() {
    use cmux_holder::link::TerminalSink;

    let root = std::env::temp_dir()
        .join(format!("cmux-journal-{}", crate::workspace_registry::new_uuid_v4()));
    std::fs::create_dir(&root).unwrap();
    let mux = Mux::open_persistent("holder-revoke", SurfaceOptions::default(), &root).unwrap();
    let surface =
        Surface::spawn_for_test(1, SurfaceOptions::default(), Arc::downgrade(&mux)).unwrap();
    let pty = surface.as_pty().unwrap();
    assert!(pty.journal_target().is_some());
    let sink = crate::holder_runtime::HolderSink::new(0);
    sink.set_replay_until(3);
    sink.data(0, b"oldlive");
    let mut parser = local_output::LocalOutput::new(
        Arc::default(),
        Arc::default(),
        PendingBells::default(),
        None,
        None,
        Some(sink.clone()),
    );
    let count = parser
        .read(pty, |buf| {
            let n = sink.read_for_test(buf);
            assert!(n > 0);
            assert!(!pty.close_terminal_journal_capture_when_idle(Instant::now()));
            Ok(n)
        })
        .unwrap();
    assert_eq!(count, 0, "the reader must stop on a revoked reservation");
    assert!(parser.take_pending().is_empty());
    assert_eq!(sink.pending().all, b"oldlive");
    let count = parser.read(pty, |_| panic!("read after journal shutdown")).unwrap();
    assert_eq!(count, 0);
    drop(surface);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}
