//! Each terminal's own shell history (classic cmux#13766, classic
//! `TerminalSurface.terminalHistoryFileURL`): every terminal's shell gets a
//! file of its own in [`HISTORY_FILE_ENV`]. The shell integration
//! (`Resources/cmux-cli-path/{zsh,bash,fish}/terminal-history.*`, carried by
//! the daemon's integration and the app's layer) appends each command there
//! beside the shell's own `HISTFILE`, which it leaves alone, and reads the file
//! back on top of global history when the terminal starts again, so Up
//! recalls what was typed in that terminal first after a daemon restart, a
//! reboot or a freed tab's restart. The user's choices hold: `HISTFILE`
//! unset, empty or `/dev/null` (and zsh's `SAVEHIST` 0, fish's private mode)
//! keeps nothing in it either.
//!
//! Files, in the session's private `terminal-history` directory (0700, beside
//! the output store, under the daemon's state root; every file 0600):
//! `<terminal id>.history`. The id is the terminal's stable public id, so the
//! file follows the terminal across daemon restarts. An incognito terminal's
//! shell gets no file (design/spaces.md "Incognito": nothing kept). A
//! terminal that left the session (closed for good) loses its file with the
//! output store's prune (at start, after a terminal closed, once a day).
//!
//! Classic import: a migrated terminal names its classic panel in
//! [`CLASSIC_HISTORY_ENV`]; before its shell starts, the daemon copies that
//! panel's classic history file ([`cmux_classic_import::history`]) into the
//! terminal's new one, once, so its Up arrow keeps classic's history. A
//! caller names an id, never a path, and the key never reaches the shell.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use crate::resource::TerminalPublicId;

/// The shell's own history file (classic's name, which its integration and
/// tools already read).
pub(crate) const HISTORY_FILE_ENV: &str = "CMUX_HISTORY_FILE";

/// A classic panel (surface) id whose classic history a new terminal starts
/// with (the classic import's terminals). Consumed by the daemon before the
/// shell starts.
pub(crate) const CLASSIC_HISTORY_ENV: &str = "CMUX_CLASSIC_HISTORY_PANEL";

/// The directory name under the session's registry directory.
pub(crate) const DIRECTORY: &str = "terminal-history";

const SUFFIX: &str = "history";

/// One session's terminal history directory.
#[derive(Debug, Clone)]
pub(crate) struct TerminalHistoryDir {
    root: PathBuf,
}

impl TerminalHistoryDir {
    pub(crate) fn new(root: PathBuf) -> Self {
        Self { root }
    }

    /// The file of `terminal`, whether or not it exists.
    pub(crate) fn path(&self, terminal: &TerminalPublicId) -> PathBuf {
        self.root.join(format!("{}.{SUFFIX}", terminal.as_str()))
    }

    /// The file a terminal's shell gets in [`HISTORY_FILE_ENV`], after the
    /// directory exists and is private. `None` when it cannot be made so.
    pub(crate) fn file(&self, terminal: &TerminalPublicId) -> Option<PathBuf> {
        self.ensure().ok()?;
        Some(self.path(terminal))
    }

    fn ensure(&self) -> io::Result<()> {
        match fs::create_dir_all(&self.root) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
        let metadata = fs::symlink_metadata(&self.root)?;
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err(io::Error::other("the terminal-history directory is not a directory"));
        }
        crate::platform::restrict_directory(&self.root)
    }

    /// Starts `terminal`'s history with `lines` (classic's), only when it has
    /// none yet: a terminal that already recorded commands keeps its own.
    /// Returns whether the file was written.
    pub(crate) fn seed(&self, terminal: &TerminalPublicId, lines: &[u8]) -> io::Result<bool> {
        if lines.is_empty() {
            return Ok(false);
        }
        self.ensure()?;
        let path = self.path(terminal);
        let mut file = match fs::OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => return Ok(false),
            Err(error) => return Err(error),
        };
        crate::platform::restrict_file(&path)?;
        file.write_all(lines)?;
        Ok(true)
    }

    /// Removes the files of terminals not in `live`, and leftovers that name
    /// no terminal. Returns how many files went.
    pub(crate) fn remove_unowned(&self, live: &HashSet<TerminalPublicId>) -> usize {
        let Ok(entries) = fs::read_dir(&self.root) else { return 0 };
        let mut removed = 0_usize;
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            let owner = name.split('.').next().unwrap_or_default();
            let keep = TerminalPublicId::parse(owner).is_ok_and(|id| live.contains(&id));
            if !keep && entry.file_type().is_ok_and(|kind| kind.is_file()) {
                removed += usize::from(fs::remove_file(entry.path()).is_ok());
            }
        }
        removed
    }
}

/// The directory of a session whose registry lives in `registry_directory`.
pub(crate) fn directory_in(registry_directory: &Path) -> TerminalHistoryDir {
    TerminalHistoryDir::new(registry_directory.join(DIRECTORY))
}

/// Whether the launch environment `env` is an incognito terminal's
/// ([`crate::shell_integration::INCOGNITO_ENV`], set by every incognito
/// launch and respawn).
pub(crate) fn is_incognito(env: &[(String, String)]) -> bool {
    env.iter()
        .rev()
        .find(|(key, _)| key == crate::shell_integration::INCOGNITO_ENV)
        .is_some_and(|(_, value)| !value.is_empty())
}

/// Takes [`CLASSIC_HISTORY_ENV`] out of `env`: the classic panel id it
/// named, if any.
pub(crate) fn take_classic_panel(env: &mut Vec<(String, String)>) -> Option<String> {
    let panel = env
        .iter()
        .rev()
        .find(|(key, _)| key == CLASSIC_HISTORY_ENV)
        .map(|(_, value)| value.clone())
        .filter(|value| !value.is_empty());
    env.retain(|(key, _)| key != CLASSIC_HISTORY_ENV);
    panel
}

/// The file terminal `terminal`'s shell gets, given its launch environment
/// `env` (from which the classic panel key is taken): `None` for an
/// incognito terminal or without a directory. A classic panel's history is
/// copied in first, once (`home`: where classic's files are).
pub(crate) fn prepare(
    dir: Option<&TerminalHistoryDir>,
    terminal: &TerminalPublicId,
    env: &mut Vec<(String, String)>,
    home: Option<&Path>,
) -> Option<PathBuf> {
    let classic = take_classic_panel(env);
    if is_incognito(env) {
        return None;
    }
    let dir = dir?;
    let file = dir.file(terminal)?;
    if let (Some(panel), Some(home)) = (classic, home)
        && let Some(lines) = cmux_classic_import::history::read(home, &panel)
        && let Err(error) = dir.seed(terminal, &lines)
    {
        eprintln!("cmux-tui: classic terminal history not copied: {error}");
    }
    Some(file)
}

#[cfg(test)]
#[path = "terminal_history_tests.rs"]
mod tests;
