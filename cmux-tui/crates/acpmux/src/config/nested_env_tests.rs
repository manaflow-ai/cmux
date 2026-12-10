/// A tool call's wait cap is that call's alone: neither the daemon a capped call starts nor
/// an agent or background task it runs keeps it (`TURN_SCOPED_ENV`), so a background
/// `cmux-gh wait --timeout 2400` waits its 2400 s and not the starter's 150.
#[test]
fn a_tool_calls_wait_cap_is_caller_scoped() {
    for key in ["GLAEDA_WAIT_CACHE_WARM_S", "TASK_WAIT_MAX_S", "TASK_WAIT_DEADLINE"] {
        assert!(super::is_caller_scoped_key(key), "{key} is one call's");
    }
    // The switch a person sets on purpose (GLAEDA_WAIT_CACHE_WARM=0) is not a call's cap.
    assert!(!super::is_caller_scoped_key("GLAEDA_WAIT_CACHE_WARM"));
}

/// A Chief turn's tool scope is that turn's: a daemon its shell starts never keeps it (the CLI's
/// start drops caller-scoped keys), and a `daemon run` another launcher started with it drops it
/// first. Any other command keeps it (`cmux mcp serve` reads its own list). 2026-12-02: a daemon
/// restarted from a Chief turn's shell gave every chat on the machine only the Chief's tools.
#[test]
fn a_chief_turns_tool_scope_never_stays_in_a_daemon() {
    for key in super::CHIEF_TOOL_SCOPE_ENV {
        assert!(super::is_caller_scoped_key(key), "{key} is one turn's");
    }
    let os = |words: &[&str]| words.iter().map(std::ffi::OsString::from).collect::<Vec<_>>();
    let env = os(&["PATH", "CMUX_MCP_TOOLS", "ACPMUX_AGENT_TOOL_SERVERS", "HOME"]);
    let run = os(&["daemon", "run", "--ready-fd", "12"]);
    assert_eq!(
        super::daemon_start_scrub(&run, env.clone()),
        os(&["CMUX_MCP_TOOLS", "ACPMUX_AGENT_TOOL_SERVERS"])
    );
    assert!(super::daemon_start_scrub(&run, os(&["PATH", "HOME"])).is_empty());
    for other in [os(&["mcp", "serve"]), os(&["daemon", "start"]), os(&["ls"]), os(&[])] {
        assert!(super::daemon_start_scrub(&other, env.clone()).is_empty(), "{other:?}");
    }
}

/// A test suite's git (cmuxterm-hq `hq-pr-suites.sh` and its fixtures) is that suite's: neither
/// the daemon its shell starts nor an agent or background task that daemon runs keeps its
/// repository paths, identity or config files. 2026-12-10, cmux22: a daemon started from such a
/// shell ran every bg task with `GIT_AUTHOR_NAME=t`, `GIT_INDEX_FILE=.git/index` and a
/// `GIT_CONFIG_GLOBAL` under a deleted temp dir; commits went out as `t <t@t>` (cmux#79344).
/// Fails when a GIT_* path, identity or config-file key is let through again.
#[test]
fn a_callers_git_environment_never_reaches_a_daemon_agent_or_bg_task() {
    let leaked = [
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_NOSYSTEM",
        "GIT_CONFIG_PARAMETERS",
        "GIT_AUTHOR_NAME",
        "GIT_AUTHOR_EMAIL",
        "GIT_AUTHOR_DATE",
        "GIT_COMMITTER_NAME",
        "GIT_COMMITTER_EMAIL",
        "GIT_INDEX_FILE",
        "GIT_DIR",
        "GIT_WORK_TREE",
    ];
    for key in leaked {
        assert!(super::is_caller_scoped_key(key), "{key} leaks into bg tasks and agents");
    }
    // Credential wiring is additive and stays; so do ssh and git's own install path.
    for key in ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "GIT_SSH_COMMAND"] {
        assert!(!super::is_caller_scoped_key(key), "{key} is the machine's, not a caller's");
    }
    // A `daemon run` another launcher started with them starts again without them.
    let os = |words: &[&str]| words.iter().map(std::ffi::OsString::from).collect::<Vec<_>>();
    let run = os(&["daemon", "run", "--ready-fd", "12"]);
    let env = os(&["PATH", "GIT_AUTHOR_NAME", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_COUNT", "HOME"]);
    assert_eq!(super::daemon_start_scrub(&run, env), os(&["GIT_AUTHOR_NAME", "GIT_CONFIG_GLOBAL"]));
}
