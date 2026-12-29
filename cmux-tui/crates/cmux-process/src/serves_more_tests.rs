use super::*;

fn process(pid: u32, parent: u32, argv: &str, names: &[&str]) -> Process {
    Process {
        pid,
        parent,
        argv: argv.split(' ').map(str::to_owned).collect(),
        names: names.iter().map(|&n| n.to_owned()).collect(),
    }
}

#[test]
fn cmuxs_own_processes_are_known_by_their_words() {
    for argv in [
        "/opt/cmux/current/bin/cmux --headless --state /s",
        "/home/u/.cmux/bin/cmux-tui server start --session cloud",
        "cmux remote-sidecar --session s --mux-socket /m",
        "cmux host serve --listen 127.0.0.1:0",
        "cmux host run --mode system",
        "cmux link serve --state-dir /s",
        "cmux-rd linux-host run",
        "acpmux daemon run --take-over",
        "cmux-tui __terminal-host --bootstrap-stdio --owner -:-@1",
        "/opt/cmux/store/9d74/cmux-tui daemon run",
        "/opt/cmux/store/9d74/cmux-tui __agent-host /h",
        "acpmux codex-pool-serve /s -- codex app-server",
        "/opt/brain host --daemon-socket /d --mux-home /m",
    ] {
        assert!(serves_more(&process(1, 0, argv, &[]).argv), "{argv}");
    }
    for argv in [
        "sleep 60",
        "chrome --headless",
        "sh -c cmux --headless",
        "cmux host ls",
        "acpmux codex-link -- codex app-server",
        "node server start",
    ] {
        assert!(!serves_more(&process(1, 0, argv, &[]).argv), "{argv}");
    }
}

/// An owner from before, its terminals and what runs in them are not the chat's, whoever their
/// parent is now; what the agent started is, in a terminal of the person's or not.
#[test]
fn an_owners_terminals_are_held_with_it() {
    let (terminal, mark) = ("CMUX_TUI_TERMINAL_ID", "ACPMUX_SESSION_ID");
    let listed = [
        process(10, 1, "cmux --headless", &[mark]),
        process(11, 10, "zsh", &[terminal]),
        process(12, 11, "vim", &[]),
        process(13, 1, "server-the-person-started", &[terminal]),
        process(20, 1, "node agent.js", &[terminal, mark]),
        process(21, 20, "sleep 60", &[]),
        process(22, 1, "sleep 60", &[]),
        process(30, 9, "zsh", &[]),
    ];
    let held = |moved: &[u32]| held(&listed, &moved.iter().copied().collect(), &[mark]);
    assert_eq!(held(&[]), [10, 11, 12, 13].into());
    // Started by one that already moved.
    assert_eq!(held(&[9]), [10, 11, 12, 13, 30].into());
}
