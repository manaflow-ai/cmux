use super::*;

fn process(pid: u32, ppid: u32, command: &str) -> Proc {
    Proc { pid, ppid, command: command.to_owned() }
}

/// Only the family's own program is a terminal agent: by the command's own word, also behind a
/// runtime or a path with a space in it, never by an argument that names it. A pid that names
/// nothing is an agent that already ended.
#[test]
fn only_the_familys_own_program_is_a_terminal_agent() {
    let procs = [
        process(10, 1, "/Users/me/.local/bin/agy --conversation abc"),
        process(11, 1, "node /opt/tools/agy"),
        process(12, 1, "/Applications/My Apps/bin/agy"),
        process(13, 1, "-zsh"),
        process(14, 1, "vim notes-about-agy.md"),
        process(15, 1, "claude --resume abc"),
        process(16, 1, "node --no-warnings /opt/tools/agy --conversation abc"),
        process(17, 1, "vim agy"),
        process(18, 1, "brew upgrade agy"),
        process(19, 1, "/usr/bin/vim agy"),
        process(30, 1, "node build.js agy"),
        process(31, 1, "/usr/bin/less -R notes/agy"),
        process(32, 1, "/bin/cat notes/agy"),
        process(33, 1, "/bin/sh /opt/tools/agy --conversation abc"),
        process(34, 1, "sh -c vim agy"),
    ];
    for pid in [10, 11, 12, 16, 33] {
        assert_eq!(target("antigravity", pid, &procs), Target::Agent, "pid {pid}");
    }
    // A command that only names the program runs something else: it is never signalled.
    for pid in [17, 18, 19, 30, 31, 32, 34] {
        assert!(matches!(target("antigravity", pid, &procs), Target::Other(_)), "pid {pid}");
    }
    assert_eq!(target("antigravity", 13, &procs), Target::Other("-zsh".into()));
    assert_eq!(target("antigravity", 14, &procs), Target::Other("vim notes-about-agy.md".into()));
    // Another family's agent is not this conversation's.
    assert_eq!(target("antigravity", 15, &procs), Target::Other("claude --resume abc".into()));
    assert_eq!(target("claude", 15, &procs), Target::Agent);
    assert_eq!(target("antigravity", 99, &procs), Target::Gone);
}

/// A harness acpmux itself started (under an `acpmux` process) is never a terminal's agent, and a
/// family with no resume command has none.
#[test]
fn acpmux_own_harness_and_an_unknown_family_are_never_signalled() {
    let procs = [
        process(20, 1, "/Applications/cmux.app/Contents/Resources/bin/acpmux daemon run"),
        process(21, 20, "/Applications/cmux.app/Contents/Resources/bin/acpmux agent-host"),
        process(22, 21, "/Users/me/.local/bin/agy acp"),
        process(23, 1, "opencode --session abc"),
    ];
    assert!(matches!(target("antigravity", 22, &procs), Target::Other(_)));
    assert!(matches!(target("opencode", 23, &procs), Target::Other(_)));
}

/// A request sent again after the agent ended must end nothing new: a process that started after
/// the app saw the agent only took its pid.
#[test]
fn a_process_that_started_after_the_app_saw_the_agent_is_another_one() {
    assert!(!took_the_pid(Some(5_000), 10_000));
    assert!(!took_the_pid(Some(10_500), 10_000), "within the clocks' granularity");
    assert!(took_the_pid(Some(12_000), 10_000));
    // A start time that cannot be read decides nothing here: the program's name still does.
    assert!(!took_the_pid(None, 10_000));
}

/// An agent that runs a command for the person is at work below its turn state. A child in the
/// agent's own session is the agent's own (a tool server, also one with a process group of its
/// own: Codex's read as work, so an idle Codex terminal never gave its chat the conversation), a
/// process that already exited is no work, and a session that cannot be read counts as work.
#[test]
fn a_command_the_agent_runs_is_work_below_it_and_its_tool_server_is_not() {
    let procs = [
        process(10, 1, "/Users/me/.local/bin/agy --conversation abc"),
        process(11, 10, "node /opt/mcp/server.js"),
        process(12, 10, "(sh)"),
        process(13, 10, "npm run dev"),
        process(14, 13, "node vite"),
        process(20, 1, "/Users/me/.local/bin/agy"),
    ];
    // The tool server is in the agent's session (its terminal's), whenever it started. A command
    // the agent runs is detached from that terminal, so it leads its own session.
    let groups = |pid: u32| match pid {
        10 | 11 => Some(10),
        13 => Some(13),
        20 => Some(20),
        _ => None,
    };
    assert_eq!(work_below(10, &procs, groups).as_deref(), Some("npm run dev"));
    // Only its own children, and only live ones.
    assert_eq!(work_below(20, &procs, groups), None);
    let servers = [procs[0].clone(), procs[1].clone(), procs[2].clone()];
    assert_eq!(work_below(10, &servers, groups), None);
    // A session that cannot be read (the agent's, or the child's): asked rather than not.
    let unread = |pid: u32| groups(pid).filter(|_| pid != 10);
    assert_eq!(work_below(10, &servers, unread).as_deref(), Some("node /opt/mcp/server.js"));
    let child_unread = |pid: u32| groups(pid).filter(|_| pid != 11);
    assert_eq!(work_below(10, &servers, child_unread).as_deref(), Some("node /opt/mcp/server.js"));
}
