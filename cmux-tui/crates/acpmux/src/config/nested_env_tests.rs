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

/// A daemon a git hook started (2026-12-10: a commit's prepare-commit-msg hook asked
/// `acpmux info` while the daemon was down) keeps none of that hook's git context, and so
/// neither does any chat it resumes: the daemon start, the exe swap's successor and every
/// agent command drop `is_caller_scoped_key` names. A person's own git settings (ssh, pager,
/// certificates) and other env stay.
#[test]
fn a_starters_git_context_never_reaches_the_daemon_or_its_chats() {
    for key in [
        "GIT_INDEX_FILE",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_PREFIX",
        "GIT_EXEC_PATH",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_NOSYSTEM",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_KEY_0",
        "GIT_CONFIG_VALUE_2",
        "GIT_AUTHOR_NAME",
        "GIT_AUTHOR_EMAIL",
        "GIT_AUTHOR_DATE",
        "GIT_COMMITTER_NAME",
        "GIT_EDITOR",
        "LANE_GIT_GUARD_ACTIVE",
        "LANE_GIT_GUARD_PID",
    ] {
        assert!(super::is_caller_scoped_key(key), "{key} is one process's git context");
    }
    let kept = ["GIT_SSH_COMMAND", "GIT_SSH", "GIT_TERMINAL_PROMPT", "GIT_PAGER", "PATH", "HOME"];
    for key in kept.into_iter().chain(["GITHUB_TOKEN"]) {
        assert!(!super::is_caller_scoped_key(key), "{key} is not a starter's");
    }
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
    for start in [
        run.clone(),
        os(&["daemon"]),
        os(&["--json", "daemon", "run"]),
        os(&["daemon", "--suppress-reads", "run"]),
        os(&["--json", "daemon-run"]),
    ] {
        assert_eq!(
            super::daemon_start_scrub(&start, env.clone()),
            os(&["CMUX_MCP_TOOLS", "ACPMUX_AGENT_TOOL_SERVERS"]),
            "{start:?}"
        );
    }
    assert!(super::daemon_start_scrub(&run, os(&["PATH", "HOME"])).is_empty());
    for other in [os(&["mcp", "serve"]), os(&["daemon", "start"]), os(&["ls"]), os(&[])] {
        assert!(super::daemon_start_scrub(&other, env.clone()).is_empty(), "{other:?}");
    }
}
