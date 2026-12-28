//! How a respawned terminal starts (cx-6so.49 L2): the shell, directory and
//! environment from its relaunch record, and the seed its new host shows
//! before the shell's first byte.
//!
//! - kind `shell`: the recorded shell when it still exists, else the user's
//!   shell; kind `command`: the user's shell (a command never runs again).
//!   Shell integration is derived from the current bundle, as for any new
//!   terminal.
//! - directory: a restarted keep-layout tab's kept directory, else the
//!   recorded one, each while it is a directory, else `$HOME`.
//! - environment: the daemon's launch environment plus the record's
//!   allowlisted keys (`TERM` only with a usable `TERMINFO`).
//! - seed: the previous screen (the exit replay of the lost incarnation,
//!   else the latest journal checkpoint of the terminal, else nothing),
//!   modes a dead program left on reset, then one dim marker line that
//!   names what it ran (an agent's resume command, else its command line).
//!   When it ran an agent session, the agent's live input frame (its
//!   prompt box, voice bar and footer, which an inline TUI such as Claude
//!   Code, Codex or Muse Code draws at the bottom of the primary screen) is
//!   erased from the previous screen first: it was the dead program's UI,
//!   not output, and the resumed agent draws its own
//!   ([`agent_frame_rows`]).

use std::path::Path;

use super::*;
use crate::workspace_registry::program_resume_store::ProgramResumeRecord;
use crate::workspace_registry::relaunch_store::{RelaunchKind, StoredRelaunch};
use crate::workspace_registry::terminal_respawn_store::TerminalReplay;

/// Leave the alternate screen, reset attributes, show the cursor, and turn
/// off mouse reporting, bracketed paste and application cursor keys: a lost
/// full-screen program left them for a shell that did not ask for them.
/// `ESC 7` first: leaving the alternate screen (`?1049l`) restores the
/// current screen's saved cursor, so on the primary screen it must be the
/// cursor the replay just set, not an older one (the marker line otherwise
/// overwrote a row of the previous screen). Each screen keeps its own saved
/// cursor, so after a full-screen program the primary cursor still returns.
const MODE_RESET: &[u8] =
    b"\x1b7\x1b[?1049l\x1b[0m\x1b[?25h\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?2004l\x1b[?1l\x1b>";
/// Room the marker line and mode reset need in the seed.
const MARKER_HEADROOM_BYTES: usize = 4 * 1024;
/// The most rows above the cursor an agent's input frame is taken to span.
const MAX_AGENT_FRAME_ROWS: u16 = 12;

/// The launch of one respawn.
pub(in crate::mux) struct RespawnLaunch {
    pub(in crate::mux) options: SurfaceOptions,
    pub(in crate::mux) cell_pixels: (u16, u16),
    pub(in crate::mux) seed: Vec<u8>,
}

impl Mux {
    /// The lost incarnation's screen: its exit replay, else the output
    /// store's snapshot (with its tail), else the latest journal checkpoint
    /// of the terminal (registries written before the output store).
    ///
    /// The store's read and rebuild (file reads, a scratch terminal fed the
    /// snapshot and its tail) run with no registry lock held: the respawns
    /// of many terminals after a kill of everything run on their own threads
    /// and must not take turns on that lock for their rebuilds.
    pub(in crate::mux) fn previous_screen(&self, plan: &RespawnPlan) -> Option<TerminalReplay> {
        self.saved_screen(&plan.public_id, plan.screen_incarnation.as_deref())
    }

    /// [`Self::previous_screen`] of terminal `terminal`, whose lost incarnation is `incarnation`.
    /// It only reads.
    pub(in crate::mux) fn saved_screen(
        &self,
        terminal: &TerminalPublicId,
        incarnation: Option<&str>,
    ) -> Option<TerminalReplay> {
        let public_id = terminal.as_str();
        // The respawned terminal's scrollback limit: a rebuild keeps as much
        // history as the terminal it seeds will hold.
        let scrollback =
            self.surface_options.lock().unwrap_or_else(PoisonError::into_inner).scrollback;
        {
            let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
            // terminal.persistence.mode memory, or an incognito terminal: no
            // earlier screen comes from disk.
            if self.output_store.memory_only()
                || self.output_store.is_private_in(&registry, terminal)
            {
                return None;
            }
            match registry.terminal_exit_snapshot(public_id) {
                Ok(Some(snapshot)) if incarnation == Some(snapshot.generation.as_str()) => {
                    return Some(TerminalReplay {
                        cols: snapshot.cols,
                        rows: snapshot.rows,
                        bytes: snapshot.replay_bytes,
                    });
                }
                Ok(_) => {}
                Err(error) => {
                    eprintln!("cmux-tui: terminal {public_id} exit replay is unreadable: {error:#}")
                }
            }
        }
        if let Some(screen) = self.output_store.previous_screen(terminal, scrollback) {
            return Some(screen);
        }
        let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        registry.latest_checkpoint_terminal_replay(public_id).unwrap_or_else(|error| {
            eprintln!("cmux-tui: terminal {public_id} checkpoint replay is unreadable: {error:#}");
            None
        })
    }

    /// The options, cell size and seed of a respawn. `geometry` is the lost
    /// runtime's size and cell pixels, when this daemon still had it.
    pub(in crate::mux) fn respawn_launch(
        &self,
        plan: &RespawnPlan,
        record: Option<&StoredRelaunch>,
        program: Option<&ProgramResumeRecord>,
        previous: Option<TerminalReplay>,
        geometry: Option<((u16, u16), (u16, u16))>,
    ) -> RespawnLaunch {
        let size = geometry.map(|(size, _)| size).or_else(|| {
            previous
                .as_ref()
                .filter(|previous| previous.cols > 0 && previous.rows > 0)
                .map(|previous| (previous.cols, previous.rows))
        });
        // A restarted keep-layout tab: the directory its shell was in at the
        // handoff, a fact newer than the launch record's.
        let kept_cwd = plan.kept.first().and_then(|kept| kept.cwd.clone());
        let cwd = kept_cwd
            .filter(|cwd| Path::new(cwd).is_dir())
            .or_else(|| {
                record.and_then(|record| record.cwd.clone()).filter(|cwd| Path::new(cwd).is_dir())
            })
            .or_else(|| {
                crate::platform::home_dir()
                    .filter(|home| home.is_dir())
                    .map(|home| home.to_string_lossy().into_owned())
            });
        let env = record.map(|record| usable_env(&record.env)).unwrap_or_default();
        let (mut options, creation_cell_pixels) =
            self.terminal_spawn_options(cwd, None, size, &env);
        // A previous screen larger than the seed budget (an exit snapshot or
        // checkpoint taken at the full replay budget) keeps its newest rows
        // that fit, rather than being dropped whole.
        let previous = previous.and_then(|previous| fit_seed(previous, options.scrollback));
        // An incognito terminal's new shell keeps no history either.
        if self.output_store.is_private(self, &plan.public_id) {
            crate::shell_integration::keep_no_history(&mut options.extra_env);
        }
        let shell = respawn_shell(record);
        let integrated = crate::shell_integration::integrate_default_shell(
            vec![shell],
            options.extra_env.clone(),
        );
        options.command = Some(integrated.command);
        options.extra_env = integrated.env;
        self.hand_shell_state_to_respawn(&plan.public_id, !plan.kept.is_empty());
        // What it ran: an agent's resume command, else the command line,
        // else a freed shell's last command.
        let ran = self.respawn_ran(&plan.terminal_id, record, program).or_else(|| {
            let last = plan.kept.iter().find_map(|kept| kept.last_command.as_ref())?;
            Some(prefill::RanText::Last {
                command: last.command.clone(),
                exit_code: last.exit_code,
            })
        });
        let marker = crate::terminal_respawn_text::marker(ran.as_ref().map(|ran| ran.as_ran()));
        // An agent's live input frame is not replayed.
        let frame = previous
            .as_ref()
            .filter(|_| matches!(ran, Some(prefill::RanText::Agent(_))))
            .and_then(agent_frame_rows);
        let seed = respawn_seed_without_frame(
            previous.map(|previous| previous.bytes),
            frame,
            Some(&marker),
        );
        RespawnLaunch {
            options,
            cell_pixels: geometry.map_or(creation_cell_pixels, |(_, cell_pixels)| cell_pixels),
            seed,
        }
    }
}

/// The shell a respawn starts: the recorded shell of a shell terminal while
/// it exists, else the platform's default shell.
pub(in crate::mux) fn respawn_shell(record: Option<&StoredRelaunch>) -> String {
    record
        .filter(|record| record.kind == RelaunchKind::Shell)
        .and_then(|record| record.shell_path.clone())
        .filter(|shell| Path::new(shell).is_file())
        .unwrap_or_else(crate::platform::default_shell)
}

/// The record's environment, without `TERM` and `TERMINFO` when the
/// recorded terminfo directory is gone.
fn usable_env(env: &[(String, String)]) -> Vec<(String, String)> {
    let terminfo_usable = env
        .iter()
        .find(|(key, _)| key == "TERMINFO")
        .is_none_or(|(_, path)| Path::new(path).is_dir());
    env.iter()
        .filter(|(key, _)| terminfo_usable || (key != "TERM" && key != "TERMINFO"))
        .cloned()
        .collect()
}

/// The rows of the replayed screen as text, with no blank rows below them. None: a blank screen.
pub(in crate::mux) fn screen_text(replay: &TerminalReplay) -> Option<String> {
    let (cols, rows) = (replay.cols.max(1), replay.rows.max(1));
    let mut term = ghostty_vt::Terminal::new(cols, rows, 1_000, Default::default()).ok()?;
    term.vt_write(&replay.bytes);
    let text = term.active_text().ok()?;
    let text = text.trim_end();
    (!text.trim().is_empty()).then(|| text.to_string())
}

/// Where a lost agent's live input frame sits on its replayed screen
/// `previous`: how many rows above the cursor it starts (0: on the cursor's
/// row), down to the bottom of the screen. Inline agent TUIs keep the cursor
/// in their prompt box, at the bottom, under the transcript and one blank
/// row: the frame is the block of non-blank rows around the cursor, from
/// the nearest blank row above it (at most [`MAX_AGENT_FRAME_ROWS`] up; with
/// none, from the cursor's row). `None` on the alternate screen (the mode
/// reset leaves it, and a full-screen frame with it) or when the screen
/// cannot be read.
pub(in crate::mux) fn agent_frame_rows(previous: &TerminalReplay) -> Option<u16> {
    let (cols, rows) = (previous.cols.max(1), previous.rows.max(1));
    let mut term = ghostty_vt::Terminal::new(cols, rows, 1_000, Default::default()).ok()?;
    term.vt_write(&previous.bytes);
    if term.active_screen() == ghostty_vt::Screen::Alternate {
        return None;
    }
    let (_, cursor) = term.cursor_position()?;
    let mut blank = |row: u16| {
        term.selection_text((0, row), (cols - 1, row)).is_none_or(|text| text.trim().is_empty())
    };
    if blank(cursor) {
        return Some(0);
    }
    let mut top = cursor;
    while top > 0 && cursor - top < MAX_AGENT_FRAME_ROWS {
        if blank(top - 1) {
            return Some(cursor - top);
        }
        top -= 1;
    }
    Some(0)
}

/// [`respawn_seed`], with the rows from `frame` rows above the replayed
/// cursor to the bottom of the screen erased (an agent's input frame,
/// [`agent_frame_rows`]); the marker line takes the frame's first row.
/// Relative moves keep the erase on the replayed cursor's rows whatever size
/// the new terminal has.
pub(in crate::mux) fn respawn_seed_without_frame(
    previous: Option<Vec<u8>>,
    frame: Option<u16>,
    marker: Option<&str>,
) -> Vec<u8> {
    let budget = crate::surface::VT_REPLAY_MAX_BYTES.saturating_sub(MARKER_HEADROOM_BYTES);
    let previous = previous.filter(|previous| previous.len() <= budget);
    let (mut seed, up) = match (previous, frame) {
        (Some(previous), Some(up)) => (previous, up),
        (previous, _) => return respawn_seed(previous, marker),
    };
    seed.extend_from_slice(b"\r");
    if up > 0 {
        seed.extend_from_slice(format!("\x1b[{up}A").as_bytes());
    }
    seed.extend_from_slice(b"\x1b[J");
    seed.extend_from_slice(MODE_RESET);
    push_marker(&mut seed, marker);
    seed
}

/// `previous` within the seed budget ([`crate::surface::SEED_REPLAY_MAX_BYTES`]).
/// One that is larger is replayed into a scratch terminal of its size with
/// the respawned terminal's `scrollback` limit and replayed again bounded,
/// which keeps its newest rows that fit. A seed used to be dropped whole past
/// the budget, so the longest histories came back with none at all. `None`
/// only when even the bounded replay fails (an upload too large to replay).
pub(in crate::mux) fn fit_seed(
    previous: TerminalReplay,
    scrollback: usize,
) -> Option<TerminalReplay> {
    let budget = crate::surface::SEED_REPLAY_MAX_BYTES;
    if previous.bytes.len() <= budget {
        return Some(previous);
    }
    let (cols, rows) = (previous.cols.max(1), previous.rows.max(1));
    let mut terminal =
        ghostty_vt::Terminal::new(cols, rows, scrollback, ghostty_vt::Callbacks::default()).ok()?;
    terminal.vt_write(&previous.bytes);
    let bytes = terminal.vt_replay_bounded(budget).ok()?.into_self_contained_bytes();
    (bytes.len() <= budget).then_some(TerminalReplay { cols, rows, bytes })
}

/// The previous screen (dropped whole when it would not fit; [`fit_seed`]
/// bounds it first), the mode reset
/// and one dim `marker` line (none: no line), bounded by
/// `VT_REPLAY_MAX_BYTES`.
pub(in crate::mux) fn respawn_seed(previous: Option<Vec<u8>>, marker: Option<&str>) -> Vec<u8> {
    let budget = crate::surface::VT_REPLAY_MAX_BYTES.saturating_sub(MARKER_HEADROOM_BYTES);
    let mut seed = previous.filter(|previous| previous.len() <= budget).unwrap_or_default();
    let had_screen = !seed.is_empty();
    seed.extend_from_slice(MODE_RESET);
    if had_screen {
        seed.extend_from_slice(b"\r\n");
    }
    push_marker(&mut seed, marker);
    seed
}

/// One dim `marker` line (none: nothing).
fn push_marker(seed: &mut Vec<u8>, marker: Option<&str>) {
    if let Some(marker) = marker {
        seed.extend_from_slice(b"\x1b[2m");
        seed.extend(marker.chars().filter(|c| !c.is_control()).collect::<String>().bytes());
        seed.extend_from_slice(b"\x1b[0m\r\n");
    }
}

#[cfg(test)]
#[path = "launch_tests.rs"]
mod tests;
