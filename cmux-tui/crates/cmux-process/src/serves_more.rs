//! What a chat's agent started that is not the chat's: cmux's own long-lived processes, and the
//! person's terminals under them. An agent's `cmux` call can be the first to start one, which then
//! still carries the chat's mark, or sits in its scope. Ending the chat never ends these.

use std::collections::BTreeSet;

/// The variable of a program a cmux owner started in a terminal.
const TERMINAL: &str = "CMUX_TUI_TERMINAL_ID";

/// A process as it was listed.
#[derive(Debug, Default)]
pub struct Process {
    pub pid: u32,
    pub parent: u32,
    pub argv: Vec<String>,
    /// The names in the environment it was started with.
    pub names: Vec<String>,
}

/// Whether `argv` is one of cmux's processes that serve more than the chat whose agent started it.
/// By its words, since one from an older cmux says nothing else about itself.
pub fn serves_more(argv: &[String]) -> bool {
    let Some((program, args)) = argv.split_first() else { return false };
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    // The Chief's brain is a program of its own name.
    if args.first() == Some(&"host")
        && ["--daemon-socket", "--mux-home"].iter().all(|a| args.contains(a))
    {
        return true;
    }
    let name = program.rsplit('/').next().unwrap_or_default();
    let pair = |a: &str, b: &str| args.windows(2).any(|w| w == [a, b]);
    // One program is both `cmux` and `acpmux`, and can run under either name.
    (name.starts_with("cmux") || name.starts_with("acpmux"))
        && (pair("daemon", "run")
            || args.first().is_some_and(|a| MODES.contains(a))
            || args.iter().any(|a| matches!(*a, "--headless" | "remote-sidecar"))
            || ["host", "link", "server", "linux-host"]
                .iter()
                .any(|part| ["serve", "run", "start"].iter().any(|verb| pair(part, verb))))
}

/// The first word of the others: what holds a terminal once its owner is gone, an agent host, a
/// background task's keeper and its supervisor, the listeners' and the shared Codex server's
/// keepers, the hub link's pipe host.
const MODES: [&str; 8] = [
    "__terminal-host",
    "__holder",
    "__agent-host",
    "__bg-run",
    "__bg-supervisor",
    "__hold-listeners",
    "codex-pool-serve",
    "__pipe-host",
];

/// The pids of `listed` that are not the chat's: [`serves_more`], what runs under one of them or
/// under one that already `moved` out, and a terminal's program that left its owner's tree.
pub fn held(listed: &[Process], moved: &BTreeSet<u32>, marks: &[&str]) -> BTreeSet<u32> {
    let terminals = |p: &Process| {
        let has = |name: &str| p.names.iter().any(|n| n == name);
        has(TERMINAL) && !marks.iter().any(|mark| has(mark))
    };
    let mut held: BTreeSet<u32> =
        listed.iter().filter(|p| serves_more(&p.argv) || terminals(p)).map(|p| p.pid).collect();
    loop {
        let under = |p: &&Process| held.contains(&p.parent) || moved.contains(&p.parent);
        let more: Vec<u32> =
            listed.iter().filter(|p| !held.contains(&p.pid)).filter(under).map(|p| p.pid).collect();
        if more.is_empty() {
            return held;
        }
        held.extend(more);
    }
}

#[cfg(test)]
#[path = "serves_more_tests.rs"]
mod tests;
