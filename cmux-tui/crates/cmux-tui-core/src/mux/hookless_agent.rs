//! The relaunch record's agent session for an agent CLI that reports no
//! hooks (`relaunch_store::HooklessAgent`, agy with its hooks not
//! installed): without it, a respawn after a reboot brings the tab back as a
//! bare shell.
//!
//! The terminal port watch's pass (`terminal_port_watch.rs`: after a
//! terminal printed, at most one pass a second, and one more for output
//! that came during a pass) also looks at the terminal's foreground job. Its
//! command line is read once per job; when it is one of the CLIs of the
//! table, the files it holds open name the session, and a session not yet
//! noted goes to the relaunch record as a session-start hook's does
//! (`Mux::note_relaunch_agent`), with the job's flags. Nothing runs while
//! the terminal is quiet, and a terminal whose agent reports hooks is left
//! to them. The cost, measured on agy 1.5 (about 90 open descriptors): one
//! process lookup per pass, and one descriptor listing while agy prints.
//!
//! The session is forgotten when the CLI ends on its own: the shell reports
//! its command's end (OSC 133 `D`) with a status below 128. A CLI a signal
//! ended (the SIGTERM of a shutdown, before the reboot that the respawn
//! follows) or stopped (^Z) keeps it, and so does one in a shell without
//! integration, which reports no status.

use super::*;
use crate::workspace_registry::relaunch_store::{AGENT_JOB_ENV_KEYS, HooklessAgent};

/// What the last look at a terminal's foreground job found.
#[derive(Debug, Default)]
pub(crate) struct HooklessProbe {
    /// The foreground process group's leader looked at last.
    leader: Option<u32>,
    /// That leader runs this CLI, started like this.
    agent: Option<(&'static HooklessAgent, crate::platform::JobLaunch)>,
    /// The session this probe gave the relaunch record, and when.
    noted: Option<(String, u64)>,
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
        let hooked = self
            .agent_hook_fences
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(terminal_id)
            .is_some_and(|fence| !fence.ended);
        let mut probe = slot.lock().unwrap_or_else(PoisonError::into_inner);
        if hooked {
            *probe = HooklessProbe::default();
            return;
        }
        let leader = crate::platform::foreground_leader(child);
        if leader != probe.leader {
            probe.leader = leader;
            probe.agent = leader.and_then(|leader| {
                let job = crate::platform::process_launch(leader, AGENT_JOB_ENV_KEYS)?;
                Some((HooklessAgent::of_job(&job.argv)?, job))
            });
        }
        let now_ms = crate::workspace_registry::unix_epoch_ms().unwrap_or(0);
        if let (Some((agent, job)), Some(leader)) = (&probe.agent, leader) {
            let open = crate::platform::open_file_paths(leader).unwrap_or_default();
            let Some(session) = agent.session(&open, &job.argv) else { return };
            if probe.noted.as_ref().is_some_and(|(noted, _)| *noted == session) {
                return;
            }
            let (harness, job) = (agent.harness.to_string(), job.clone());
            probe.noted = Some((session.clone(), now_ms));
            drop(probe);
            self.note_relaunch_agent(terminal_id, Some(harness), Some(&session), false, Some(job));
            return;
        }
        let Some((_, noted_at_ms)) = probe.noted else { return };
        let ended_on_its_own = surface.terminal_last_command().is_some_and(|last| {
            last.finished_at_ms >= noted_at_ms
                && last.exit_code.is_some_and(|code| (0..128).contains(&code))
        });
        if ended_on_its_own {
            probe.noted = None;
            drop(probe);
            self.note_relaunch_agent(terminal_id, None, None, true, None);
        }
    }
}
