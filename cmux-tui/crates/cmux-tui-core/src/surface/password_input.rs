//! The terminal's PTY mode for the password prompt watch (`mux/password_input.rs`).

use super::*;
use crate::mux::PasswordInputRead;

impl Surface {
    /// Whether this terminal's foreground program reads a password now (canonical mode, echo
    /// off), read on the PTY master this daemon holds: its own (a local or holder terminal) or
    /// the custody copy of its host's. Never waits for the runtime lock: a paste holding it makes
    /// the read [`PasswordInputRead::Busy`].
    pub(crate) fn password_input(&self) -> PasswordInputRead {
        #[cfg(unix)]
        {
            let Some(pty) = self.as_pty() else { return PasswordInputRead::Unknown };
            let runtime = match pty.runtime.try_lock() {
                Ok(runtime) => runtime,
                Err(TryLockError::Poisoned(poison)) => poison.into_inner(),
                Err(TryLockError::WouldBlock) => return PasswordInputRead::Busy,
            };
            let fd = match &*runtime {
                PtyRuntime::Local { master, .. } => {
                    master.as_ref().and_then(|master| master.as_raw_fd())
                }
                PtyRuntime::Hosted(host) => {
                    use std::os::fd::AsRawFd;
                    host.pty_custody.as_ref().map(|custody| custody.master.as_raw_fd())
                }
                PtyRuntime::ExitedHosted => None,
            };
            fd.map_or(PasswordInputRead::Unknown, crate::mux::read_password_mode)
        }
        #[cfg(not(unix))]
        {
            PasswordInputRead::Unknown
        }
    }
}
