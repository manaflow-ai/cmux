use super::*;

fn os(args: &[&str]) -> Vec<OsString> {
    args.iter().map(OsString::from).collect()
}

#[test]
fn the_agent_router_recognizes_every_engine_command_and_alias() {
    // Build the full grammar on the CLI stack. Run the router on the normal test thread.
    let words = std::thread::Builder::new()
        .stack_size(WORKER_STACK_BYTES)
        .spawn(|| {
            Cli::command()
                .get_subcommands()
                .flat_map(|cmd| {
                    std::iter::once(cmd.get_name()).chain(cmd.get_all_aliases()).map(str::to_owned)
                })
                .collect::<Vec<_>>()
        })
        .unwrap()
        .join()
        .unwrap();
    for word in &words {
        assert!(is_command(word), "{word}");
    }
    for &alias in aliases::GROUPS.iter().flat_map(|group| group.iter()) {
        assert!(words.iter().any(|word| word == alias), "unregistered alias {alias}");
    }
    for word in ["stop", "--skill", "--guide"] {
        assert!(is_command(word), "{word}");
    }
    for word in ["", "unknown-command", "open-terminal-as-chat"] {
        assert!(!is_command(word), "{word}");
    }
}

#[test]
fn an_agent_s_guess_at_a_session_s_events_runs_session_tail() {
    use clap::Parser as _;
    // The words an agent tried for interim-coord's events (Leo's screenshot, 2026-11-21):
    // `events NAME --tail 25` and `log NAME`, both "unrecognized subcommand" before.
    let parse = |args: &[&str]| {
        let argv: Vec<OsString> =
            std::iter::once("acpmux").chain(args.iter().copied()).map(Into::into).collect();
        std::thread::Builder::new()
            .stack_size(WORKER_STACK_BYTES)
            .spawn(move || {
                let cli = Cli::try_parse_from(argv).unwrap_or_else(|e| panic!("{e}"));
                match cli.command.map(flatten) {
                    Some(Command::Tail(args)) => (
                        args.sessions.into_iter().next().unwrap_or_default(),
                        args.last,
                        args.follow,
                    ),
                    _ => panic!("not tail"),
                }
            })
            .unwrap()
            .join()
            .unwrap()
    };
    assert_eq!(
        parse(&["events", "interim-coord", "--tail", "25"]),
        ("interim-coord".into(), 25, false)
    );
    assert_eq!(parse(&["log", "coord"]), ("coord".into(), 50, false));
    assert_eq!(parse(&["logs", "coord", "-n", "5", "-f"]), ("coord".into(), 5, true));
    assert_eq!(parse(&["session", "tail", "coord", "--tail", "7"]), ("coord".into(), 7, false));
    for word in ["events", "log", "logs"] {
        assert!(is_command(word), "{word}");
    }
}

#[test]
fn a_stdio_mcp_server_runs_on_a_small_runtime() {
    for name in [
        "acpmux-mcp",
        "subsession-mcp",
        "forum-mcp",
        "offer-mcp",
        "secret-mcp",
        "computer-use-mcp",
        "repo-mcp",
        "hosted-mcp",
        "github-mcp",
    ] {
        assert_eq!(runtime_workers(&os(&[name])), Some(MCP_WORKERS), "{name}");
        assert_eq!(runtime_workers(&os(&["--json", name])), Some(MCP_WORKERS), "{name}");
    }
    let bridge = os(&["bridge", "mcp", "--as", "codex-desktop"]);
    assert_eq!(runtime_workers(&bridge), Some(MCP_WORKERS));
    // acpmux's own servers in one process per chat: one worker.
    assert_eq!(runtime_workers(&os(&["tools-mcp"])), Some(TOOLS_MCP_WORKERS));
    assert_eq!(runtime(&os(&["tools-mcp"])).unwrap().metrics().num_workers(), 1);
}

#[test]
fn every_other_command_keeps_the_default_runtime() {
    for args in [
        &["ls"][..],
        &["daemon", "run"],
        &["send", "forum-mcp"],
        &[],
        &["--json"],
        &["bridge", "inbox"],
    ] {
        assert_eq!(runtime_workers(&os(args)), None, "{args:?}");
    }
}

/// The worker count each command line runs with, read as `main` reads it: the word rule, then
/// the parsed command (on the CLI's stack, as the grammar needs).
fn workers_of(args: &[&str]) -> Option<usize> {
    let args = os(args);
    std::thread::Builder::new()
        .stack_size(WORKER_STACK_BYTES)
        .spawn(move || {
            use clap::Parser as _;
            let mut argv = vec![OsString::from("acpmux")];
            argv.extend(args.iter().cloned());
            let cli = Cli::try_parse_from(argv).unwrap();
            workers_for(runtime_workers(&args), cli.command.map(flatten).as_ref())
        })
        .unwrap()
        .join()
        .unwrap()
}

#[test]
fn a_one_shot_call_runs_on_one_worker_not_one_per_core() {
    for args in [
        &["ls"][..],
        &["--json", "ls"],
        &["send", "--no-wait", "worker", "hello"],
        &["send", "worker", "hello"],
        &["register", "duress-reg-1"],
        &["status"],
        &["info", "worker"],
        &["last", "worker"],
        &["pending"],
    ] {
        assert_eq!(workers_of(args), Some(ONE_SHOT_WORKERS), "{args:?}");
    }
    assert_eq!(runtime_with(false, Some(ONE_SHOT_WORKERS)).unwrap().metrics().num_workers(), 1);
    // The daemon, the terminal UI and every other command keep tokio's default.
    for args in [&["daemon", "run"][..], &[], &["--json"], &["attach", "worker"]] {
        assert_eq!(workers_of(args), None, "{args:?}");
    }
    // The word rule still wins: a stdio MCP server keeps its two.
    assert_eq!(workers_of(&["forum-mcp"]), Some(MCP_WORKERS));
    // Short-lived client/metadata commands also run on one worker instead of one per core.
    for args in [
        &["daemon", "status"][..],
        &["daemon", "handoff-check"],
        &["capabilities"],
        &["models"],
        &["harnesses"],
        &["cancel", "worker"],
        &["gh-read", "repos/o/r/pulls/1"],
    ] {
        assert_eq!(workers_of(args), Some(ONE_SHOT_WORKERS), "{args:?}");
    }
}

#[test]
fn bare_version_fast_path_and_help_detection_match_clap() {
    assert!(is_bare_version_call(&os(&["--version"])));
    assert!(is_bare_version_call(&os(&["-V"])));
    assert!(!is_bare_version_call(&os(&[])));
    assert!(!is_bare_version_call(&os(&["ls", "--version"])));
    assert!(!is_bare_version_call(&os(&["--json", "--version"])));

    // Exact parity between fast-path output and clap's DisplayVersion formatting.
    let expected = format!("acpmux {}\n", crate::hub::version_line());
    let rendered = Cli::command().name("acpmux").render_version();
    assert_eq!(rendered, expected);

    // Help detection triggers once before `--` and ignores flags after `--`.
    assert!(wants_help(&os(&["acpmux", "--help"]), 1));
    assert!(wants_help(&os(&["acpmux", "ls", "-h"]), 1));
    assert!(wants_help(&os(&["acpmux", "help", "ls"]), 1));
    assert!(!wants_help(&os(&["acpmux", "ls"]), 1));
    assert!(!wants_help(&os(&["acpmux", "send", "w", "--", "--help"]), 1));
}

/// The client bound kind each command line runs with (`one_shot_kind`), parsed as `main` does.
fn kind_of(args: &[&str]) -> Option<crate::client_deadline::Kind> {
    let args = os(args);
    std::thread::Builder::new()
        .stack_size(WORKER_STACK_BYTES)
        .spawn(move || {
            use clap::Parser as _;
            let mut argv = vec![OsString::from("acpmux")];
            argv.extend(args.iter().cloned());
            let cli = Cli::try_parse_from(argv).unwrap();
            cli.command.map(flatten).as_ref().and_then(crate::cli::one_shot::one_shot_kind)
        })
        .unwrap()
        .join()
        .unwrap()
}

/// A `gh-read` a script runs never stands as the waiter that SIGTERMs a stalled daemon: it is
/// bounded like a write, so past the bound it reports the daemon not answering instead
/// (`daemon/connect.rs` `wait_on_holder`). 2026-12-06: one did, and every GUI chat dropped.
#[test]
fn a_github_call_never_replaces_a_stalled_daemon() {
    use crate::client_deadline::Kind;
    assert_eq!(kind_of(&["gh-read", "repos/o/r/pulls/1"]), Some(Kind::Write));
    let fresh = ["gh-read", "repos/o/r/actions/runs/1", "--fresh", "30"];
    assert_eq!(kind_of(&fresh), Some(Kind::Write));
    let json = ["--json", "gh-read", "repos/o/r/pulls/1", "--fresh", "0"];
    assert_eq!(kind_of(&json), Some(Kind::Write));
    // Unchanged: reads stay reads, and a start or the terminal UI stays unbounded.
    assert_eq!(kind_of(&["ls"]), Some(Kind::Read));
    assert_eq!(kind_of(&["send", "worker", "hello"]), Some(Kind::Write));
    for args in [&["daemon", "run"][..], &[], &["--json"], &["attach", "worker"]] {
        assert_eq!(kind_of(args), None, "{args:?}");
    }
}

#[test]
fn the_small_runtime_has_its_workers_and_not_one_per_core() {
    let small = runtime(&os(&["forum-mcp"])).unwrap();
    assert_eq!(small.metrics().num_workers(), MCP_WORKERS);
    // Every other command keeps tokio's default: one worker per core.
    let default = runtime(&os(&["ls"])).unwrap();
    if std::thread::available_parallelism().unwrap().get() > MCP_WORKERS {
        assert!(default.metrics().num_workers() > MCP_WORKERS);
    }
}

/// `acpmux sessions ls`, `session list`, `agent ls`, `agents ls` and a bare `sessions` are `ls`
/// with their filters kept (ask-cbd4994acf); a session verb or `sessions NAME` is left alone.
#[test]
fn a_session_list_under_a_group_word_is_ls() {
    let rewrite = |args: &[&str]| {
        let mut argv: Vec<OsString> =
            std::iter::once("acpmux").chain(args.iter().copied()).map(Into::into).collect();
        let at = command_index(&argv);
        let changed = list_group_is_ls(&mut argv, at);
        let words: Vec<String> =
            argv.iter().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
        (changed, words.join(" "))
    };
    assert_eq!(rewrite(&["sessions", "ls"]), (true, "ls".into()));
    assert_eq!(rewrite(&["session", "list", "--all"]), (true, "list --all".into()));
    assert_eq!(rewrite(&["agent", "ls", "lane"]), (true, "ls lane".into()));
    assert_eq!(rewrite(&["agents", "ls"]), (true, "ls".into()));
    assert_eq!(rewrite(&["--json", "sessions", "ls"]), (true, "--json ls".into()));
    assert_eq!(rewrite(&["sessions"]), (true, "ls".into()));
    assert_eq!(rewrite(&["sessions", "--all"]), (true, "ls --all".into()));
    assert_eq!(rewrite(&["session", "stop", "lane"]), (false, "session stop lane".into()));
    assert_eq!(rewrite(&["session"]), (false, "session".into()));
    assert_eq!(rewrite(&["chats", "ls"]), (false, "chats ls".into()));
    assert_eq!(rewrite(&["ls", "session"]), (false, "ls session".into()));
}

#[test]
fn daemon_blocking_pool_cap_clamps_and_serves_concurrent_bursts() {
    assert_eq!(daemon_max_blocking_threads(1), 64);
    assert_eq!(daemon_max_blocking_threads(4), 64);
    assert_eq!(daemon_max_blocking_threads(15), 64);
    assert_eq!(daemon_max_blocking_threads(16), 64);
    assert_eq!(daemon_max_blocking_threads(24), 96);
    assert_eq!(daemon_max_blocking_threads(32), 128);
    assert_eq!(daemon_max_blocking_threads(64), 128);

    // Verify bounded blocking pools handle a burst exceeding their cap without deadlocking.
    for rt in
        [runtime_with(false, None).unwrap(), runtime_with(false, Some(ONE_SHOT_WORKERS)).unwrap()]
    {
        let sum: usize = rt.block_on(async {
            let mut handles = Vec::with_capacity(64);
            for i in 0..64 {
                handles.push(tokio::task::spawn_blocking(move || i));
            }
            let mut total = 0;
            for h in handles {
                total += h.await.unwrap();
            }
            total
        });
        assert_eq!(sum, (0..64).sum::<usize>());
    }
}
