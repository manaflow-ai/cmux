//! Whether a terminal's shell waits for a command in its line editor, read
//! from the terminal's modes: how the daemon sees the prompt of a shell that
//! has no integration to mark it (macOS's own /bin/bash).
//!
//! A line editor (readline, zle, fish, reedline, libedit) reads keys itself:
//! no line mode, no echo, and Return not turned into a newline. Outside its
//! prompt a shell puts the modes back, so its startup files, a program they
//! run and a `read` or a password question of theirs all look different.

use super::*;

impl Surface {
    /// Whether a program reads keys through a line editor on this terminal
    /// now. False for a terminal whose PTY this daemon does not hold.
    #[cfg(unix)]
    pub(crate) fn line_editor_reads(&self) -> bool {
        let Some(pty) = self.as_pty() else { return false };
        let runtime = pty.runtime.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let PtyRuntime::Local { master: Some(master), .. } = &*runtime else { return false };
        let Some(master) = master.as_raw_fd() else { return false };
        let mut modes = std::mem::MaybeUninit::<libc::termios>::zeroed();
        // SAFETY: the runtime lock keeps the PTY open, and `modes` is
        // writable for one termios.
        if unsafe { libc::tcgetattr(master, modes.as_mut_ptr()) } != 0 {
            return false;
        }
        // SAFETY: tcgetattr initialized the structure.
        editor_modes(&unsafe { modes.assume_init() })
    }

    #[cfg(not(unix))]
    pub(crate) fn line_editor_reads(&self) -> bool {
        false
    }
}

/// zle swaps Return and newline (`INLCR` with `ICRNL`); every other editor
/// takes Return as it is. A bare `read -s -n 1` keeps `ICRNL` alone.
#[cfg(unix)]
fn editor_modes(modes: &libc::termios) -> bool {
    modes.c_lflag & (libc::ICANON | libc::ECHO) == 0
        && (modes.c_iflag & libc::ICRNL == 0 || modes.c_iflag & libc::INLCR != 0)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn only_a_line_editor_reads_keys_itself() {
        let editor = |lflag: libc::tcflag_t, iflag: libc::tcflag_t| {
            // SAFETY: termios is plain integers; zero is a valid value of each.
            let mut modes: libc::termios = unsafe { std::mem::zeroed() };
            modes.c_lflag = lflag;
            modes.c_iflag = iflag;
            editor_modes(&modes)
        };
        assert!(editor(libc::ISIG, 0), "readline, fish, reedline");
        assert!(editor(libc::ISIG, libc::ICRNL | libc::INLCR), "zle");
        assert!(!editor(libc::ICANON | libc::ECHO, libc::ICRNL), "startup files");
        assert!(!editor(libc::ICANON, libc::ICRNL), "a password question");
        assert!(!editor(0, libc::ICRNL), "read -s -n 1");
        assert!(!editor(libc::ECHO, libc::ICRNL), "read -n 1");
    }
}
