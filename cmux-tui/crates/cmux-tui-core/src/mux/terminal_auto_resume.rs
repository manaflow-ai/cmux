//! Auto-resume for agent terminals whose turn ended on a retryable error.
//!
//! `acpmux` (`acpmux/src/hub/auto_resume.rs`) and OptChat Chief already resume sessions whose
//! turn failed on a transient network, capacity, PTY, or quota error. An agent CLI running
//! directly in a cmux terminal (`agy`, `claude`, `codex`, ...) passes through this daemon
//! instead: its hooks and screen-detector transitions land here, and this daemon owns its
//! screen and input.
//!
//! On each turn completion (`agent.turn.completed`, a non-tool `agent.error.reported`, or a
//! non-hook `Working -> Idle` transition), the timer thread inspects the turn's last reply
//! and (when the hook carried no reply) the tail block above the terminal's input box. When
//! the turn ended on a retryable error and was not stopped by the user, it arms one retry per
//! terminal:
//! - Quota / rate-limit errors with a stated reset duration (`Resets in 11m24s`, `retry after
//!   60s`) wait until that reset plus a short margin, instead of burning retries early.
//!   Weekly or multi-day limits without a within-cap reset wait are not retried on short
//!   backoff.
//! - Other retryable errors (network drops, capacity/5xx, `failed to create PTY`) follow
//!   `agents.autoRetry.*` settings (`enabled`, `intervalSeconds`, `attempts`; default 4 tries
//!   at 10s, 60s, 300s, 1200s).
//! - Retries are capped per failing chain (multi-call turns with repeated `PreInvocation` /
//!   `Working` signals do not reset the count); a normal turn completion or user input resets
//!   the count. Closing the terminal, ending the session, pressing Ctrl-C/Escape, typing into
//!   the terminal, or an open approval/question dialog disarms immediately.

mod classify;

use super::{AgentState, Mux};
use crate::resource::TerminalPublicId;
use classify::{
    MIN_DELAY_MS, Retryable, contains_stop_key, delays_from_settings, detect_retryable,
    input_box_ready, input_box_text, is_non_typing_input, screen_has_dialog,
};
#[cfg(test)]
use classify::{DEFAULT_DELAYS_MS, QUOTA_BUFFER_MS, classify_error};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError, Weak, mpsc};
use std::time::{Duration, Instant};

/// Gap between typing `"continue"` and pressing Return (`cmd_terminal_io::TYPED_SUBMIT_GAP`).
const SUBMIT_GAP: Duration = Duration::from_millis(250);
const CONTINUE_TEXT: &[u8] = b"continue";

/// The mux's handle on the auto-resume timer thread.
#[derive(Default)]
pub(super) struct TerminalAutoResume {
    sender: Mutex<Option<mpsc::Sender<Command>>>,
    /// Pending `TurnEnded` commands queued in the channel (AcqRel).
    pending_turns: Arc<AtomicUsize>,
    /// Armed entries plus states with non-zero attempts or pending auto-resume starts (Release/Acquire).
    tracked_count: Arc<AtomicUsize>,
}

#[derive(Debug)]
enum Command {
    TurnEnded { terminal: TerminalPublicId, session: Option<String>, from_error_hook: bool },
    TurnStarted(TerminalPublicId),
    Disarm(TerminalPublicId),
    UserInput(TerminalPublicId),
    UserStopped(TerminalPublicId),
    Forget(TerminalPublicId),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Stage {
    Type,
    Submit,
}

#[derive(Clone, Debug)]
struct Armed {
    due: Instant,
    stage: Stage,
    session: Option<String>,
    allow_error_blocked: bool,
    input_gen: u64,
    last_input: Option<u64>,
    attempt: u32,
}

#[derive(Default)]
struct TerminalState {
    in_turn: bool,
    attempts: u32,
    resumed_pending_start: bool,
    user_stopped: bool,
    input_gen: u64,
    last_seen_reply_at_ms: Option<u64>,
}

/// Terminal view used when arming and firing; implemented by [`MuxTarget`] and tests.
trait Target {
    fn delays(&self) -> Vec<u64>;
    fn ready(&self, session: Option<&str>, allow_error_blocked: bool) -> bool;
    fn last_input(&self) -> Option<u64>;
    fn reply(&self) -> Option<(String, u64)>;
    fn screen(&self) -> Option<String>;
    fn write(&self, bytes: &[u8]) -> bool;
}

#[derive(Default)]
struct Timer {
    armed: HashMap<TerminalPublicId, Armed>,
    states: HashMap<TerminalPublicId, TerminalState>,
}

impl Timer {
    fn next_due(&self) -> Option<Instant> {
        self.armed.values().map(|entry| entry.due).min()
    }

    fn tracked_count(&self) -> usize {
        self.armed.len().saturating_add(
            self.states.values().filter(|s| s.attempts > 0 || s.resumed_pending_start).count(),
        )
    }

    fn turn_ended<T: Target>(
        &mut self,
        terminal: &TerminalPublicId,
        session: Option<String>,
        from_error_hook: bool,
        now: Instant,
        target: &T,
    ) {
        let was_in_turn = self.states.get(terminal).is_some_and(|s| s.in_turn);
        let state = self.states.entry(terminal.clone()).or_default();
        state.in_turn = false;
        state.resumed_pending_start = false;
        if state.user_stopped {
            self.armed.remove(terminal);
            state.user_stopped = false;
            state.attempts = 0;
            return;
        }
        let fresh_reply = target.reply().and_then(|(text, at_ms)| {
            if state.last_seen_reply_at_ms == Some(at_ms) {
                return None;
            }
            state.last_seen_reply_at_ms = Some(at_ms);
            Some(text)
        });
        // A duplicate end-of-turn hook for the same failure (e.g. StopFailure then Stop, or
        // Stop then turn-completion) with no new reply keeps the already-armed retry intact.
        if !was_in_turn && self.armed.contains_key(terminal) && fresh_reply.is_none() {
            return;
        }
        self.armed.remove(terminal);
        let screen = target.screen();
        let Some(kind) =
            detect_retryable(fresh_reply.as_deref(), screen.as_deref(), from_error_hook)
        else {
            state.attempts = 0;
            return;
        };
        let delays = target.delays();
        let attempt_index = usize::try_from(state.attempts).unwrap_or(usize::MAX);
        let Some(&backoff_ms) = delays.get(attempt_index) else {
            return;
        };
        let wait_ms = match kind {
            Retryable::Quota { wait_ms: Some(ms), .. } => ms.max(MIN_DELAY_MS),
            Retryable::Quota { wait_ms: None, allow_backoff: false } => return,
            Retryable::Quota { wait_ms: None, allow_backoff: true } | Retryable::Transient => {
                backoff_ms
            }
        };
        if !target.ready(session.as_deref(), from_error_hook) {
            return;
        }
        let Some(due) = now.checked_add(Duration::from_millis(wait_ms)) else {
            return;
        };
        self.armed.insert(
            terminal.clone(),
            Armed {
                due,
                stage: Stage::Type,
                session,
                allow_error_blocked: from_error_hook,
                input_gen: state.input_gen,
                last_input: target.last_input(),
                attempt: state.attempts.saturating_add(1),
            },
        );
    }

    fn turn_started(&mut self, terminal: &TerminalPublicId) {
        self.armed.remove(terminal);
        let state = self.states.entry(terminal.clone()).or_default();
        // Multi-call turns (e.g. Antigravity PreInvocation before every LLM call) emit repeated
        // TurnStarted events inside one turn; only the initial transition updates retry state.
        if state.in_turn {
            return;
        }
        state.in_turn = true;
        state.user_stopped = false;
        if state.resumed_pending_start {
            state.resumed_pending_start = false;
        } else {
            state.attempts = 0;
        }
    }

    fn disarm(&mut self, terminal: &TerminalPublicId) {
        self.armed.remove(terminal);
    }

    fn user_input(&mut self, terminal: &TerminalPublicId, stopped: bool) {
        self.armed.remove(terminal);
        let state = if stopped {
            self.states.entry(terminal.clone()).or_default()
        } else {
            let Some(state) = self.states.get_mut(terminal) else { return };
            state
        };
        state.input_gen = state.input_gen.wrapping_add(1);
        state.attempts = 0;
        state.resumed_pending_start = false;
        if stopped {
            state.user_stopped = true;
        }
    }

    fn forget(&mut self, terminal: &TerminalPublicId) {
        self.armed.remove(terminal);
        self.states.remove(terminal);
    }

    fn fire_due<T: Target>(
        &mut self,
        now: Instant,
        mut make_target: impl FnMut(&TerminalPublicId) -> Option<T>,
    ) {
        let due: Vec<TerminalPublicId> = self
            .armed
            .iter()
            .filter(|(_, entry)| entry.due <= now)
            .map(|(terminal, _)| terminal.clone())
            .collect();
        for terminal in due {
            let Some(entry) = self.armed.remove(&terminal) else { continue };
            let current_gen = self.states.get(&terminal).map_or(0, |s| s.input_gen);
            if current_gen != entry.input_gen {
                continue;
            }
            let Some(target) = make_target(&terminal) else { continue };
            let screen = target.screen();
            let dialog = screen.as_deref().is_some_and(screen_has_dialog);
            let untouched = target.last_input() == entry.last_input && !dialog;
            match entry.stage {
                Stage::Type => {
                    if target.delays().is_empty()
                        || !untouched
                        || !target.ready(entry.session.as_deref(), entry.allow_error_blocked)
                        || !screen.as_deref().is_none_or(input_box_ready)
                    {
                        continue;
                    }
                    if target.write(CONTINUE_TEXT)
                        && let Some(due) = Instant::now().max(now).checked_add(SUBMIT_GAP)
                    {
                        self.armed.insert(terminal, Armed { due, stage: Stage::Submit, ..entry });
                    }
                }
                Stage::Submit => {
                    let box_text = screen.as_deref().and_then(input_box_text);
                    let box_holds_continue =
                        box_text.as_deref().is_none_or(|t| t.as_bytes() == CONTINUE_TEXT);
                    if untouched
                        && box_holds_continue
                        && target.ready(entry.session.as_deref(), entry.allow_error_blocked)
                    {
                        if target.write(b"\r") {
                            let state = self.states.entry(terminal).or_default();
                            state.attempts = entry.attempt;
                            state.resumed_pending_start = true;
                        }
                    } else if untouched
                        && box_text.as_deref().is_some_and(|t| t.as_bytes() == CONTINUE_TEXT)
                    {
                        let _ = target.write(&[0x7f; CONTINUE_TEXT.len()]);
                    }
                }
            }
        }
    }
}

impl Mux {
    /// Starts the terminal agent auto-resume timer thread (called once by the daemon).
    pub fn start_terminal_auto_resume(self: &Arc<Self>) {
        let (sender, receiver) = mpsc::channel();
        let mux = Arc::downgrade(self);
        let pending_turns = Arc::clone(&self.terminal_auto_resume.pending_turns);
        let tracked_count = Arc::clone(&self.terminal_auto_resume.tracked_count);
        let spawned = std::thread::Builder::new()
            .name("mux-terminal-auto-resume".into())
            .spawn(move || run(&mux, receiver, pending_turns, tracked_count));
        match spawned {
            Ok(_) => {
                *self.terminal_auto_resume.sender.lock().unwrap_or_else(PoisonError::into_inner) =
                    Some(sender);
            }
            Err(_) => self.report_internal_diagnostic("terminal auto-resume not started"),
        }
    }

    /// Stops the auto-resume timer during daemon shutdown so no due retry writes on exit.
    pub(super) fn stop_terminal_auto_resume(&self) {
        self.terminal_auto_resume.sender.lock().unwrap_or_else(PoisonError::into_inner).take();
    }

    fn send_terminal_auto_resume(&self, command: Command) {
        let is_turn_end = matches!(command, Command::TurnEnded { .. });
        let sender =
            self.terminal_auto_resume.sender.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(sender) = sender.as_ref() else { return };
        if is_turn_end {
            self.terminal_auto_resume.pending_turns.fetch_add(1, Ordering::AcqRel);
        }
        if sender.send(command).is_err() && is_turn_end {
            self.terminal_auto_resume.pending_turns.fetch_sub(1, Ordering::AcqRel);
        }
    }

    /// Notifies the auto-resume timer about a live, non-held agent hook on `terminal`.
    pub(super) fn note_terminal_auto_resume_hook(
        &self,
        ingress: &crate::JournalIngress,
        terminal: &TerminalPublicId,
    ) {
        let native_event =
            ingress.payload.get("native_event").and_then(Value::as_str).unwrap_or_default();
        let session = ingress
            .payload
            .pointer("/normalized/agent_session_id")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let command = match ingress.kind.as_str() {
            "agent.turn.completed" => {
                Command::TurnEnded { terminal: terminal.clone(), session, from_error_hook: false }
            }
            "agent.error.reported" if !crate::agent_hooks::is_tool_completion(native_event) => {
                Command::TurnEnded { terminal: terminal.clone(), session, from_error_hook: true }
            }
            "agent.turn.started" => Command::TurnStarted(terminal.clone()),
            "agent.approval.requested"
            | "agent.question.requested"
            | "agent.plan_review.requested" => Command::Disarm(terminal.clone()),
            "agent.session.started" | "agent.session.ended" => Command::Forget(terminal.clone()),
            _ => return,
        };
        self.send_terminal_auto_resume(command);
    }

    /// Notifies the timer about non-hook agent transitions (e.g. screen-detection plugin).
    pub(super) fn note_terminal_auto_resume_transition(
        &self,
        terminal: &TerminalPublicId,
        previous: Option<AgentState>,
        next: AgentState,
        session: Option<String>,
    ) {
        let command = match (previous, next) {
            (Some(AgentState::Working), AgentState::Idle) => {
                Command::TurnEnded { terminal: terminal.clone(), session, from_error_hook: false }
            }
            (_, AgentState::Working) if previous != Some(AgentState::Working) => {
                Command::TurnStarted(terminal.clone())
            }
            (_, AgentState::Blocked) => Command::Disarm(terminal.clone()),
            (_, AgentState::Done) => Command::Forget(terminal.clone()),
            _ => return,
        };
        self.send_terminal_auto_resume(command);
    }

    /// Notifies the timer about user input on `surface` (called before writing bytes to PTY).
    pub(crate) fn note_terminal_auto_resume_input(&self, surface: &crate::Surface, bytes: &[u8]) {
        if is_non_typing_input(bytes) {
            return;
        }
        let stopped = contains_stop_key(bytes);
        if !stopped
            && self.terminal_auto_resume.pending_turns.load(Ordering::Acquire) == 0
            && self.terminal_auto_resume.tracked_count.load(Ordering::Acquire) == 0
        {
            return;
        }
        let Some(terminal) = surface.terminal_public_id() else { return };
        let cmd = if stopped {
            Command::UserStopped(terminal.clone())
        } else {
            Command::UserInput(terminal.clone())
        };
        self.send_terminal_auto_resume(cmd);
    }

    /// Terminal removed or hook session ended: forget all auto-resume state.
    pub(super) fn forget_terminal_auto_resume(&self, terminal: &TerminalPublicId) {
        self.send_terminal_auto_resume(Command::Forget(terminal.clone()));
    }

    /// Reads the synchronously updated `agent_records` (never the async `agent_roster`) so
    /// arm-time readiness checks do not race the background roster worker.
    fn terminal_auto_resume_surface(
        self: &Arc<Self>,
        terminal: &TerminalPublicId,
        session: Option<&str>,
        allow_error_blocked: bool,
    ) -> Option<Arc<crate::Surface>> {
        let record = self
            .agent_records
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(terminal)
            .cloned()?;
        let ok_state = record.state == AgentState::Idle
            || (allow_error_blocked && record.state == AgentState::Blocked);
        if !ok_state || (session.is_some() && record.agent_session_id.as_deref() != session) {
            return None;
        }
        self.resource_surface_for_terminal(terminal)
            .and_then(|id| self.surface(id))
            .filter(|surface| !surface.is_dead())
    }
}

struct MuxTarget {
    mux: Arc<Mux>,
    terminal: TerminalPublicId,
    surface: Arc<crate::Surface>,
}

impl Target for MuxTarget {
    fn delays(&self) -> Vec<u64> {
        delays_from_settings(&self.mux.settings_effective_root())
    }
    fn ready(&self, session: Option<&str>, allow_error_blocked: bool) -> bool {
        self.mux
            .terminal_auto_resume_surface(&self.terminal, session, allow_error_blocked)
            .is_some()
    }
    fn last_input(&self) -> Option<u64> {
        self.surface.terminal_last_input()
    }
    fn reply(&self) -> Option<(String, u64)> {
        self.mux.agent_last_reply_text(&self.terminal).map(|r| (r.text, r.at_ms))
    }
    fn screen(&self) -> Option<String> {
        self.surface.try_with_terminal(|t| t.active_text_unwrapped()).ok()?.ok()
    }
    fn write(&self, bytes: &[u8]) -> bool {
        self.surface.write_bytes(bytes).is_ok()
    }
}

fn mux_target(mux: &Arc<Mux>, terminal: &TerminalPublicId) -> Option<MuxTarget> {
    let surface = mux
        .resource_surface_for_terminal(terminal)
        .and_then(|id| mux.surface(id))
        .filter(|surface| !surface.is_dead())?;
    Some(MuxTarget { mux: Arc::clone(mux), terminal: terminal.clone(), surface })
}

fn apply_command(mux: &Arc<Mux>, timer: &mut Timer, pending_turns: &AtomicUsize, command: Command) {
    match command {
        Command::TurnEnded { terminal, session, from_error_hook } => {
            if let Some(target) = mux_target(mux, &terminal) {
                timer.turn_ended(&terminal, session, from_error_hook, Instant::now(), &target);
            } else {
                timer.forget(&terminal);
            }
            pending_turns.fetch_sub(1, Ordering::AcqRel);
        }
        Command::TurnStarted(terminal) => timer.turn_started(&terminal),
        Command::Disarm(terminal) => timer.disarm(&terminal),
        Command::UserInput(terminal) => timer.user_input(&terminal, false),
        Command::UserStopped(terminal) => timer.user_input(&terminal, true),
        Command::Forget(terminal) => timer.forget(&terminal),
    }
}

fn run(
    mux: &Weak<Mux>,
    receiver: mpsc::Receiver<Command>,
    pending_turns: Arc<AtomicUsize>,
    tracked_count: Arc<AtomicUsize>,
) {
    let mut timer = Timer::default();
    loop {
        tracked_count.store(timer.tracked_count(), Ordering::Release);
        let command = match timer.next_due() {
            Some(due) => receiver.recv_timeout(due.saturating_duration_since(Instant::now())),
            None => receiver.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected),
        };
        let Some(mux_arc) = mux.upgrade() else { return };
        if mux_arc.shutting_down.load(Ordering::Acquire) {
            return;
        }
        match command {
            Ok(cmd) => apply_command(&mux_arc, &mut timer, &pending_turns, cmd),
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => return,
        }
        while let Ok(cmd) = receiver.try_recv() {
            apply_command(&mux_arc, &mut timer, &pending_turns, cmd);
        }
        timer.fire_due(Instant::now(), |terminal| mux_target(&mux_arc, terminal));
    }
}

#[cfg(test)]
#[path = "terminal_auto_resume_tests.rs"]
mod tests;
