//! The single stdin reader shared by cloud and pairing host joins.

#[cfg(test)]
use anyhow::Context;
use anyhow::{Result, anyhow};
use std::io::IsTerminal;
#[cfg(test)]
use std::io::Read;
use zeroize::Zeroizing;

pub const MAX_BYTES: u64 = 4096;

/// Read one join value. Cloud tokens require a newline; legacy pairing tickets
/// also accept EOF immediately after the ticket. Neither path prints its input.
/// The installer supplies a complete value, then closes its pipe. A fixed
/// deadline covers the whole read (including slow writers), not each byte.
pub(crate) fn read_stdin_line(allow_empty: bool) -> Result<Option<Zeroizing<String>>> {
    let input = std::io::stdin();
    if input.is_terminal() {
        return if allow_empty { Ok(None) } else { Err(malformed()) };
    }
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        use std::time::{Duration, Instant};
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut bytes = Zeroizing::new(Vec::new());
        let input = input.lock();
        let fd = input.as_raw_fd();
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return if bytes.is_empty() && allow_empty { Ok(None) } else { Err(malformed()) };
            }
            let mut readiness = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
            // SAFETY: readiness points to one live pollfd; the borrowed stdin
            // descriptor remains open until this scope ends.
            let ready = unsafe {
                libc::poll(&mut readiness, 1, left.as_millis().min(i32::MAX as u128) as _)
            };
            if ready < 0 {
                if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(malformed());
            }
            if ready == 0 {
                continue;
            }
            let mut chunk = [0u8; 512];
            // SAFETY: chunk is writable for its entire length and stdin remains locked.
            let count = unsafe { libc::read(fd, chunk.as_mut_ptr().cast(), chunk.len()) };
            if count < 0 {
                if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(malformed());
            }
            if count == 0 {
                break;
            }
            bytes.extend_from_slice(chunk.get(..count as usize).unwrap_or_default());
            if bytes.len() as u64 > MAX_BYTES {
                return Err(malformed());
            }
        }
        if bytes.is_empty() && allow_empty {
            return Ok(None);
        }
        parse_line(&bytes).map(Some).map_err(|_| malformed())
    }
    // No poll(2) on a Windows pipe: a reader thread reads to EOF and the caller waits for it
    // within the same two seconds. A writer that never closes leaves the thread blocked in its
    // read; the command fails and exits, which ends it. Before this the branch refused every
    // value, so `acpmux host join` on Windows always failed (run 46287435480).
    #[cfg(not(unix))]
    {
        use std::io::Read;
        use std::sync::mpsc::RecvTimeoutError;
        use std::time::{Duration, Instant};
        let deadline = Instant::now() + Duration::from_secs(2);
        // Each chunk read, then None at EOF; an Err on a failed read.
        let (sent, got) =
            std::sync::mpsc::sync_channel::<std::io::Result<Option<Zeroizing<Vec<u8>>>>>(8);
        std::thread::Builder::new()
            .name("join-stdin".into())
            .spawn(move || {
                let mut input = std::io::stdin().lock();
                loop {
                    let mut chunk = Zeroizing::new(vec![0u8; 512]);
                    let read = match input.read(&mut chunk) {
                        Ok(0) => Ok(None),
                        Ok(count) => {
                            chunk.truncate(count);
                            Ok(Some(chunk))
                        }
                        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(e) => Err(e),
                    };
                    let last = !matches!(read, Ok(Some(_)));
                    if sent.send(read).is_err() || last {
                        return;
                    }
                }
            })
            .map_err(|_| malformed())?;
        let mut bytes = Zeroizing::new(Vec::new());
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match got.recv_timeout(left) {
                Ok(Ok(Some(chunk))) => {
                    bytes.extend_from_slice(&chunk);
                    if bytes.len() as u64 > MAX_BYTES {
                        return Err(malformed());
                    }
                }
                Ok(Ok(None)) => break,
                Ok(Err(_)) | Err(RecvTimeoutError::Disconnected) => return Err(malformed()),
                Err(RecvTimeoutError::Timeout) => {
                    return if bytes.is_empty() && allow_empty {
                        Ok(None)
                    } else {
                        Err(malformed())
                    };
                }
            }
        }
        if bytes.is_empty() && allow_empty {
            return Ok(None);
        }
        parse_line(&bytes).map(Some).map_err(|_| malformed())
    }
}

fn malformed() -> anyhow::Error {
    crate::cli::errors::AppError::new(
        crate::cli::errors::Code::Usage,
        "join.malformed",
        "stdin must contain one join value within two seconds",
    )
    .with_exit(2)
    .into()
}

#[cfg(test)]
pub(crate) fn read_line(input: impl Read) -> Result<Zeroizing<String>> {
    let mut bytes = Zeroizing::new(Vec::new());
    input.take(MAX_BYTES + 1).read_to_end(&mut bytes).context("read join value from stdin")?;
    parse_line(&bytes)
}

fn parse_line(bytes: &[u8]) -> Result<Zeroizing<String>> {
    if bytes.len() as u64 > MAX_BYTES {
        return Err(anyhow!("stdin holds more than a join value"));
    }
    let text = std::str::from_utf8(bytes).map_err(|_| anyhow!("join value is not text"))?;
    if text.trim_start().starts_with("cmj_") && !text.ends_with('\n') {
        return Err(anyhow!("join value must be newline terminated"));
    }
    let had_newline = text.ends_with('\n');
    let line = match text.strip_suffix('\n') {
        Some(line) => line.strip_suffix('\r').unwrap_or(line),
        None => text,
    };
    if !had_newline && line.ends_with('\r') {
        return Err(anyhow!("stdin must hold one join value line"));
    }
    if line.contains(['\n', '\r']) {
        return Err(anyhow!("stdin must hold one join value line and nothing else"));
    }
    let value = line.trim();
    if value.is_empty() {
        return Err(anyhow!("join value is empty"));
    }
    Ok(Zeroizing::new(value.to_owned()))
}

/// Reject cloud credentials in argv before status, idempotence or any stdin read.
pub(crate) fn validate_arguments(
    ticket: Option<&str>,
    hub: bool,
    replace: bool,
    status: bool,
) -> Result<()> {
    if let Some(ticket) = ticket {
        let message = if ticket.starts_with("cmj_") {
            Some("join token must be provided on stdin")
        } else if hub || replace || status {
            Some("a positional pairing ticket cannot use cloud join flags")
        } else {
            None
        };
        if let Some(message) = message {
            return Err(crate::cli::errors::AppError::new(
                crate::cli::errors::Code::Usage,
                "join.malformed",
                message,
            )
            .with_exit(2)
            .into());
        }
    }
    Ok(())
}

/// Refuses a join whose acpmux home is a symlink, before any token is redeemed. The store's
/// private directory opens with O_NOFOLLOW, so a join there fails only after the lock with
/// no cause; this names the real directory to use instead (`~/.acpmux` linked to a supervised
/// daemon's home, whose daemon runs with `ACPMUX_HOME` set to the target).
pub(crate) fn refuse_symlinked_home() -> Result<()> {
    refuse_symlinked_home_at(&crate::config::home())
}

fn refuse_symlinked_home_at(home: &std::path::Path) -> Result<()> {
    let is_link = std::fs::symlink_metadata(home).is_ok_and(|meta| meta.file_type().is_symlink());
    if !is_link {
        return Ok(());
    }
    let message = match std::fs::read_link(home) {
        Ok(target) => {
            let target = match home.parent() {
                Some(parent) if target.is_relative() => parent.join(target),
                _ => target,
            };
            format!(
                "acpmux home {} is a symlink to {}; nothing was redeemed. Rerun with ACPMUX_HOME={} acpmux machine join",
                home.display(),
                target.display(),
                target.display()
            )
        }
        Err(_) => format!(
            "acpmux home {} is a symlink; nothing was redeemed. Rerun with ACPMUX_HOME set to the directory it points to",
            home.display()
        ),
    };
    Err(crate::cli::errors::AppError::new(
        crate::cli::errors::Code::Runtime,
        "join.home_symlink",
        message,
    )
    .with_exit(5)
    .into())
}

#[cfg(test)]
#[path = "join_input_tests.rs"]
mod tests;
