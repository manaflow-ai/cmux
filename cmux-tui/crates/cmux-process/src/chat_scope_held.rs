//! What a chat's scope holds that is not the chat's: cmux's own long-lived processes, and the
//! person's terminals under them (`chat_scope.rs`, `end`).

use std::collections::BTreeSet;

/// The variable of a program a cmux owner started in a terminal.
const TERMINAL: &str = "CMUX_TUI_TERMINAL_ID";

/// A process of the scope.
#[derive(Debug, Default)]
pub(super) struct Process {
    pub(super) pid: u32,
    pub(super) parent: u32,
    pub(super) argv: Vec<String>,
    /// The names in the environment it was started with.
    pub(super) names: Vec<String>,
}

/// Whether `argv` is one of cmux's processes that serve more than the chat whose agent started it.
/// By its words, since one from an older cmux says nothing else about itself.
pub(super) fn serves_more(argv: &[String]) -> bool {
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

/// The pids of `scope` that are not the chat's: [`serves_more`], what runs under one of them or
/// under one that already `moved` out, and a terminal's program that left its owner's tree.
pub(super) fn held(scope: &[Process], moved: &BTreeSet<u32>, marks: &[&str]) -> BTreeSet<u32> {
    let terminals = |p: &Process| {
        let has = |name: &str| p.names.iter().any(|n| n == name);
        has(TERMINAL) && !marks.iter().any(|mark| has(mark))
    };
    let mut held: BTreeSet<u32> =
        scope.iter().filter(|p| serves_more(&p.argv) || terminals(p)).map(|p| p.pid).collect();
    loop {
        let under = |p: &&Process| held.contains(&p.parent) || moved.contains(&p.parent);
        let more: Vec<u32> =
            scope.iter().filter(|p| !held.contains(&p.pid)).filter(under).map(|p| p.pid).collect();
        if more.is_empty() {
            return held;
        }
        held.extend(more);
    }
}

/// Moves what [`held`] finds in the scope at `dir` out of it with `move_all`, until none is left;
/// an error when one could not be moved, or the scope could not be read.
#[cfg(target_os = "linux")]
pub(super) fn move_out_of(
    dir: &std::path::Path,
    marks: &[&str],
    move_all: impl Fn(&[u32], &str) -> std::io::Result<()>,
) -> std::io::Result<()> {
    /// One that starts another while it is moved needs a second look; none needs this many.
    const LOOKS: u32 = 5;
    let mut moved = BTreeSet::new();
    let mut last = std::io::Error::other("they start faster than they are moved");
    for look in 0..LOOKS {
        let found: Vec<u32> = held(&processes(dir)?, &moved, marks).into_iter().collect();
        let Some(first) = found.first() else { return Ok(()) };
        match move_all(&found, &format!("cmux-kept-{first}-{look}.scope")) {
            Ok(()) => moved.extend(found),
            // systemd moves none when one of them ended since it was listed.
            Err(e) if found.iter().any(|pid| !crate::pid::running(*pid)) => last = e,
            Err(e) => return Err(e),
        }
    }
    Err(last)
}

/// Every process in the cgroup at `dir` and those below it.
#[cfg(target_os = "linux")]
fn processes(dir: &std::path::Path) -> std::io::Result<Vec<Process>> {
    let mut found = Vec::new();
    for pid in std::fs::read_to_string(dir.join("cgroup.procs"))?.lines() {
        found.extend(pid.parse().ok().and_then(process));
    }
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            found.extend(processes(&entry.path())?);
        }
    }
    Ok(found)
}

/// `pid` as `/proc` has it; None once it ended.
#[cfg(target_os = "linux")]
fn process(pid: u32) -> Option<Process> {
    let read = |file: &str| std::fs::read(format!("/proc/{pid}/{file}")).ok();
    let words = |bytes: Vec<u8>| -> Vec<String> {
        bytes
            .split(|b| *b == 0)
            .filter(|word| !word.is_empty())
            .map(|word| String::from_utf8_lossy(word).into_owned())
            .collect()
    };
    let stat = String::from_utf8_lossy(&read("stat")?).into_owned();
    // After the name, which can hold anything: the state, then the parent.
    let parent = stat.rsplit_once(')')?.1.split_whitespace().nth(1)?.parse().ok()?;
    let names = words(read("environ").unwrap_or_default())
        .into_iter()
        .filter_map(|pair| pair.split_once('=').map(|(name, _)| name.to_owned()))
        .collect();
    Some(Process { pid, parent, argv: words(read("cmdline")?), names })
}
