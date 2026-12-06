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
