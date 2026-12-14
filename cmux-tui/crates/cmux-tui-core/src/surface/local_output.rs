//! One parser path for local output, including bytes drained by a resize.
//!
//! Lock order: geometry -> local_output -> term -> runtime -> taps/leaves.
//! Event publication happens on the reader after releasing local_output.

use super::*;
use std::io;
#[cfg(unix)]
use std::io::Write;
#[cfg(unix)]
use std::os::fd::{AsRawFd, OwnedFd};
#[cfg(unix)]
use std::os::unix::net::UnixStream;

/// The most one local read parses at once.
const LOCAL_READ_BYTES: usize = 64 * 1024;

pub(super) struct LocalOutput {
    #[cfg(unix)]
    pub(super) descriptor: Option<OwnedFd>,
    #[cfg(unix)]
    pub(super) wake: Option<UnixStream>,
    pub(super) title_changed: Arc<AtomicBool>,
    pub(super) pending_responses: Arc<Mutex<Vec<u8>>>,
    pub(super) pending_bells: PendingBells,
    #[cfg(unix)]
    pub(super) parsed_sink: Option<Arc<crate::holder_runtime::HolderSink>>,
    shell_marks: crate::prompt_mode_reset::ShellMarks,
    kitty_media: cmux_kitty_media::KittyMediaRewriter,
    kitty_scratch: Vec<u8>,
    pending: Vec<ParsedOutput>,
}

pub(super) struct ParsedOutput {
    generation: u64,
    title_update: Option<String>,
    terminal_notifications: Vec<crate::terminal_metadata::TerminalNotification>,
    finished_commands: Vec<crate::shell_history::FinishedCommand>,
}

pub(super) struct OutputPublisher {
    pending_responses: Arc<Mutex<Vec<u8>>>,
    pending_bells: PendingBells,
}

impl LocalOutput {
    pub(super) fn new(
        title_changed: Arc<AtomicBool>,
        pending_responses: Arc<Mutex<Vec<u8>>>,
        pending_bells: PendingBells,
        #[cfg(unix)] descriptor: Option<OwnedFd>,
        #[cfg(unix)] wake: Option<UnixStream>,
        #[cfg(unix)] parsed_sink: Option<Arc<crate::holder_runtime::HolderSink>>,
    ) -> Self {
        Self {
            title_changed,
            pending_responses,
            pending_bells,
            #[cfg(unix)]
            descriptor,
            #[cfg(unix)]
            wake,
            #[cfg(unix)]
            parsed_sink,
            shell_marks: Default::default(),
            kitty_media: cmux_kitty_media::KittyMediaRewriter::new(),
            kitty_scratch: Vec::new(),
            pending: Vec::new(),
        }
    }

    /// Reserve journal capture before reading and retain parser state across
    /// chunks, whether the reader or a geometry transaction supplies them.
    pub(super) fn read(
        &mut self,
        pty: &PtySurface,
        read: impl FnOnce(&mut [u8]) -> io::Result<usize>,
    ) -> io::Result<usize> {
        // On the heap for this read only, never on the reader's stack: a
        // 64 KiB stack array stays resident in every reader thread once
        // zeroed, so 1,000 idle terminals kept 64 MB of it (CMUX-571).
        let mut buf = vec![0u8; LOCAL_READ_BYTES];
        let n = read(&mut buf)?;
        let read = buf.get(..n).unwrap_or(&buf);
        if read.is_empty() {
            return Ok(0);
        }
        #[cfg(unix)]
        let replay_len =
            self.parsed_sink.as_ref().map_or(0, |sink| sink.in_flight_replay()).min(read.len());
        #[cfg(not(unix))]
        let replay_len = 0;
        if replay_len == 0 {
            self.parse_slice(pty, read, false, true);
        } else if replay_len == read.len() {
            self.parse_slice(pty, read, true, true);
        } else {
            // This read straddles the replay-to-live boundary (e.g., a reopen
            // seed or holder ring tail followed by fresh live output). Parse
            // the historical prefix first with replies suppressed, then the
            // live suffix normally.
            self.parse_slice(pty, &read[..replay_len], true, false);
            self.parse_slice(pty, &read[replay_len..], false, true);
        }
        Ok(n)
    }

    fn parse_slice(&mut self, pty: &PtySurface, slice: &[u8], is_replay: bool, confirm_sink: bool) {
        let mux = &pty.mux;
        let journal_target = pty.journal_target();
        let mut journal_update =
            journal_target.as_ref().and_then(|_| pty.begin_terminal_journal_update());
        if journal_target.is_some() && journal_update.is_none() {
            return;
        }
        let output = self.kitty_media.rewrite_borrowed(slice, &mut self.kitty_scratch);
        if output.is_empty() {
            return;
        }
        let mut title_update = None;
        let terminal_notifications;
        let finished_commands;
        let generation = {
            let mut term = pty.term.lock().unwrap();
            if let Some(update) = journal_update.as_mut()
                && !update.activate()
            {
                return;
            }
            let journal_enabled = journal_update.is_some();
            let before = terminal_scroll_position(&term);
            let color_revision = term.color_revision();
            let color_reapply_revision = term.color_reapply_revision();
            let cursor_activity =
                term.cursor_activity().expect("valid local terminals expose cursor activity");
            // One walk of the chunk reads its metadata and rewrites its titles.
            #[cfg(unix)]
            if let Some(handed) =
                self.parsed_sink.as_ref().and_then(|sink| sink.take_handed_shell_state())
            {
                // Before this chunk: a mark in it is the shell's own, newer state.
                pty.terminal_metadata
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .restore_handed_shell_state(handed);
            }
            let (rewritten, notifications) =
                pty.observe_terminal_output_rewriting_titles(self.shell_marks.titles_mut(), output);
            terminal_notifications = if is_replay { Vec::new() } else { notifications };
            let responses_before = is_replay.then(|| {
                self.pending_responses
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .len()
            });
            let bells_before = is_replay.then(|| self.pending_bells.count());
            let normalized = crate::prompt_mode_reset::write_rewritten_output(
                &mut term,
                rewritten,
                &mut self.shell_marks,
            );
            // Historical replay (a reopen seed, a holder prologue, or ring
            // output produced before reattach) must not inject stale query
            // replies (e.g. DA1 `\x1b[?62;22c`) or bells into the live PTY.
            if let Some(before) = responses_before {
                self.pending_responses
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .truncate(before);
            }
            if let Some(before) = bells_before {
                self.pending_bells.restore(before);
            }
            #[cfg(unix)]
            if confirm_sink && let Some(sink) = self.parsed_sink.as_ref() {
                sink.confirm_parsed();
            }
            finished_commands = pty.observe_shell_marks(&mut term, || {
                mux.upgrade()
                    .map_or(crate::shell_history::Recording::Off, |mux| mux.shell_recording())
            });
            let cursor_changed =
                term.cursor_activity().expect("valid local terminals expose cursor activity")
                    != cursor_activity;
            pty.mouse_encoders.lock().unwrap().sync_from_terminal(&term);
            let after = terminal_scroll_position(&term);
            let has_attach_taps = pty.broadcast_attach_output(normalized.as_ref());
            if has_attach_taps && (term.color_revision() != color_revision || cursor_changed) {
                pty.attach_colors_pending.store(true, Ordering::Release);
                if term.color_reapply_revision() != color_reapply_revision || cursor_changed {
                    pty.attach_colors_force_pending.store(true, Ordering::Release);
                }
            }
            if self.title_changed.swap(false, Ordering::Relaxed) {
                // A program that rewrites the same title (a prompt redraw)
                // or only steps its spinner announces nothing (D2).
                let title = crate::terminal_title::read(&term);
                if let Some(title) =
                    crate::terminal_title::store(&mut pty.title.lock().unwrap(), title)
                {
                    title_update = Some(title);
                }
            }
            pty.record_terminal_directory(&term);
            if before != after {
                broadcast_render_scroll_locked(pty, after);
            }
            // Keep the terminal lock scoped to parser and observer work. A
            // borrowed normalized frame still points into `buf` or Kitty
            // scratch, so journal allocation can happen after releasing term.
            let journal_output =
                journal_enabled.then(|| (normalized, crate::output_store::HistoryRows::of(&term)));
            let generation = pty.render_generation.fetch_add(1, Ordering::AcqRel) + 1;
            // Advance the output watermark before releasing
            // the parser lock. Screen snapshots take the same
            // lock, so they cannot observe this frame with the
            // previous revision.
            pty.stream_progress.notify();
            (generation, journal_output)
        };
        let (generation, journal_output) = generation;
        if let (Some(journal_target), Some((journal_output, history))) =
            (journal_target, journal_output)
        {
            pty.record_output(journal_target, journal_output.as_ref(), history);
        }
        drop(journal_update);
        self.pending.push(ParsedOutput {
            generation,
            title_update,
            terminal_notifications,
            finished_commands,
        });
    }

    /// Drain a snapshot of bytes queued on the direct PTY while the geometry
    /// transaction owns this parser. No other reader can consume them between
    /// the readiness probe and read. A wake publishes the collected events
    /// even when draining makes the PTY no longer readable.
    #[cfg(unix)]
    pub(super) fn drain(&mut self, pty: &PtySurface) -> io::Result<()> {
        let Some(fd) = self.descriptor.as_ref().map(AsRawFd::as_raw_fd) else { return Ok(()) };
        let result = (|| {
            // A finite snapshot keeps a continuously writing child from
            // starving geometry changes. Later output belongs after resize.
            let mut remaining = queued_bytes(fd)?;
            #[cfg(test)]
            pty.run_geometry_test_hook(PtyGeometryTestStep::LocalDrainSnapshot);
            while remaining > 0 && readable(fd, 0)? {
                let count = self.read(pty, |buffer| {
                    // SAFETY: descriptor owns fd, and the initialized buffer
                    // is writable for its full length. local_output serializes reads.
                    let count = unsafe {
                        libc::read(fd, buffer.as_mut_ptr().cast(), buffer.len().min(remaining))
                    };
                    if count >= 0 {
                        return Ok(count as usize);
                    }
                    let error = io::Error::last_os_error();
                    if error.raw_os_error() == Some(libc::EIO) { Ok(0) } else { Err(error) }
                });
                match count {
                    Ok(0) => break,
                    Ok(count) => remaining -= count,
                    Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                    Err(error) => return Err(error),
                }
            }
            Ok(())
        })();
        if !self.pending.is_empty()
            && let Some(wake) = self.wake.as_mut()
        {
            // Nonblocking: an already queued wake also guarantees publication.
            let _ = wake.write(&[1]);
        }
        result
    }

    /// Wake the reader to request a frame after a resize under this parser.
    /// The resize already recorded the scroll transition under the terminal
    /// lock; the next publisher flushes it independently of queued metadata.
    #[cfg(unix)]
    pub(super) fn queue_scroll_changed(&mut self, generation: u64) {
        self.pending.push(ParsedOutput {
            generation,
            title_update: None,
            terminal_notifications: Vec::new(),
            finished_commands: Vec::new(),
        });
        if let Some(wake) = self.wake.as_mut() {
            // Nonblocking: an already queued wake also guarantees publication.
            let _ = wake.write(&[1]);
        }
    }

    pub(super) fn take_pending(&mut self) -> Vec<ParsedOutput> {
        std::mem::take(&mut self.pending)
    }

    #[cfg(unix)]
    pub(super) fn finish(&mut self) {
        self.descriptor.take();
        self.wake.take();
        self.kitty_media = cmux_kitty_media::KittyMediaRewriter::new();
        self.kitty_scratch = Vec::new();
        self.shell_marks = Default::default();
    }

    pub(super) fn publisher(&self) -> OutputPublisher {
        OutputPublisher {
            pending_responses: self.pending_responses.clone(),
            pending_bells: self.pending_bells.clone(),
        }
    }
}

impl OutputPublisher {
    pub(super) fn publish(&self, surface: &Arc<Surface>, events: Vec<ParsedOutput>) {
        let Some(pty) = surface.as_pty() else { return };
        let mux = &pty.mux;
        for ParsedOutput { generation, title_update, terminal_notifications, finished_commands } in
            events
        {
            surface.apply_program_resume_reports();
            // Durable publications commit on the mux's terminal publisher: the
            // next output must not wait for the registry (#35413).
            surface.queue_pending_publications();
            pty.stream_progress.notify();
            pty.request_frame_from_reader(generation);
            // Mux events take `Mux::state`; publish them only after
            // the terminal lock is released (see PtyTerminalRuntime).
            self.pending_bells.publish(mux, surface.id);
            if let Some(title) = title_update
                && let Some(mux) = mux.upgrade()
            {
                mux.emit_terminal_title(surface.id, title.into());
            }
            if !terminal_notifications.is_empty()
                && let Some(mux) = mux.upgrade()
            {
                mux.queue_terminal_notifications(surface.id, terminal_notifications);
            }
            if !finished_commands.is_empty()
                && let Some(mux) = mux.upgrade()
                && let Some(terminal) = surface.terminal_public_id()
            {
                mux.append_shell_commands(terminal.clone(), finished_commands);
            }
            let responses = std::mem::take(
                &mut *self
                    .pending_responses
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            );
            if !responses.is_empty() {
                let _ = surface.write_bytes(&responses);
            }
        }
    }
}

#[cfg(all(unix, not(target_os = "macos")))]
fn queued_bytes(fd: std::os::fd::RawFd) -> io::Result<usize> {
    let mut count: libc::c_int = 0;
    // SAFETY: count is a writable integer and the parser owns fd across ioctl.
    if unsafe { libc::ioctl(fd, libc::FIONREAD, &mut count) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(usize::try_from(count).unwrap_or(0))
}

#[cfg(target_os = "macos")]
fn queued_bytes(fd: std::os::fd::RawFd) -> io::Result<usize> {
    use std::os::fd::FromRawFd;
    // Darwin's master FIONREAD reports input queued for the child. The read
    // filter instead reports output available to the master in event.data.
    // SAFETY: kqueue takes no arguments and returns a fresh descriptor.
    let queue = unsafe { libc::kqueue() };
    if queue < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: successful kqueue returned a descriptor owned by this function.
    let queue = unsafe { OwnedFd::from_raw_fd(queue) };
    let change = libc::kevent {
        ident: fd as usize,
        filter: libc::EVFILT_READ,
        flags: libc::EV_ADD | libc::EV_ONESHOT,
        fflags: 0,
        data: 0,
        udata: std::ptr::null_mut(),
    };
    let mut event = change;
    let timeout = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    loop {
        // SAFETY: both descriptors and all event/timeout pointers are valid
        // across this nonblocking call; the parser serializes PTY reads.
        let ready = unsafe { libc::kevent(queue.as_raw_fd(), &change, 1, &mut event, 1, &timeout) };
        if ready >= 0 {
            if ready > 0 && event.flags & libc::EV_ERROR != 0 {
                return Err(io::Error::from_raw_os_error(event.data as i32));
            }
            return Ok(if ready == 0 { 0 } else { usize::try_from(event.data).unwrap_or(0) });
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

#[cfg(unix)]
/// Reads the bytes the PTY `fd` already holds into `buf` after its first
/// `count`, until `buf` is full or a read would wait. An end of stream or a
/// read error stops it; the next read of the reader loop sees it again.
// perf-hot: 1us local-pty-output (every PTY read)
pub(super) fn fill_waiting(
    fd: std::os::fd::RawFd,
    buf: &mut [u8],
    count: &mut usize,
    mut read: impl FnMut(&mut [u8]) -> io::Result<usize>,
) {
    while *count < buf.len() && readable(fd, 0).unwrap_or(false) {
        let Some(rest) = buf.get_mut(*count..) else { return };
        match read(rest) {
            Ok(0) => return,
            Ok(more) => *count += more,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(_) => return,
        }
    }
}

#[cfg(unix)]
pub(super) fn readable(fd: std::os::fd::RawFd, timeout: i32) -> io::Result<bool> {
    let mut descriptor = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
    loop {
        // SAFETY: descriptor is initialized; the caller owns fd across poll.
        let ready = unsafe { libc::poll(&mut descriptor, 1, timeout) };
        if ready >= 0 {
            if descriptor.revents & libc::POLLNVAL != 0 {
                return Err(io::Error::new(io::ErrorKind::BrokenPipe, "local PTY closed"));
            }
            return Ok(ready > 0);
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}
