//! Interruptible terminal graphics output and SWAR Kitty APC framing scanners.

use std::io;
#[cfg(test)]
use std::io::Write;
#[cfg(unix)]
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
#[cfg(unix)]
use std::time::{Duration, Instant};

use super::WritePermit;

/// Bound one stdout-lock hold while preserving complete Kitty APC commands.
/// This lets ordinary terminal draws make progress during multi-megabyte
/// image uploads without ever interleaving bytes inside one protocol command.
pub(super) const MAX_LOCKED_GRAPHICS_WRITE_BYTES: usize = 64 * 1024;
pub(super) const CONTROL_STRING_CANCEL: u8 = 0x18;
pub(super) const DELETE_ALL_GRAPHICS: &[u8] = b"\x1b_Ga=d,d=A,q=2;\x1b\\";
pub(super) const TERMINATE_MULTIPART_GRAPHICS: &[u8] =
    b"\x1b_Gq=2,m=0;\x1b\\\x1b_Ga=d,d=A,q=2;\x1b\\";
#[cfg(unix)]
const OUTPUT_POLL_INTERVAL_MS: i32 = 20;
#[cfg(unix)]
const CONTROL_STRING_ABORT_TIMEOUT: Duration = Duration::from_millis(200);
#[cfg(unix)]
const GRAPHICS_SEGMENT_WRITE_TIMEOUT: Duration = Duration::from_millis(200);

pub(super) trait GraphicsOutput: Send + 'static {
    /// Write one complete group of Kitty APC commands. `Ok(false)` means
    /// cancellation or snapshot supersession won before the complete group
    /// was emitted. `emitted` reports accepted bytes even when the write
    /// stops early, so completed multipart chunks can still be recovered.
    fn write_segment(
        &mut self,
        bytes: &[u8],
        permit: &WritePermit<'_>,
        emitted: &mut usize,
    ) -> io::Result<bool>;

    /// Write protocol recovery bytes without honoring the permit that caused
    /// the interruption. Production implementations must keep this bounded.
    fn write_recovery(&mut self, bytes: &[u8]) -> io::Result<()>;
}

#[cfg(unix)]
pub(super) struct InterruptibleStdout {
    pub(super) fd: OwnedFd,
}

#[cfg(unix)]
impl InterruptibleStdout {
    pub(super) fn open() -> io::Result<Self> {
        // `dup` would share file-status flags with stdout, so setting
        // O_NONBLOCK on the duplicate would also make ratatui's stdout
        // writes nonblocking. Opening the controlling terminal creates an
        // independent open-file description for the same terminal.
        let raw = unsafe {
            libc::open(c"/dev/tty".as_ptr(), libc::O_WRONLY | libc::O_NONBLOCK | libc::O_CLOEXEC)
        };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        Ok(Self { fd })
    }

    pub(super) fn abort_partial_control_string(&mut self) -> io::Result<()> {
        let deadline = Instant::now() + CONTROL_STRING_ABORT_TIMEOUT;
        loop {
            if Instant::now() >= deadline {
                // The terminal output queue is shared with Ratatui and other
                // descriptors. A graphics timeout may abandon this operation,
                // but it must never flush their bytes.
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "terminal stayed blocked while canceling a partial control string",
                ));
            }
            let written = unsafe {
                libc::write(self.fd.as_raw_fd(), (&CONTROL_STRING_CANCEL as *const u8).cast(), 1)
            };
            if written == 1 {
                return Ok(());
            }
            if written == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "terminal accepted zero cancellation bytes",
                ));
            }
            let error = io::Error::last_os_error();
            match error.raw_os_error() {
                Some(libc::EINTR) => continue,
                Some(libc::EAGAIN) => {
                    let mut poll_fd =
                        libc::pollfd { fd: self.fd.as_raw_fd(), events: libc::POLLOUT, revents: 0 };
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    let poll_ms = i32::try_from(
                        remaining
                            .min(Duration::from_millis(OUTPUT_POLL_INTERVAL_MS as u64))
                            .as_millis(),
                    )
                    .unwrap_or(OUTPUT_POLL_INTERVAL_MS);
                    let ready = unsafe { libc::poll(&mut poll_fd, 1, poll_ms) };
                    if ready < 0 && io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
                        return Err(io::Error::last_os_error());
                    }
                }
                _ => return Err(error),
            }
        }
    }
}

#[cfg(unix)]
impl GraphicsOutput for InterruptibleStdout {
    fn write_segment(
        &mut self,
        bytes: &[u8],
        permit: &WritePermit<'_>,
        emitted: &mut usize,
    ) -> io::Result<bool> {
        let mut offset = 0usize;
        *emitted = 0;
        let deadline = Instant::now() + GRAPHICS_SEGMENT_WRITE_TIMEOUT;
        while let Some(remaining_bytes) = bytes.get(offset..) {
            if remaining_bytes.is_empty() {
                break;
            }
            if permit.should_abort() {
                if offset != 0 {
                    self.abort_partial_control_string()?;
                }
                return Ok(false);
            }
            if Instant::now() >= deadline {
                if offset != 0 {
                    self.abort_partial_control_string()?;
                }
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "terminal stayed blocked while writing a graphics segment",
                ));
            }
            let written = unsafe {
                libc::write(
                    self.fd.as_raw_fd(),
                    remaining_bytes.as_ptr().cast(),
                    remaining_bytes.len(),
                )
            };
            if written > 0 {
                offset = offset.saturating_add(usize::try_from(written).unwrap_or(0));
                *emitted = offset;
                continue;
            }
            if written == 0 {
                if offset != 0 {
                    let _ = self.abort_partial_control_string();
                }
                return Err(io::Error::new(io::ErrorKind::WriteZero, "stdout accepted zero bytes"));
            }
            let error = io::Error::last_os_error();
            match error.raw_os_error() {
                Some(libc::EINTR) => continue,
                Some(libc::EAGAIN) => {
                    #[cfg(test)]
                    permit.control.report_write_attempt();
                    let mut poll_fd =
                        libc::pollfd { fd: self.fd.as_raw_fd(), events: libc::POLLOUT, revents: 0 };
                    let ready = unsafe { libc::poll(&mut poll_fd, 1, OUTPUT_POLL_INTERVAL_MS) };
                    if ready < 0 && io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
                        return Err(io::Error::last_os_error());
                    }
                }
                _ => {
                    if offset != 0 {
                        let _ = self.abort_partial_control_string();
                    }
                    return Err(error);
                }
            }
        }
        Ok(true)
    }

    fn write_recovery(&mut self, bytes: &[u8]) -> io::Result<()> {
        let mut offset = 0usize;
        let deadline = Instant::now() + CONTROL_STRING_ABORT_TIMEOUT;
        while let Some(remaining_bytes) = bytes.get(offset..) {
            if remaining_bytes.is_empty() {
                break;
            }
            if Instant::now() >= deadline {
                if offset != 0 {
                    self.abort_partial_control_string()?;
                }
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "terminal stayed blocked while recovering a graphics command",
                ));
            }
            let written = unsafe {
                libc::write(
                    self.fd.as_raw_fd(),
                    remaining_bytes.as_ptr().cast(),
                    remaining_bytes.len(),
                )
            };
            if written > 0 {
                offset = offset.saturating_add(usize::try_from(written).unwrap_or(0));
                continue;
            }
            if written == 0 {
                if offset != 0 {
                    let _ = self.abort_partial_control_string();
                }
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "terminal accepted zero recovery bytes",
                ));
            }
            let error = io::Error::last_os_error();
            match error.raw_os_error() {
                Some(libc::EINTR) => continue,
                Some(libc::EAGAIN) => {
                    let mut poll_fd =
                        libc::pollfd { fd: self.fd.as_raw_fd(), events: libc::POLLOUT, revents: 0 };
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    let poll_ms = i32::try_from(
                        remaining
                            .min(Duration::from_millis(OUTPUT_POLL_INTERVAL_MS as u64))
                            .as_millis(),
                    )
                    .unwrap_or(OUTPUT_POLL_INTERVAL_MS);
                    let ready = unsafe { libc::poll(&mut poll_fd, 1, poll_ms) };
                    if ready < 0 && io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
                        if offset != 0 {
                            let _ = self.abort_partial_control_string();
                        }
                        return Err(io::Error::last_os_error());
                    }
                }
                _ => {
                    if offset != 0 {
                        let _ = self.abort_partial_control_string();
                    }
                    return Err(error);
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
pub(super) struct TestOutput<W>(pub(super) W);

#[cfg(test)]
impl<W> GraphicsOutput for TestOutput<W>
where
    W: Write + Send + 'static,
{
    fn write_segment(
        &mut self,
        bytes: &[u8],
        permit: &WritePermit<'_>,
        emitted: &mut usize,
    ) -> io::Result<bool> {
        *emitted = 0;
        if permit.should_abort() {
            return Ok(false);
        }
        self.0.write_all(bytes)?;
        self.0.flush()?;
        *emitted = bytes.len();
        Ok(true)
    }

    fn write_recovery(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.0.write_all(bytes)?;
        self.0.flush()
    }
}

/// 8-byte SWAR scan for `0x1b` (ESC). Base64 payloads never contain `0x1b`, so
/// this scans multi-megabyte Kitty uploads at 8 bytes per loop iteration.
#[inline]
fn find_esc_byte(haystack: &[u8]) -> Option<usize> {
    const ESC_MASK: u64 = 0x1b1b_1b1b_1b1b_1b1b;
    const LO_BITS: u64 = 0x0101_0101_0101_0101;
    const HI_BITS: u64 = 0x8080_8080_8080_8080;

    let mut offset = 0usize;
    let (chunks, remainder) = haystack.as_chunks::<8>();
    for &arr in chunks {
        let word = u64::from_le_bytes(arr);
        let diff = word ^ ESC_MASK;
        let has_zero = diff.wrapping_sub(LO_BITS) & !diff & HI_BITS;
        if has_zero != 0 {
            return Some(offset.saturating_add((has_zero.trailing_zeros() / 8) as usize));
        }
        offset = offset.saturating_add(8);
    }
    remainder.iter().position(|&b| b == b'\x1b').map(|i| offset.saturating_add(i))
}

/// Find `b"\x1b\\"` (ST) using SWAR ESC scanning.
#[inline]
fn find_esc_st(haystack: &[u8]) -> Option<usize> {
    let mut pos = 0usize;
    while let Some(rest) = haystack.get(pos..) {
        let rel = find_esc_byte(rest)?;
        let abs = pos.saturating_add(rel);
        if haystack.get(abs.saturating_add(1)) == Some(&b'\\') {
            return Some(abs);
        }
        pos = abs.saturating_add(1);
    }
    None
}

/// Find `b"\x1b_G"` (Kitty APC start) using SWAR ESC scanning.
#[inline]
fn find_esc_apc_g(haystack: &[u8]) -> Option<usize> {
    let mut pos = 0usize;
    while let Some(rest) = haystack.get(pos..) {
        let rel = find_esc_byte(rest)?;
        let abs = pos.saturating_add(rel);
        if haystack.get(abs.saturating_add(1)..abs.saturating_add(3)) == Some(b"_G") {
            return Some(abs);
        }
        pos = abs.saturating_add(1);
    }
    None
}

pub(super) fn multipart_state_after_complete_commands(bytes: &[u8], mut active: bool) -> bool {
    let mut offset = 0usize;
    while let Some(rest) = bytes.get(offset..) {
        let Some(rel_start) = find_esc_apc_g(rest) else {
            break;
        };
        let header_start = offset.saturating_add(rel_start).saturating_add(3);
        let Some(after_header_start) = bytes.get(header_start..) else {
            break;
        };
        let Some(rel_end) = find_esc_st(after_header_start) else {
            break;
        };
        let end = header_start.saturating_add(rel_end);
        if let Some(body) = bytes.get(header_start..end)
            && let Some(header_end) = body.iter().position(|&byte| byte == b';')
            && let Some(header) = body.get(..header_end)
        {
            for parameter in header.split(|&byte| byte == b',') {
                match parameter {
                    b"m=1" => active = true,
                    b"m=0" => active = false,
                    _ => {}
                }
            }
        }
        offset = end.saturating_add(2);
    }
    active
}

pub(super) fn next_graphics_write_end(batch: &[u8], start: usize) -> Option<usize> {
    let mut end = start;
    while let Some(rest) = batch.get(end..) {
        if rest.is_empty() {
            break;
        }
        let Some(rel_st) = find_esc_st(rest) else {
            if end > start && find_esc_apc_g(rest).is_none() {
                return Some(batch.len());
            }
            return (end > start).then_some(end);
        };
        let terminator = end.saturating_add(rel_st).saturating_add(2);
        if end > start && terminator.saturating_sub(start) > MAX_LOCKED_GRAPHICS_WRITE_BYTES {
            break;
        }
        end = terminator;
        if end.saturating_sub(start) >= MAX_LOCKED_GRAPHICS_WRITE_BYTES {
            break;
        }
    }
    (end > start).then_some(end)
}
