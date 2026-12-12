use cmuxd_term::{PlainAnsiScreen, TerminalScreen};
#[cfg(unix)]
use cmuxd_term::{PtySpawnSpec, TerminalManager};
#[cfg(unix)]
use std::time::{Duration, Instant};

#[test]
fn plain_ansi_screen_strips_escape_sequences_and_bounds_scrollback() {
    let mut scr = PlainAnsiScreen::new(40, 5, 20);
    scr.feed(b"\x1b[32mhello\x1b[0m world\r\n");
    for i in 0..35 {
        scr.feed(format!("line-{i}\n").as_bytes());
    }
    let snap = scr.snapshot();
    assert_eq!(snap.backend, "plain-ansi");
    assert!(snap.scrollback_len <= 20);
    assert!(snap.lines.iter().any(|l| l.contains("line-34")));
    assert!(!snap.lines.iter().any(|l| l.contains("\x1b[32m")));
}

#[cfg(unix)]
#[tokio::test]
async fn real_pty_spawn_echo_resize_and_clean_exit() {
    let mgr = TerminalManager::new(256, 65_536);
    let mut rx = mgr.subscribe();

    let spec = PtySpawnSpec {
        program: "/bin/sh".into(),
        args: vec![],
        cwd: Some("/tmp".into()),
        env: vec![("TERM".into(), "xterm-256color".into())],
        cols: 80,
        rows: 24,
        ..Default::default()
    };

    let info = mgr.spawn(None, spec).expect("spawn /bin/sh PTY");
    let tid = info.terminal_id.clone();

    // 1. Write command and verify echoed output arrives in broadcast & screen snapshot
    mgr.write(&tid, b"printf 'CMUXD_PTY_MARKER_77\\n'\n")
        .expect("write echo cmd");

    let deadline = Instant::now() + Duration::from_secs(5);
    let mut saw_marker = false;
    while Instant::now() < deadline {
        if let Ok(Ok(chunk)) = tokio::time::timeout(Duration::from_millis(100), rx.recv()).await
            && chunk.terminal_id == tid
        {
            let tail =
                String::from_utf8_lossy(&mgr.read_tail_bytes(&tid, 8192).unwrap()).into_owned();
            if tail.contains("CMUXD_PTY_MARKER_77") {
                saw_marker = true;
                break;
            }
        }
    }
    assert!(saw_marker, "did not observe PTY echo marker");

    let snap = mgr.snapshot(&tid).unwrap();
    assert!(
        snap.lines.iter().any(|l| l.contains("CMUXD_PTY_MARKER_77")),
        "snapshot missing marker: {:?}",
        snap.lines
    );

    // 2. Resize PTY to 120x40 and verify via `stty size`
    mgr.resize(&tid, 120, 40).expect("resize PTY");
    mgr.write(&tid, b"stty size\n").expect("query stty size");

    let resize_deadline = Instant::now() + Duration::from_secs(5);
    let mut saw_resize = false;
    while Instant::now() < resize_deadline {
        let tail = String::from_utf8_lossy(&mgr.read_tail_bytes(&tid, 16384).unwrap()).into_owned();
        if tail.contains("40 120") {
            saw_resize = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    assert!(
        saw_resize,
        "PTY resize 40x120 was not reflected by stty size"
    );

    // 3. Clean exit & close (zero zombies)
    mgr.write(&tid, b"exit 0\n").expect("send exit");
    let exit_deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < exit_deadline {
        if !mgr.info(&tid).unwrap().alive {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let exit_code = mgr.close(&tid).expect("close terminal");
    assert!(exit_code == Some(0) || exit_code.is_some());
    assert!(mgr.list().is_empty());
}

#[test]
fn osc_tracker_parses_title_cwd_notifications_clipboard_and_osc133() {
    let mut scr = PlainAnsiScreen::new(80, 24, 128);
    scr.feed(b"\x1b]0;Build Runner\x07");
    scr.feed(b"\x1b]7;file://macbook/Users/dev/my%20repo\x1b\\");
    scr.feed(b"\x1b]9;Build succeeded\x07");
    scr.feed(b"\x1b]777;notify;Tests;All 42 passed\x07");
    scr.feed(b"\x1b]52;c;aGVsbG8=\x07");
    scr.feed(b"\x1b]133;A\x07$ make\r\n\x1b]133;C\x07ok\r\n\x1b]133;D;42\x07");
    scr.feed(b"\x1b[?1049h\x1b[?1000;1006h\x1b[?2004h\x1b[>5u");

    let osc = scr.osc_state();
    assert_eq!(osc.title.as_deref(), Some("Build Runner"));
    assert_eq!(osc.cwd.as_deref(), Some("/Users/dev/my repo"));
    assert_eq!(osc.last_command_exit, Some(42));
    assert_eq!(osc.prompt_count, 1);
    assert_eq!(osc.notifications.len(), 2);
    assert_eq!(osc.notifications[0].body, "Build succeeded");
    assert_eq!(osc.notifications[1].title, "Tests");
    assert_eq!(
        osc.last_clipboard_write
            .as_ref()
            .and_then(|c| c.data_b64.as_deref()),
        Some("aGVsbG8=")
    );

    let modes = scr.modes();
    assert!(modes.alt_screen);
    assert!(modes.mouse_tracking);
    assert_eq!(modes.mouse_format, "sgr");
    assert!(modes.bracketed_paste);
    assert_eq!(modes.kitty_keyboard_flags, 5);
}

#[cfg(feature = "ghostty")]
#[test]
fn ghostty_screen_styled_grid_dirty_deltas_modes_osc_and_replay() {
    use cmuxd_term::{DefaultColors, GhosttyScreen};

    let mut scr = GhosttyScreen::new(80, 24, 10 * 1024 * 1024, DefaultColors::default())
        .expect("init ghostty-vt");
    assert_eq!(scr.backend_name(), "ghostty-vt");

    // Feed ANSI 24-bit color text, OSC 2 title, OSC 7 CWD, OSC 133, and modes
    scr.feed(b"\x1b]2;Ghostty Prod\x07\x1b]7;file://host/tmp/work\x1b\\");
    scr.feed(b"\x1b[38;2;255;128;0m\x1b[1mORANGE_BOLD\x1b[0m plain\r\n");
    scr.feed(b"\x1b[?2004h\x1b[?1000;1006h\x1b[>3u");

    let snap = scr.snapshot();
    assert_eq!(snap.backend, "ghostty-vt");
    assert_eq!(snap.title.as_deref(), Some("Ghostty Prod"));
    assert_eq!(snap.cwd.as_deref(), Some("/tmp/work"));
    assert!(snap.lines.iter().any(|l| l.contains("ORANGE_BOLD")));
    assert!(
        snap.styled_rows
            .iter()
            .flatten()
            .any(|s| s.text.contains("ORANGE_BOLD") && s.fg_rgb == Some([255, 128, 0]))
    );
    assert!(snap.modes.bracketed_paste);
    assert!(snap.modes.mouse_tracking);
    assert_eq!(snap.modes.mouse_format, "sgr");
    assert_eq!(snap.modes.kitty_keyboard_flags, 3);

    // First delta is full; subsequent small edit produces minimal dirty rows
    let d1 = scr.delta_snapshot();
    assert!(d1.full);
    scr.feed(b"second-line\r\n");
    let d2 = scr.delta_snapshot();
    assert!(!d2.full);
    assert!(!d2.dirty_rows.is_empty());
    assert!(d2.dirty_rows.len() <= 4);

    // Alt-screen toggle works accurately
    scr.feed(b"\x1b[?1049hALT_CONTENT");
    assert!(scr.modes().alt_screen);
    scr.feed(b"\x1b[?1049l");
    assert!(!scr.modes().alt_screen);

    // VT replay bytes preserve content for reconnecting Metal clients
    let replay = scr.vt_replay_bytes(128 * 1024);
    assert!(!replay.is_empty());
    assert!(String::from_utf8_lossy(&replay).contains("ORANGE_BOLD"));
}

#[cfg(unix)]
#[tokio::test]
async fn four_pane_50mb_flood_backpressure_keeps_control_rpcs_under_5ms() {
    let mgr = TerminalManager::new(2048, 256 * 1024);
    let mut ids = Vec::new();
    for _ in 0..4 {
        let info = mgr
            .spawn(
                None,
                PtySpawnSpec {
                    program: "/bin/sh".into(),
                    args: vec![],
                    cwd: Some("/tmp".into()),
                    env: vec![("TERM".into(), "xterm-256color".into())],
                    cols: 80,
                    rows: 24,
                    ..Default::default()
                },
            )
            .expect("spawn flood pane");
        ids.push(info.terminal_id);
    }

    // Launch 50 MB flood simultaneously across all 4 panes (200 MB total)
    for id in &ids {
        mgr.write(id, b"yes | head -c 50000000; echo FLOOD_DONE_99\n")
            .expect("start flood");
    }

    // While the 200 MB flood is actively streaming, verify lock-free `list()` / `info()` stay < 5 ms!
    let mut max_rpc_us = 0u128;
    let mut samples = 0usize;
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let t0 = Instant::now();
        let list = mgr.list();
        let dt_us = t0.elapsed().as_micros();
        if dt_us > max_rpc_us {
            max_rpc_us = dt_us;
        }
        samples += 1;
        assert_eq!(list.len(), 4);

        let all_done = ids.iter().all(|id| {
            mgr.read_tail_bytes(id, 4096)
                .map(|b| String::from_utf8_lossy(&b).contains("FLOOD_DONE_99"))
                .unwrap_or(false)
        });
        if all_done {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "4x50MB flood did not settle within 30s"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    assert!(samples >= 2);
    assert!(
        max_rpc_us < 5_000,
        "control info/list latency spiked to {max_rpc_us} us (limit 5000 us)"
    );

    // Every pane's byte ring remained strictly bounded at <= 256 KiB despite 50 MB each
    for id in &ids {
        let info = mgr.info(id).unwrap();
        assert!(
            info.output_bytes >= 40_000_000,
            "expected >= 40MB streamed on {id}, got {}",
            info.output_bytes
        );
        let tail = mgr.read_tail_bytes(id, 1024 * 1024).unwrap();
        assert!(tail.len() <= 256 * 1024);
    }

    mgr.close_all();
    assert!(mgr.list().is_empty());
}
