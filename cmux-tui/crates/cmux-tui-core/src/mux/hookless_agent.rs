//! The relaunch record's agent session for an agent CLI that reports no
//! hooks (`relaunch_store::HooklessAgent`, agy with its hooks not
//! installed): without it, a respawn after a reboot brings the tab back as a
//! bare shell.
//!
//! The terminal port watch's pass (`terminal_port_watch.rs`: after a
//! terminal printed, at most one pass a second, and one more for output
//! that came during a pass) also looks at the terminal's foreground job. Its
//! command line is read once per job (again while it still reads as the
//! shell that forked it, before its exec); when it is one of the CLIs of
//! the table, the files it holds open name the session, else its session
//! flag does. A session not yet noted goes to the relaunch record as a
//! session-start hook's does (`Mux::note_relaunch_agent`), with the job's
//! flags. Nothing runs while the terminal is quiet. A session a live hook
//! of this terminal already reports is left to the hooks.
//!
//! The session is forgotten once the CLI's process is gone and the person
//! started another command in the tab after it. Not at its end itself: agy
//! exits 0 on the SIGTERM of a shutdown as it does when the person quits it
//! (measured, agy 1.5), so the end alone cannot tell the two apart, and the
//! reboot after a shutdown must still resume it. A stopped CLI (^Z) still
//! runs and keeps it; a tab left at its prompt after a quit resumes the
//! conversation after a reboot, which loses nothing. A shell without
//! integration reports no commands: there the session is kept.

use super::*;
use crate::workspace_registry::relaunch_store::{AGENT_JOB_ENV_KEYS, HooklessAgent};

/// What the last look at a terminal's foreground job found.
#[derive(Debug, Default)]
pub(crate) struct HooklessProbe {
    /// The foreground process group's leader whose command line was read
    /// and kept (not while it still read as a shell).
    leader: Option<u32>,
    /// That leader runs this CLI, started like this.
    agent: Option<(&'static HooklessAgent, crate::platform::JobLaunch)>,
    /// The session this probe gave the relaunch record.
    noted: Option<Noted>,
}

#[derive(Debug)]
struct Noted {
    session: String,
    /// The leader that ran it, and whether a held file named it (an argv
    /// pick never replaces a session a file of the same job named).
    leader: u32,
    from_file: bool,
    /// When the shell started the CLI's command (OSC 133 `C`), if it said.
    command_at_ms: Option<u64>,
}

/// Whether `argv` still reads as a shell: a job between its fork and its
/// exec, whose command line is read again at the next pass.
fn reads_as_shell(argv: &[String]) -> bool {
    let name = argv.first().map(|word| word.rsplit('/').next().unwrap_or(word));
    let name = name.unwrap_or_default().trim_start_matches('-');
    matches!(name, "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish" | "tcsh" | "csh" | "login")
}

impl Mux {
    /// Look at `surface`'s foreground job and keep the session of a
    /// hookless agent CLI it runs in the relaunch record (module docs).
    pub(crate) fn probe_hookless_agent(&self, surface: &Surface) {
        let (Some(slot), Some(terminal_id), Some(child)) =
            (surface.hookless_probe(), surface.terminal_public_id(), surface.process_id())
        else {
            return;
        };
        let mut probe = slot.lock().unwrap_or_else(PoisonError::into_inner);
        let leader = crate::platform::foreground_leader(child);
        if leader != probe.leader {
            let job = leader
                .and_then(|leader| crate::platform::process_launch(leader, AGENT_JOB_ENV_KEYS));
            // A job not read, or one read before its exec (a shell that is
            // not the terminal's own), is read again at the next pass.
            let settled =
                job.as_ref().is_some_and(|job| leader == Some(child) || !reads_as_shell(&job.argv));
            probe.leader = leader.filter(|_| settled);
            probe.agent = job.and_then(|job| Some((HooklessAgent::of_job(&job.argv)?, job)));
        }
        if let (Some((agent, job)), Some(leader)) = (&probe.agent, leader) {
            let open = crate::platform::open_file_paths(leader).unwrap_or_default();
            let noted_here = probe.noted.as_ref().filter(|noted| noted.leader == leader);
            let session = match agent.held_session(&open) {
                Some(session) => Some((session, true)),
                // A session a held file of this job named stays.
                None if noted_here.is_some_and(|noted| noted.from_file) => None,
                None => agent.picked_session(&job.argv).map(|session| (session, false)),
            };
            let Some((session, from_file)) = session else { return };
            if noted_here.is_some_and(|noted| noted.session == session) {
                return;
            }
            let hooked = self
                .agent_hook_fences
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(terminal_id)
                .is_some_and(|fence| !fence.ended && fence.session_id == session);
            if hooked {
                return;
            }
            let (harness, job) = (agent.harness.to_string(), job.clone());
            probe.noted = Some(Noted {
                session: session.clone(),
                leader,
                from_file,
                command_at_ms: surface.terminal_command_activity().map(|(_, at)| at),
            });
            drop(probe);
            self.note_relaunch_agent(terminal_id, Some(harness), Some(&session), false, Some(job));
            return;
        }
        let Some(noted) = probe.noted.as_ref() else { return };
        let Some(command_at_ms) = noted.command_at_ms else { return };
        // A command the person started after the CLI's, with the CLI gone.
        let started_after = |started: Option<u64>| started.is_some_and(|at| at > command_at_ms);
        let moved_on = (started_after(surface.terminal_command_activity().map(|(_, at)| at))
            || started_after(surface.terminal_last_command().and_then(|last| last.started_at_ms)))
            && !crate::state::status_owners::process_is_running(noted.leader);
        if moved_on {
            probe.noted = None;
            drop(probe);
            self.note_relaunch_agent(terminal_id, None, None, true, None);
        }
    }
}
