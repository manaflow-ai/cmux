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

#[test]
fn cmux_next_shell_launch_rechecks_the_directory_without_redirecting_a_program() {
    let path = std::env::temp_dir().join(crate::workspace_registry::new_uuid_v4());
    std::fs::create_dir(&path).unwrap();
    let requested = path.to_string_lossy().into_owned();
    let mut opts = SurfaceOptions { cwd: Some(requested.clone()), ..SurfaceOptions::default() };
    assert_eq!(holder_command(&opts).cwd, requested);
    std::fs::remove_dir(&path).unwrap();
    let default = platform::default_terminal_cwd().unwrap_or_else(|| "/".into());
    assert_eq!(holder_command(&opts).cwd, default);
    opts.command = Some(vec!["/bin/zsh".into()]);
    std::fs::File::create_new(&path).unwrap();
    assert_eq!(holder_command(&opts).cwd, default);
    std::fs::remove_file(&path).unwrap();
    opts.command = Some(vec!["/bin/sh".into(), "-c".into(), "pwd".into()]);
    assert_eq!(holder_command(&opts).cwd, requested);
}

#[test]
fn cmux_next_holder_replay_keeps_a_foreign_directory_out_of_inheritance() {
    let mux = Mux::new_for_test("holder-remote-cwd", SurfaceOptions::default());
    let spawn = |id| {
        let opts = SurfaceOptions { cwd: Some("/tmp".into()), ..SurfaceOptions::default() };
        Surface::spawn_for_test(id, opts, Arc::downgrade(&mux)).unwrap()
    };
    let first = spawn(1);
    assert_eq!(first.inherited_cwd().as_deref(), Some("/tmp"));
    let remote = b"\x1b]1337;RemoteHost=test@other.invalid\x07\x1b]1337;CurrentDir=/usr\x07";
    first.apply_stream_output_for_test(remote).unwrap();
    assert_eq!(first.inherited_cwd(), None);
    let replay = holder_prologue(first.as_pty().unwrap(), 64 * 1024, &mut || {});
    assert!(!replay.is_empty());
    let adopted = spawn(2);
    adopted.apply_stream_output_for_test(&replay).unwrap();
    adopted.apply_stream_output_for_test(b"\x1b]1337;CurrentDir=/usr\x07").unwrap();
    assert_eq!(adopted.inherited_cwd(), None);
    adopted.apply_stream_output_for_test(b"\x1b]7;file://localhost/usr\x07").unwrap();
    assert_eq!(adopted.inherited_cwd().as_deref(), Some("/usr"));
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

#[test]
fn cmux_next_split_holder_prologue_never_publishes_the_remote_path() {
    use cmux_holder::link::TerminalSink;

    let mux = Mux::new_for_test("holder-directory-split", SurfaceOptions::default());
    let first =
        Surface::spawn_for_test(99, SurfaceOptions::default(), Arc::downgrade(&mux)).unwrap();
    first
        .apply_stream_output_for_test(
            b"\x1b]1337;RemoteHost=user@other.invalid\x07\x1b]1337;CurrentDir=/usr\x07",
        )
        .unwrap();
    let prologue = holder_prologue(first.as_pty().unwrap(), 64 * 1024, &mut || {});
    let sink = crate::holder_runtime::HolderSink::new(0);
    sink.prologue(0, &prologue);
    // The sink takes any shell-activity prefix off the wire before parsing.
    let replay = sink.pending().head;
    let marker = crate::terminal_metadata::DirectoryHost::Foreign.marker();
    let at = memchr::memmem::find(&replay, marker).expect("a foreign marker");
    assert!(memchr::memmem::find(&replay[..at], b"\x1b]7;/usr").is_some());

    // Force a publication after the VT's hostless OSC 7, midway through
    // the marker. A later clear cannot undo a write to the relaunch row.
    let adopted = mux.new_workspace(None, Some((80, 24))).unwrap();
    let terminal = adopted.terminal_public_id().unwrap();
    let saved = || {
        let registry = mux.workspace_registry.lock().unwrap();
        let host = registry.terminal_host_id(terminal).unwrap().unwrap();
        registry.terminal_relaunch_record(&host).unwrap().unwrap().cwd
    };
    adopted.apply_stream_output_for_test(b"\x1b]7;file://localhost/tmp\x07").unwrap();
    adopted.publish_pending_directory();
    assert_eq!(saved().as_deref(), Some("/tmp"));
    let mut parser = local_output::LocalOutput::new(
        Arc::default(),
        Arc::default(),
        PendingBells::default(),
        None,
        None,
        Some(sink.clone()),
    );
    let mut read = |limit: usize| {
        let n = parser
            .read(adopted.as_pty().unwrap(), |buf| Ok(sink.read_for_test(&mut buf[..limit])))
            .unwrap();
        assert_eq!(n, limit);
        let events = parser.take_pending();
        parser.publisher().publish(&adopted, events);
        adopted.publish_pending_directory();
        assert_eq!(saved().as_deref(), Some("/tmp"));
    };
    let split = at + marker.len() / 2;
    read(split);
    assert_ne!(adopted.inherited_cwd().as_deref(), Some("/usr"));
    read(replay.len() - split);
    assert_eq!(adopted.inherited_cwd(), None);
    assert_eq!(adopted.presented_directory(), None);
}
