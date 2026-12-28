//! Writes to a macOS PTY master that never cut an escape sequence right after its ESC (#22265).
//!
//! A macOS PTY holds at most [`CAPACITY`] bytes of input for the program. A write that does not fit
//! is taken byte by byte until the queue is full, and the rest blocks until the program reads. If
//! the queue fills right after an ESC, the program's next read ends in a lone ESC: crossterm (Codex
//! and most Rust TUIs) reads a short read ending in ESC as the Esc key and types the rest of the
//! sequence (`[<65;30;7M`, a wheel report) as text. Under a burst of mouse reports that happens
//! about once per thirteen fills.
//!
//! So a write that does not fit the room left (`FIONREAD` on the master counts the queued input on
//! macOS) writes only what fits, cut before an ESC, and waits for room for a sequence it cannot
//! start whole. Input without any ESC byte (ordinary keystrokes and plain text) can never end
//! right after an ESC and writes directly without `FIONREAD`.

use std::fs::File;
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::time::{Duration, Instant};

/// The input a macOS PTY queues for its program (`TTYHOG` less two).
pub(crate) const CAPACITY: usize = 1022;
/// The longest an escape sequence waits for room to go in whole. Past it the write fills the room
/// it has, cut mid-sequence if it must, but still never right after an ESC: a program busy past
/// this wait (a loaded Mac, a long render) is when the queue is full, so falling back to a plain
/// write here put the lone ESC of #22265 back.
const ROOM_WAIT: Duration = Duration::from_millis(250);
/// The longest a write waits for even one byte of room that does not end after an ESC, then
/// writes the plain way, which blocks in the kernel until the program reads. Only a master whose
/// queue count never frees reaches it.
const STUCK_WAIT: Duration = Duration::from_secs(5);
/// How often a waiting write checks for room. A bounded delay, only while the program reads
/// nothing and the next sequence cannot start whole.
const ROOM_POLL: Duration = Duration::from_millis(1);

const ESC: u8 = 0x1b;

/// One `Write::write` on the master: returns how many bytes of `buffer` went to the queue.
pub(crate) fn write(file: &mut File, buffer: &[u8]) -> io::Result<usize> {
    if buffer.is_empty() {
        return Ok(0);
    }
    // Fast path: plain keystrokes and text containing no ESC byte can never
    // leave the PTY input queue ending in a lone ESC, so skip `ioctl(FIONREAD)`.
    if !buffer.contains(&ESC) {
        return file.write(buffer);
    }
    let Some(pending) = queued(file) else { return file.write(buffer) };
    let mut room = CAPACITY.saturating_sub(pending);
    if buffer.len() <= room {
        return file.write(buffer);
    }
    let started = Instant::now();
    loop {
        let waited = started.elapsed();
        let plan = if waited < ROOM_WAIT { cut(buffer, room) } else { fill(buffer, room) };
        match plan {
            Cut::Write(length) => {
                let slice = buffer.get(..length).unwrap_or(buffer);
                return file.write(slice);
            }
            Cut::Wait if waited >= STUCK_WAIT => return file.write(buffer),
            Cut::Wait => {
                std::thread::sleep(ROOM_POLL);
                let Some(pending) = queued(file) else { return file.write(buffer) };
                room = CAPACITY.saturating_sub(pending);
                if buffer.len() <= room {
                    return file.write(buffer);
                }
            }
        }
    }
}

/// Input the program has not read yet, or `None` when the master cannot say.
fn queued(file: &File) -> Option<usize> {
    let mut count: libc::c_int = 0;
    let status = unsafe { libc::ioctl(file.as_raw_fd(), libc::FIONREAD, &mut count) };
    (status == 0 && count >= 0).then(|| usize::try_from(count).unwrap_or(0))
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Cut {
    /// Write this many bytes now: they fit and do not end right after an ESC.
    Write(usize),
    /// Write nothing yet: the next escape sequence does not fit whole.
    Wait,
}

/// How much of `buffer` (longer than `room`) to write into `room` free bytes: up to the last ESC
/// that starts within the room, so whole sequences go in; else, for text with no ESC to cut at
/// (a long paste), all the room, never ending right after an ESC. A buffer that starts with an
/// escape sequence longer than the room waits, unless the sequence cannot fit even an empty queue.
pub(crate) fn cut(buffer: &[u8], room: usize) -> Cut {
    debug_assert!(buffer.len() > room);
    if let Some(window) = buffer.get(1..=room)
        && let Some(start) = window.iter().rposition(|&byte| byte == ESC)
    {
        return Cut::Write(start.saturating_add(1));
    }
    if buffer.first() == Some(&ESC) {
        let sequence = buffer
            .get(1..)
            .and_then(|rest| rest.iter().position(|&byte| byte == ESC))
            .map_or(buffer.len(), |end| end.saturating_add(1));
        if sequence <= CAPACITY || room == 0 {
            return Cut::Wait;
        }
    }
    fill(buffer, room)
}

/// All of `room` (shorter than `buffer`), never ending right after an ESC: for text with no ESC
/// to cut at, and for a sequence that waited [`ROOM_WAIT`] without room to go in whole.
pub(crate) fn fill(buffer: &[u8], room: usize) -> Cut {
    debug_assert!(buffer.len() > room);
    let Some(last) = room.checked_sub(1) else {
        return Cut::Wait;
    };
    if buffer.get(last) == Some(&ESC) {
        if last > 0 { Cut::Write(last) } else { Cut::Wait }
    } else {
        Cut::Write(room)
    }
}

#[cfg(test)]
#[path = "input_queue_tests.rs"]
mod tests;
