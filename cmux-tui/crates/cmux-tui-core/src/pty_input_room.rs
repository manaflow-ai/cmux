//! Interactive input to a PTY child: written as is, except mouse wheel and
//! motion reports that would not fit in the child's input queue whole.
//!
//! A program that stops reading while the wheel turns (Codex redrawing its
//! transcript) lets the reports pile up. On macOS the PTY input queue holds
//! 1022 bytes; once it is full the kernel takes what fits and cuts the next
//! report in the middle, and the program reads a short chunk. crossterm
//! takes an ESC at the end of a short chunk for the Esc key, so the rest of
//! that report (`[<65;27;20M`) is typed into the prompt
//! (https://github.com/manaflow-ai/cmux/issues/22265). Wheel and motion
//! reports are only ever written whole, while the queue keeps room for keys:
//! one that would not fit is dropped, as a terminal coalesces the wheel.

use std::io::{self, Write};
#[cfg(unix)]
use std::os::fd::RawFd;

use cmux_pty::MasterPty;
pub(crate) use cmux_pty::is_lossy_mouse_input;

/// Writes `payload` to the PTY child of `master` through `writer`, unless
/// [`admits`] drops it. Returns false when the payload was dropped.
pub(crate) fn write_input(
    master: Option<&dyn MasterPty>,
    writer: &mut dyn Write,
    payload: &[u8],
) -> io::Result<bool> {
    if let Some(master) = master
        && !admits(master, payload)
    {
        return Ok(false);
    }
    writer.write_all(payload)?;
    writer.flush()?;
    Ok(true)
}

/// Whether `payload` goes to the PTY child of `master` now: any input but
/// wheel and motion reports, and those only while the child's input queue
/// has room for all of them. Never blocks.
pub(crate) fn admits(master: &dyn MasterPty, payload: &[u8]) -> bool {
    #[cfg(unix)]
    let master_fd = master.as_raw_fd();
    #[cfg(not(unix))]
    let master_fd = {
        let _ = master;
        None
    };
    admits_fd(master_fd, payload)
}

#[cfg(unix)]
type MasterFd = RawFd;
#[cfg(not(unix))]
type MasterFd = ();

fn admits_fd(master_fd: Option<MasterFd>, payload: &[u8]) -> bool {
    !is_lossy_mouse_input(payload) || lossy_input_fits(master_fd, payload.len())
}

/// [`write_input`] for the PTY master `master_fd`.
#[cfg(all(test, target_os = "macos"))]
pub(crate) fn write_input_fd(
    master_fd: Option<RawFd>,
    writer: &mut dyn Write,
    payload: &[u8],
) -> io::Result<bool> {
    if !admits_fd(master_fd, payload) {
        return Ok(false);
    }
    writer.write_all(payload)?;
    writer.flush()?;
    Ok(true)
}

/// The macOS PTY input queue: TTYHOG (1024) less the two bytes the tty
/// keeps free.
#[cfg(target_os = "macos")]
const INPUT_QUEUE_BYTES: usize = 1022;

/// What wheel and motion reports leave free in the input queue, so a key,
/// a click or a paste typed behind them still goes in whole.
#[cfg(target_os = "macos")]
const KEY_ROOM_BYTES: usize = 128;

/// Whether `len` more bytes of wheel or motion reports fit in the child's
/// input queue, keeping [`KEY_ROOM_BYTES`] free. On macOS `FIONREAD` on the
/// master counts the bytes the child has not read yet. A child in canonical
/// mode is counted by its finished lines only, so cooked input is not capped;
/// programs that ask for mouse reports read raw.
#[cfg(target_os = "macos")]
fn lossy_input_fits(master_fd: Option<MasterFd>, len: usize) -> bool {
    let Some(fd) = master_fd else {
        return true;
    };
    let mut pending: libc::c_int = 0;
    if unsafe { libc::ioctl(fd, libc::FIONREAD, &mut pending) } != 0 {
        return true;
    }
    usize::try_from(pending).unwrap_or(0) + len <= INPUT_QUEUE_BYTES - KEY_ROOM_BYTES
}

/// The bytes the PTY child of `master` has not read yet (`FIONREAD` on the macOS master), for the paste pacer
/// (`paste_pacing`). `None` when the PTY cannot say: elsewhere the master's count is its output, not the child's
/// input.
pub(crate) fn unread_input(master: &dyn MasterPty) -> Option<usize> {
    #[cfg(target_os = "macos")]
    {
        let fd = master.as_raw_fd()?;
        let mut pending: libc::c_int = 0;
        if unsafe { libc::ioctl(fd, libc::FIONREAD, &mut pending) } != 0 {
            return None;
        }
        usize::try_from(pending).ok()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = master;
        None
    }
}

/// Elsewhere every report is written as before: the cut has not been seen
/// or reproduced off macOS, whose queue is the smallest.
#[cfg(not(target_os = "macos"))]
fn lossy_input_fits(_master_fd: Option<MasterFd>, _len: usize) -> bool {
    true
}

#[cfg(all(test, target_os = "macos"))]
#[path = "pty_input_room_tests.rs"]
mod tests;
