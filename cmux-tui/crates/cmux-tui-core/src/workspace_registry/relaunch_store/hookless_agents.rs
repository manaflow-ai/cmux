//! Agent CLIs whose session the relaunch record learns with no hook: one
//! row per CLI that keeps a file of its session open while it runs, so a
//! respawn after a reboot resumes it even when its hooks were never
//! installed (a1409's crash-resume work, step 4).
//!
//! The daemon looks at a terminal's foreground job while the terminal
//! prints (`mux/hookless_agent.rs`); when the job is one of these CLIs, the
//! session is the stem of the file it holds open in one of the row's
//! folders, else the session its command line picked. A hook that reports
//! the same session wins.
//!
//! Antigravity (`agy` 1.5, measured 2026-12-03 on 10 running agy
//! processes): an agy process holds
//! `~/.gemini/antigravity-cli/presence/<conversation>.lock` open, the
//! conversation it shows, from its first turn on. A bare `agy` with no turn
//! yet holds nothing and has nothing to resume. It opens
//! `conversations/<conversation>.db` only while it writes a turn, and one
//! started with `--conversation <id>` (or `-r`/`--resume <id>`) takes the
//! lock only at its next turn: that flag is read when no file names the
//! session.

use std::path::{Path, PathBuf};

use super::agent_launch::is_program;
use super::resumable_session_id;

/// One agent CLI whose session its open files name.
#[derive(Debug)]
pub(crate) struct HooklessAgent {
    /// The harness its session resumes as (`relaunch_store::agent_launch`).
    pub(crate) harness: &'static str,
    /// The files that name the session, most telling first: the file's
    /// stem is the session id.
    held_files: &'static [HeldFile],
    /// The flags that pick a session at start, read when no file names one.
    session_flags: &'static [&'static str],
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
    session_flags: &["--conversation", "-r", "--resume"],
}];

impl HooklessAgent {
    /// The row of the CLI a process started with `argv` runs: a word before
    /// `--` names its program (`agy`, `/bin/sh .../agy`, `sr2 agy`, `env
    /// A=1 agy`). A word that only names a file (`vim agy`) matches too, and
    /// is harmless: such a process holds no session file and has no session
    /// flag, so it names no session.
    pub(crate) fn of_job(argv: &[String]) -> Option<&'static Self> {
        let words = argv.iter().take_while(|word| *word != "--");
        let words = words.collect::<Vec<_>>();
        HOOKLESS_AGENTS
            .iter()
            .find(|agent| words.iter().any(|word| is_program(agent.harness, word)))
    }

    /// The session the files a process of this CLI holds open (`open`)
    /// name: the stem of its file in the first of its folders where all of
    /// its open files name one session. A name that is not a resumable id
    /// is never taken.
    pub(crate) fn held_session(&self, open: &[PathBuf]) -> Option<String> {
        self.held_files.iter().find_map(|held| {
            let mut sessions = open.iter().filter_map(|path| held.session(path));
            let first = sessions.next()?;
            sessions.all(|other| other == first).then(|| first.to_string())
        })
    }

    /// The session `argv` picks with one of the CLI's session flags
    /// (`--conversation <id>`, `--conversation=<id>`, `-r <id>`).
    pub(crate) fn picked_session(&self, argv: &[String]) -> Option<String> {
        let mut words = argv.iter().skip(1);
        while let Some(word) = words.next() {
            if word == "--" {
                break;
            }
            let session =
                self.session_flags.iter().find_map(|flag| match word.strip_prefix(flag)? {
                    "" => Some(None),
                    value => value.strip_prefix('=').map(Some),
                });
            let session = match session {
                Some(None) => words.next().map(String::as_str),
                Some(Some(value)) => Some(value),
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
