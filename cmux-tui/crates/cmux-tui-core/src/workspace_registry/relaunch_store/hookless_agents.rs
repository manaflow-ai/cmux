//! Agent CLIs whose session the relaunch record learns with no hook: one
//! row per CLI that keeps a file of its session open while it runs, so a
//! respawn after a reboot resumes it even when its hooks were never
//! installed (a1409's crash-resume work, step 4).
//!
//! The daemon looks at a terminal's foreground job while the terminal
//! prints (`mux/hookless_agent.rs`); when the job is one of these CLIs, the
//! session is the stem of the file it holds open in one of the row's
//! folders, else the session its command line picked. A hook, when one
//! reports, always wins.
//!
//! Antigravity (`agy` 1.5, measured 2026-12-03): every agy process holds
//! `~/.gemini/antigravity-cli/presence/<conversation>.lock` open, the
//! conversation it shows, from its first turn on. It opens
//! `conversations/<conversation>.db` only while it writes a turn, and a
//! process started with `--conversation <id>` takes the lock only at its
//! next turn: that flag is read when no file names the session.

use std::path::{Path, PathBuf};

use super::agent_launch::{INTERPRETERS, is_program};
use super::resumable_session_id;

/// One agent CLI whose session its open files name.
#[derive(Debug)]
pub(crate) struct HooklessAgent {
    /// The harness its session resumes as (`relaunch_store::agent_launch`).
    pub(crate) harness: &'static str,
    /// The files that name the session, most telling first: the file's
    /// stem is the session id.
    held_files: &'static [HeldFile],
    /// The flag that picks a session at start, read when no file names one.
    session_flag: Option<&'static str>,
}

/// Files of one folder that name a session: `<folder>/<session>.<extension>`.
#[derive(Debug)]
struct HeldFile {
    /// The end of the folder's path: the CLI's data folder may sit under
    /// another home.
    folder: &'static str,
    extension: &'static str,
}

/// The agent CLIs the daemon learns a session of with no hook.
const HOOKLESS_AGENTS: &[HooklessAgent] = &[HooklessAgent {
    harness: "antigravity",
    held_files: &[
        HeldFile { folder: ".gemini/antigravity-cli/presence", extension: "lock" },
        HeldFile { folder: ".gemini/antigravity-cli/conversations", extension: "db" },
    ],
    session_flag: Some("--conversation"),
}];

impl HooklessAgent {
    /// The row of the CLI a process started with `argv` runs: its program
    /// word comes first, or second after an interpreter that runs its script
    /// (`/bin/sh .../agy`). A word later in the line is an argument
    /// (`vim agy`), never the program.
    pub(crate) fn of_job(argv: &[String]) -> Option<&'static Self> {
        let interpreter = |word: &str| {
            let name = Path::new(word).file_name().and_then(|name| name.to_str());
            let name = name.unwrap_or_default().to_ascii_lowercase();
            INTERPRETERS.contains(&name.as_str())
                || name.starts_with("python")
                || name.starts_with("node")
        };
        let program = match argv {
            [first, second, ..] if interpreter(first) => [first.as_str(), second.as_str()],
            [first, ..] => [first.as_str(), first.as_str()],
            [] => return None,
        };
        HOOKLESS_AGENTS
            .iter()
            .find(|agent| program.iter().any(|word| is_program(agent.harness, word)))
    }

    /// The session a process of this CLI runs: the stem of the file it
    /// holds open (`open`) in the first of its folders where exactly one
    /// session's file is open, else the session its argv picked. A name that
    /// is not a resumable id is never taken.
    pub(crate) fn session(&self, open: &[PathBuf], argv: &[String]) -> Option<String> {
        self.held_files
            .iter()
            .find_map(|held| {
                let mut sessions = open.iter().filter_map(|path| held.session(path));
                let first = sessions.next()?;
                sessions.all(|other| other == first).then(|| first.to_string())
            })
            .or_else(|| self.picked_session(argv))
    }

    /// The session `argv` picks with the CLI's session flag
    /// (`--conversation <id>` or `--conversation=<id>`).
    fn picked_session(&self, argv: &[String]) -> Option<String> {
        let flag = self.session_flag?;
        let mut words = argv.iter().skip(1);
        while let Some(word) = words.next() {
            if word == "--" {
                break;
            }
            let session = match word.strip_prefix(flag) {
                Some("") => words.next().map(String::as_str),
                Some(value) => value.strip_prefix('='),
                None => None,
            };
            if let Some(session) = session.filter(|session| resumable_session_id(session)) {
                return Some(session.to_string());
            }
        }
        None
    }
}

impl HeldFile {
    /// The session `path` names when it is one of these files.
    fn session<'p>(&self, path: &'p Path) -> Option<&'p str> {
        if !path.parent()?.ends_with(self.folder) {
            return None;
        }
        if path.extension()?.to_str()? != self.extension {
            return None;
        }
        path.file_stem()?.to_str().filter(|stem| resumable_session_id(stem))
    }
}
