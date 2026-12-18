//! Password prompts (`password-input-v1`): which terminals' foreground program reads a password.
//!
//! The app's Ghostty surface is a mirror with no PTY, so it cannot see what Ghostty's own termio
//! polls (ghostty `src/termio/Exec.zig` `termiosTimer`): the PTY in canonical mode with echo off
//! (sudo, ssh, passwd, gpg, `read -s`). The daemon owns the PTY master and reads it here, with
//! Ghostty's heuristic, and tells that terminal's attach streams (`password-input`); the app turns
//! on macOS secure keyboard entry while the terminal has focus and shows its lock badge.
//!
//! Cost: nothing while no terminal prints. A terminal that printed is read once at the next tick
//! (a program turns echo off and then prints its prompt), and a terminal at a prompt is read every
//! tick until echo is back on (the typed password prints nothing). One thread per daemon, started
//! by the first output, asleep while there is nothing to read.

use std::collections::HashSet;
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::Duration;

use super::*;
use crate::panic_free::RecoverPoison;

/// Ghostty's own poll interval (`TERMIOS_POLL_MS`).
pub(crate) const PASSWORD_INPUT_TICK: Duration = Duration::from_millis(200);

/// What one read of a terminal's PTY says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PasswordInputRead {
    /// Canonical mode with echo off: a password prompt.
    Prompt,
    /// Any other mode.
    NoPrompt,
    /// The PTY is busy (a paste holds the terminal's runtime): read it again next tick.
    Busy,
    /// No PTY master here (a byte backend, a host without custody, a browser, gone).
    Unknown,
}

/// A termios local-mode word read as Ghostty does: canonical and not echoing.
pub(crate) fn is_password_mode(canonical: bool, echo: bool) -> bool {
    canonical && !echo
}

/// Reads the mode of the PTY whose master (or slave) is `fd`. A master reads its slave's termios
/// on macOS and on Linux (`tty_mode_ioctl` takes the master's link).
#[cfg(unix)]
pub(crate) fn read_password_mode(fd: std::os::fd::RawFd) -> PasswordInputRead {
    let mut termios = std::mem::MaybeUninit::<libc::termios>::zeroed();
    // SAFETY: tcgetattr writes one termios into a live, zeroed local.
    if unsafe { libc::tcgetattr(fd, termios.as_mut_ptr()) } != 0 {
        return PasswordInputRead::Unknown;
    }
    // SAFETY: tcgetattr succeeded and filled it.
    let flags = unsafe { termios.assume_init() }.c_lflag;
    if is_password_mode(flags & libc::ICANON != 0, flags & libc::ECHO != 0) {
        PasswordInputRead::Prompt
    } else {
        PasswordInputRead::NoPrompt
    }
}

#[derive(Default)]
struct WatchState {
    /// Terminals (runtime ids) that printed since the last tick.
    dirty: HashSet<SurfaceId>,
    /// Terminals at a password prompt now.
    active: HashSet<SurfaceId>,
    started: bool,
    stopped: bool,
}

#[derive(Default)]
struct Shared {
    state: Mutex<WatchState>,
    wake: Condvar,
}

/// The daemon's password prompt watch. Dropped with the mux: its thread ends.
#[derive(Default)]
pub(crate) struct PasswordInputWatch {
    shared: Arc<Shared>,
}

impl Drop for PasswordInputWatch {
    fn drop(&mut self) {
        self.shared.state.lock().recover_poison().stopped = true;
        self.shared.wake.notify_all();
    }
}

impl PasswordInputWatch {
    /// `runtime` printed: read its PTY at the next tick. One lock and a set insert.
    pub(crate) fn note_output(&self, mux: &Arc<Mux>, runtime: SurfaceId) {
        let mut state = self.shared.state.lock().recover_poison();
        let was_idle = state.dirty.is_empty() && state.active.is_empty();
        state.dirty.insert(runtime);
        if !state.started {
            state.started = true;
            let shared = self.shared.clone();
            let mux = Arc::downgrade(mux);
            let started = std::thread::Builder::new()
                .name("mux-password-input".into())
                .spawn(move || run(&shared, &mux));
            if started.is_err() {
                // No watch on this daemon; the next output tries again.
                state.started = false;
            }
        } else if was_idle {
            self.shared.wake.notify_all();
        }
    }

    /// Whether `runtime` is at a password prompt, as of the last tick.
    pub(crate) fn is_active(&self, runtime: SurfaceId) -> bool {
        self.shared.state.lock().recover_poison().active.contains(&runtime)
    }
}

fn run(shared: &Shared, mux: &Weak<Mux>) {
    let mut state = shared.state.lock().recover_poison();
    loop {
        if state.stopped {
            return;
        }
        if state.dirty.is_empty() && state.active.is_empty() {
            state = shared.wake.wait(state).recover_poison();
            continue;
        }
        // One tick: a burst of output costs one read, and a prompt is read 5 times a second.
        state = shared.wake.wait_timeout(state, PASSWORD_INPUT_TICK).recover_poison().0;
        if state.stopped {
            return;
        }
        let mut check: HashSet<SurfaceId> = state.dirty.drain().collect();
        check.extend(state.active.iter().copied());
        drop(state);
        let Some(owner) = mux.upgrade() else { return };
        let reads: Vec<(SurfaceId, PasswordInputRead)> =
            check.into_iter().map(|id| (id, owner.read_password_input(id))).collect();
        let mut changes = Vec::new();
        state = shared.state.lock().recover_poison();
        for (id, read) in reads {
            match read {
                PasswordInputRead::Prompt => {
                    if state.active.insert(id) {
                        changes.push((id, true));
                    }
                }
                PasswordInputRead::NoPrompt | PasswordInputRead::Unknown => {
                    if state.active.remove(&id) {
                        changes.push((id, false));
                    }
                }
                PasswordInputRead::Busy => {
                    state.dirty.insert(id);
                }
            }
        }
        if changes.is_empty() {
            continue;
        }
        drop(state);
        for (id, active) in changes {
            for placement in owner.terminal_event_placements(id) {
                owner.emit(MuxEvent::PasswordInputChanged { surface: placement, active });
            }
        }
        drop(owner);
        state = shared.state.lock().recover_poison();
    }
}

impl Mux {
    /// A terminal's reader read output: its PTY's mode may have changed.
    pub(crate) fn note_password_input_output(self: &Arc<Self>, runtime: SurfaceId) {
        self.password_input.note_output(self, runtime);
    }

    /// Reads the PTY mode of the terminal `id` (a placement or a runtime id) now.
    pub(crate) fn read_password_input(&self, id: SurfaceId) -> PasswordInputRead {
        self.surface(id).map_or(PasswordInputRead::Unknown, |surface| surface.password_input())
    }

    /// Whether the terminal shown by placement `surface` is at a password prompt: what an attach
    /// stream says first. A prompt the watch has not seen (no output since this daemon took the
    /// terminal) is read now and handed to the watch, which then reports its end.
    pub(crate) fn password_input_for_attach(self: &Arc<Self>, surface: SurfaceId) -> bool {
        let Some(found) = self.surface(surface) else { return false };
        let Some(runtime) = found.terminal_runtime_id() else { return false };
        if self.password_input.is_active(runtime) {
            return true;
        }
        let prompt = found.password_input() == PasswordInputRead::Prompt;
        if prompt {
            self.password_input.note_output(self, runtime);
        }
        prompt
    }
}

#[cfg(test)]
#[path = "password_input_tests.rs"]
mod tests;
