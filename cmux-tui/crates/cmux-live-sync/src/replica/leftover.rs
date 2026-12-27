//! What a sync that died between two steps left under a temporary name. It can hold someone's save
//! ([`super::put`]), so a scan offers it like any file, beside its path as a conflict copy.

use std::fs;
use std::path::Path;

use super::{Replica, TMP_MARK};

impl Replica {
    /// The name the leftover `name` in `dir` has now, or `None` when there is nothing to sync: it
    /// belongs to a process that still runs, or it says what its path already holds.
    pub(super) fn take_leftover(&mut self, dir: &Path, name: &str) -> Option<String> {
        let (owner, rest) = name.strip_prefix(TMP_MARK)?.split_once('-')?;
        let (_, original) = rest.split_once('-')?;
        if original.is_empty() || lives(owner.parse().ok()?) {
            return None;
        }
        let (left, path) = (dir.join(name), dir.join(original));
        let holds = self.state_at(&left)?;
        if self.state_at(&path).as_ref() == Some(&holds) {
            let _ = fs::remove_file(&left);
            return None;
        }
        let copy = Self::keep_beside(&left, &path).ok()?;
        copy.file_name()?.to_str().map(str::to_owned)
    }
}

/// Whether the process runs, or cannot be asked about: only a sure "no" gives its file up.
#[cfg(unix)]
fn lives(process: i32) -> bool {
    use rustix::process::{Pid, test_kill_process};
    Pid::from_raw(process).is_none_or(|p| test_kill_process(p) != Err(rustix::io::Errno::SRCH))
}

#[cfg(not(unix))]
fn lives(_: i32) -> bool {
    true
}
