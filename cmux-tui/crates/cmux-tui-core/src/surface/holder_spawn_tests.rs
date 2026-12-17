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

/// Queries the restored screens of https://github.com/manaflow-ai/cmux/issues/86067 held:
/// XTVERSION, DA1, XTWINOPS 14/16/18 t, DECRQM 2026, an OSC 11 color query, CPR, a Kitty
/// graphics query and the OSC 7501 support query (Claude Code and Neovim send them at start).
const OLD_QUERIES: &[u8] = b"\x1b[>q\x1b[c\x1b[14t\x1b[16t\x1b[18t\x1b[?2026$p\x1b]11;?\x1b\\\x1b[6n\
\x1b_Gi=31,a=q;AAAA\x1b\\\x1b]7501;?\x1b\\";
/// The live shell's own query: DSR 5n, which none of [`OLD_QUERIES`] is.
const LIVE_QUERY: &[u8] = b"\x1b[5n";

/// What a terminal that writes its replies answers to `bytes`.
fn replies_to(bytes: &[u8]) -> Vec<u8> {
    let replies = Arc::new(Mutex::new(Vec::new()));
    let callbacks = ghostty_vt::Callbacks {
        on_pty_write: Some(Box::new({
            let replies = replies.clone();
            move |bytes| replies.lock().unwrap().extend_from_slice(bytes)
        })),
        ..Default::default()
    };
    let mut terminal = ghostty_vt::Terminal::new(80, 24, 100, callbacks).unwrap();
    terminal.vt_write(bytes);
    drop(terminal);
    std::mem::take(&mut *replies.lock().unwrap())
}

/// A raw PTY pair: the custody master (non-blocking, as the holder leaves
/// it) and the slave end, where the shell would read its input.
fn raw_pty() -> (std::os::fd::OwnedFd, std::fs::File) {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    let (mut master, mut slave) = (-1, -1);
    // SAFETY: out-pointers to live locals; default termios and size.
    let opened = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        )
    };
    assert_eq!(opened, 0, "openpty: {}", std::io::Error::last_os_error());
    // SAFETY: openpty returned two fresh descriptors this test owns.
    let (master, slave) = unsafe { (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave)) };
    // SAFETY: termios and fcntl calls on descriptors this test owns.
    unsafe {
        let mut termios: libc::termios = std::mem::zeroed();
        assert_eq!(libc::tcgetattr(slave.as_raw_fd(), &mut termios), 0);
        libc::cfmakeraw(&mut termios);
        assert_eq!(libc::tcsetattr(slave.as_raw_fd(), libc::TCSANOW, &termios), 0);
        for fd in [master.as_raw_fd(), slave.as_raw_fd()] {
            let flags = libc::fcntl(fd, libc::F_GETFL);
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }
    (master, std::fs::File::from(slave))
}

/// Everything the shell reads on `slave` until its input ends with
/// `last`, or 10 s pass.
fn shell_input_through(slave: &mut std::fs::File, last: &[u8]) -> Vec<u8> {
    use std::os::fd::AsRawFd;
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut input = Vec::new();
    let mut buf = [0u8; 4096];
    while !input.ends_with(last) {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        let mut poll = libc::pollfd { fd: slave.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        let timeout = i32::try_from(left.as_millis()).unwrap_or(i32::MAX);
        // SAFETY: one live pollfd for a descriptor this test owns.
        if unsafe { libc::poll(&mut poll, 1, timeout) } <= 0 {
            continue;
        }
        match slave.read(&mut buf) {
            Ok(n) => input.extend_from_slice(&buf[..n]),
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
            Err(error) => panic!("read the shell's input: {error}"),
        }
    }
    input
}

/// A holder terminal whose output is `sink`, parsed by a real surface
/// (the daemon's parser and its reply path), and the slave end of its PTY.
fn holder_surface(
    name: &str,
    sink: Arc<crate::holder_runtime::HolderSink>,
) -> (Arc<Surface>, std::fs::File, PathBuf) {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.subsec_nanos());
    let root = std::env::temp_dir().join(format!("{name}-{}-{stamp}", std::process::id()));
    let (master, slave) = raw_pty();
    let terminal = HolderTerminal::for_test(master, sink, &root).unwrap();
    let opts = SurfaceOptions { cols: 80, rows: 24, ..SurfaceOptions::default() };
    let surface = Surface::run_on_holder(
        &terminal,
        LocalSpawn {
            id: 1,
            initial_geometry: geometry(&opts, (8, 16)),
            opts,
            mux: Weak::new(),
            terminal_public_id: None,
            kitty_reservation: None,
            initial_kitty_limits: KittyGraphicsLimits::default(),
            resource_identity: None,
            lifetime: PtyLifetime::SessionOwned,
            cell_pixels: (8, 16),
            host_identity: None,
        },
        (vec!["/bin/sh".to_string()], None),
    )
    .unwrap();
    (surface, slave, root)
}

/// https://github.com/manaflow-ai/cmux/issues/86067: a respawned terminal's seed (its old
/// screen) is parsed for the screen, but the queries in it are never answered into the new
/// shell's input, where they were typed before the resume command. The shell's own live
/// query is still answered.
#[test]
fn a_respawn_seed_answers_no_query_into_the_new_shell() {
    use cmux_holder::link::TerminalSink;
    assert!(!replies_to(OLD_QUERIES).is_empty(), "the old queries draw replies");
    let live_reply = replies_to(LIVE_QUERY);
    assert!(!live_reply.is_empty(), "the live query draws a reply");
    let sink = crate::holder_runtime::HolderSink::new(0);
    let mut seed = b"old screen\r\n".to_vec();
    seed.extend_from_slice(OLD_QUERIES);
    seed.extend_from_slice(b"\r\nclaude was here\r\n");
    sink.prepend(&seed);
    let (surface, mut slave, root) = holder_surface("cmux-replay-seed", sink.clone());
    sink.data(0, b"$ ");
    sink.data(2, LIVE_QUERY);
    let input = shell_input_through(&mut slave, &live_reply);
    assert_eq!(
        String::from_utf8_lossy(&input),
        String::from_utf8_lossy(&live_reply),
        "the new shell's input holds only the answer to its own query"
    );
    let screen = surface.with_terminal(|term| term.plain_text().unwrap()).unwrap();
    assert!(screen.contains("claude was here"), "the seed still shows: {screen:?}");
    // Control: this surface's own parser answers the same queries when they are live output,
    // so the silence above is the replay's, not a parser that answers nothing.
    let mut offset = 2 + LIVE_QUERY.len() as u64;
    sink.data(offset, OLD_QUERIES);
    offset += OLD_QUERIES.len() as u64;
    sink.data(offset, LIVE_QUERY);
    offset += LIVE_QUERY.len() as u64;
    let live = shell_input_through(&mut slave, &live_reply);
    let da1 = replies_to(b"\x1b[c");
    assert!(
        live.windows(da1.len()).any(|window| window == da1) && live.len() > live_reply.len(),
        "live, the old queries are answered: {:?}",
        String::from_utf8_lossy(&live)
    );
    sink.exit(cmux_holder::ExitStatus::Exited(0), offset);
    drop(surface);
    let _ = std::fs::remove_dir_all(&root);
}

/// A restarted daemon re-attaching to a holder terminal parses the holder's ring from its
/// oldest byte, raw output with the queries the old programs sent: the daemon that parsed it
/// first answered them. Replayed, they reach the shell's input as typed text, so only what
/// arrives after the ring's listed end is answered.
#[test]
fn a_reattached_holder_ring_answers_no_query_again() {
    use cmux_holder::link::TerminalSink;
    let live_reply = replies_to(LIVE_QUERY);
    let sink = crate::holder_runtime::HolderSink::new(0);
    let mut ring = b"$ nvim\r\n".to_vec();
    ring.extend_from_slice(OLD_QUERIES);
    ring.extend_from_slice(b"\r\nnvim was here\r\n$ ");
    let end = ring.len() as u64;
    sink.replay_through(end);
    sink.data(0, &ring);
    let (surface, mut slave, root) = holder_surface("cmux-replay-ring", sink.clone());
    sink.data(end, LIVE_QUERY);
    let input = shell_input_through(&mut slave, &live_reply);
    assert_eq!(
        String::from_utf8_lossy(&input),
        String::from_utf8_lossy(&live_reply),
        "the shell's input holds only the answer to the query sent after the re-attach"
    );
    let screen = surface.with_terminal(|term| term.plain_text().unwrap()).unwrap();
    assert!(screen.contains("nvim was here"), "the ring still shows: {screen:?}");
    sink.exit(cmux_holder::ExitStatus::Exited(0), end + LIVE_QUERY.len() as u64);
    drop(surface);
    let _ = std::fs::remove_dir_all(&root);
}
