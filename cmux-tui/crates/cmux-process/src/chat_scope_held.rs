//! What moves out of a chat's scope before the scope ends: what serves more than the chat
//! (`serves_more.rs`), as Linux has it in the scope.

use crate::serves_more::{Process, held};
use std::collections::BTreeSet;

/// Moves what [`held`] finds in the scope at `dir` out of it with `move_all`, until none is left;
/// an error when one could not be moved, or the scope could not be read.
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
fn process(pid: u32) -> Option<Process> {
    let words = |bytes: Vec<u8>| -> Vec<String> {
        bytes
            .split(|b| *b == 0)
            .filter(|word| !word.is_empty())
            .map(|word| String::from_utf8_lossy(word).into_owned())
            .collect()
    };
    let stat = std::fs::read(format!("/proc/{pid}/stat")).ok()?;
    let stat = String::from_utf8_lossy(&stat);
    // After the name, which can hold anything: the state, then the parent.
    let parent = stat.rsplit_once(')')?.1.split_whitespace().nth(1)?.parse().ok()?;
    let names = words(std::fs::read(format!("/proc/{pid}/environ")).unwrap_or_default())
        .into_iter()
        .filter_map(|pair| pair.split_once('=').map(|(name, _)| name.to_owned()))
        .collect();
    let argv = words(std::fs::read(format!("/proc/{pid}/cmdline")).ok()?);
    Some(Process { pid, parent, argv, names })
}
