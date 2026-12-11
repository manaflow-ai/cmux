//! The running half of a terminal host: its PTY reader, authoritative
//! parser, child watcher and exit publisher, started on a PTY master and a
//! platform child (`sys::HostChild`). The OS edges are `sys` seams: the
//! PTY poll handle, the drain waker pair (`HostStream::pair`), the accept
//! waker and the PTY readiness wait.

use crate::panic_free::RecoverPoison;
use std::collections::HashMap;
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{channel as mpsc_channel, sync_channel};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;

use cmux_kitty_media::KittyMediaRewriter;
use cmux_pty::MasterPty;
use ghostty_vt::Terminal;

use super::super::sys::{
    self, AcceptWaker, HostChild, HostStream, wait_for_pty_readable_or_forced_drain,
};
#[cfg(unix)]
use super::super::unix::session_cleanup;
use super::super::*;
use super::clipboard_read::{ClipboardReads, SystemClock};
use super::codec::HostLaunch;
use super::exited_drain;
use super::host_parser::{self, ParserSignals, run_guarded_host_parser, run_host_parser};
use super::host_shared::HostShared;
use super::host_state::*;

/// The host's authoritative terminal for `launch`, configured to answer
/// terminal queries as Ghostty does for the TERM its child runs with.
pub(crate) fn new_host_terminal(
    launch: &HostLaunch,
    callbacks: ghostty_vt::Callbacks,
) -> anyhow::Result<Terminal> {
    let mut term = Terminal::new(launch.cols, launch.rows, launch.scrollback, callbacks)?;
    // A TERM libghostty refuses (over 128 bytes) leaves XTGETTCAP "TN"
    // unanswered, as Ghostty does for a name it does not know.
    let _ = term.set_terminfo_name(launch.child_term());
    Ok(term)
}

/// Start the host runtime on `master` and `child`. `seed` is VT replay of
/// an adopted session's screen, applied to the parser before any PTY byte;
/// it is empty for a spawned child. `program_status` is the OSC 7501
/// records its owner kept, likewise in place before any PTY byte.
pub(crate) fn start_host_runtime(
    launch: &HostLaunch,
    bootstrapped: &crate::terminal_host::BootstrappedHost,
    master: Box<dyn MasterPty + Send>,
    mut child: HostChild,
    seed: &[u8],
    program_status: Option<ProgramStatusSnapshot>,
) -> anyhow::Result<Arc<HostShared>> {
    let cell_pixels = (launch.cell_pixels.0.max(1), launch.cell_pixels.1.max(1));
    let pid = child.process_id();
    let killer = child.clone_killer();
    let pty_poll_fd = sys::pty_poll_handle(master.as_ref())?;
    let pty_reader = master.try_clone_reader()?;
    let pty_writer = sys::nonblocking_pty_writer(pty_poll_fd, master.take_writer()?)?;
    let (pty_drain_waker, pty_drain_waiter) = HostStream::pair()?;

    let clipboard = ClipboardReads::new(Arc::new(SystemClock));
    let signals = ParserSignals::new();
    let callbacks = signals.callbacks(&clipboard);
    let mut term = new_host_terminal(launch, callbacks)?;
    term.resize(launch.cols, launch.rows, u32::from(cell_pixels.0), u32::from(cell_pixels.1))?;
    term.set_kitty_graphics_limits(launch.kitty_graphics_limits)?;
    term.replace_default_colors(
        launch.default_colors.fg,
        launch.default_colors.bg,
        launch.default_colors.cursor,
    );
    term.set_default_palette(&launch.default_colors.palette);
    replace_ghostty_cursor_defaults(&mut term, launch.default_colors);
    if !seed.is_empty() {
        // The adopted session's earlier screen, from the owner's mirror. It
        // reaches only this parser: replies to queries it holds are dropped,
        // never written to the running program.
        term.vt_write(seed);
        signals.pending_responses.lock().recover_poison().clear();
        signals.bell.store(false, Ordering::Release);
    }
    if let Some(snapshot) = program_status {
        // `restore` re-applies the record rules and keeps `updated_seq`, so
        // a daemon that later adopts this host shows what the owner showed.
        signals.program_status.lock().recover_poison().restore(snapshot);
    }
    // The seed's OSC 9;4 progress (the owner appends its last value) reaches
    // this host's metadata too, so later snapshots keep it.
    let mut terminal_metadata = crate::terminal_metadata::TerminalMetadata::with_program_status(
        signals.program_status.clone(),
    );
    if !seed.is_empty() {
        terminal_metadata.observe_output(seed);
        let _ = terminal_metadata.take_notifications();
        let _ = terminal_metadata.take_shell_marks();
    }
    let initial_colors = term.color_overrides();
    let (exit_publish_requests, exit_publish_receiver) = mpsc_channel();
    let (parser_commands, parser_command_receiver) = sync_channel(HOST_PARSER_QUEUE_CAPACITY);
    let shared = Arc::new(HostShared {
        terminal_id: bootstrapped.terminal_id,
        incarnation: bootstrapped.incarnation,
        owner_token: bootstrapped.owner_token(),
        capabilities: CapabilityStore::new(64),
        term: Mutex::new(term),
        terminal_metadata: Mutex::new(terminal_metadata),
        default_colors: Mutex::new(launch.default_colors),
        stream_progress: TerminalStreamProgress::default(),
        writer: Mutex::new(pty_writer),
        master: Mutex::new(master),
        paste_pacer: Mutex::default(),
        killer: Mutex::new(killer),
        pid,
        command: launch.command.clone(),
        cwd: launch.cwd.clone(),
        size: Mutex::new((launch.cols, launch.rows)),
        cell_pixels: Mutex::new(cell_pixels),
        viewer_sizes: Mutex::new(ViewerSizes::default()),
        taps: Mutex::new(HashMap::new()),
        broadcast_lock: Mutex::new(()),
        sequence: AtomicU64::new(0),
        smart: SmartStreamState::new(),
        source_order_lock: Mutex::new(()),
        parser_commands,
        parser_budget: ParserBudget::new(MAX_HOST_PARSER_QUEUED_BYTES),
        clipboard,
        parser_progress: (Mutex::new(0), Condvar::new()),
        next_client: AtomicU64::new(1),
        dead: AtomicBool::new(false),
        launch_owner_claimed: AtomicBool::new(false),
        launch_owner_stream_ready: AtomicBool::new(false),
        launch_owner_stream_gate: (Mutex::new(()), Condvar::new()),
        active_client_streams: AtomicUsize::new(0),
        accept_waker: AcceptWaker::new()?,
        child_exit: (Mutex::new(None), Condvar::new()),
        child_waitable: AtomicBool::new(false),
        pty_drained: AtomicBool::new(false),
        exit_published: AtomicBool::new(false),
        exit_record_path: Path::new(&launch.record_path).with_extension("exit"),
        exit_publish_requests,
        exit_publisher: Mutex::new(None),
        force_pty_drain: AtomicBool::new(false),
        pty_drain_waker: Mutex::new(pty_drain_waker),
        termination_started: AtomicBool::new(false),
        child_signal_lock: Mutex::new(()),
        child_reaped: AtomicBool::new(false),
        group_escalation_complete: AtomicBool::new(false),
        group_escalation_failed: AtomicBool::new(false),
        #[cfg(unix)]
        session_cleanup: session_cleanup::SessionCleanup::new(),
        adopted_session: child.adopted_session(),
        #[cfg(test)]
        fail_next_resize_publication: AtomicBool::new(false),
    });
    HostShared::start_exit_publisher(&shared, exit_publish_receiver)?;
    shared.clipboard.bind_timer(&shared);

    let parser_host = shared.clone();
    thread::Builder::new().name("terminal-host-parser".into()).spawn(move || {
        let guarded = parser_host.clone();
        let parse = move || {
            run_host_parser(parser_host, parser_command_receiver, initial_colors, signals);
        };
        run_guarded_host_parser(&guarded, parse, || {
            // crash-allow: the exit is published (or its bound passed); end the host.
            std::process::exit(host_parser::PARSER_FAILURE_EXIT_CODE)
        });
    })?;

    let reader_host = shared.clone();
    thread::Builder::new().name("terminal-host-pty".into()).spawn(move || {
        read_pty_output(&reader_host, pty_reader, pty_poll_fd, pty_drain_waiter);
    })?;
    let child_host = shared.clone();
    thread::Builder::new()
        .name("terminal-host-child".into())
        // Waits on the child, then publishes its exit record: no deep work.
        .stack_size(super::LIGHT_HOST_THREAD_STACK_BYTES)
        .spawn(move || {
            let observed_without_reaping = child.wait_exit_observed();
            if observed_without_reaping {
                child_host.mark_child_waitable();
                let mut drain = exited_drain::ExitedDrain::start();
                loop {
                    let signal = child_host.child_signal_lock.lock().recover_poison();
                    let escalation_complete =
                        child_host.group_escalation_complete.load(Ordering::Acquire);
                    #[cfg(unix)]
                    let escalation_failed =
                        child_host.group_escalation_failed.load(Ordering::Acquire);
                    #[cfg(not(unix))]
                    let escalation_failed = false;
                    let termination_started =
                        child_host.termination_started.load(Ordering::Acquire);
                    let pty_drained = child_host.pty_drained.load(Ordering::Acquire);
                    if escalation_complete
                        || escalation_failed
                        || (!termination_started && pty_drained)
                    {
                        let mut exit = child.wait_and_disarm();
                        #[cfg(unix)]
                        if escalation_failed {
                            exit = TerminalExit::unknown(
                                session_cleanup::SESSION_CLEANUP_FAILED_REASON,
                            );
                        }
                        child_host.child_reaped.store(true, Ordering::Release);
                        drop(signal);
                        *child_host.child_exit.0.lock().recover_poison() = Some(exit);
                        break;
                    }
                    drop(signal);
                    let state = child_host.child_exit.0.lock().recover_poison();
                    drain.wait(&child_host, state);
                }
                child_host.child_exit.1.notify_all();
                child_host.publish_exit_if_drained();
            } else {
                // Native Unix PTYs always expose a PID and support waitid;
                // retain a conservative fallback for alternate backends.
                let exit = child.wait_and_disarm();
                child_host.child_reaped.store(true, Ordering::Release);
                child_host.mark_child_waitable();
                let mut exited = child_host.child_exit.0.lock().recover_poison();
                *exited = Some(exit);
                child_host.child_exit.1.notify_all();
                child_host.publish_exit_if_drained();
            }
        })?;
    Ok(shared)
}

/// The work class of this host's parser and PTY reader threads right now: the focused pane's while the person is
/// typing into it or resizing it (this host process noted that itself), a visible pane's otherwise.
pub(crate) fn host_work_class() -> cmux_interactivity::WorkClass {
    if cmux_interactivity::is_interacting() {
        cmux_interactivity::WorkClass::FocusedPane
    } else {
        cmux_interactivity::WorkClass::VisiblePane
    }
}

/// The PTY reader (thread `terminal-host-pty`): reads the program's output
/// until end of stream or the end of a forced drain, publishes each read,
/// then queues the parser's drain behind the last byte.
pub(crate) fn read_pty_output(
    reader_host: &HostShared,
    mut pty_reader: Box<dyn Read + Send>,
    pty_poll_fd: sys::PtyPollHandle,
    mut pty_drain_waiter: HostStream,
) {
    reader_host.wait_for_launch_owner_stream_ready();
    let mut buffer = [0u8; PTY_READ_BUFFER_BYTES];
    // File-medium Kitty images are read here, next to the program, so
    // every consumer of the stream gets in-band image data.
    let mut kitty_media = KittyMediaRewriter::new();
    let mut kitty_scratch = Vec::new();
    let mut forced_at = None;
    let mut qos = cmux_interactivity::Follower::new();
    while let Ok(true) = wait_for_pty_readable_or_forced_drain(
        pty_poll_fd,
        &mut pty_drain_waiter,
        &reader_host.force_pty_drain,
        &mut forced_at,
    ) {
        // The terminal being typed into or resized (its host noted it, `HostShared::write_input`, the parser's
        // resize) serves its output at user-interactive QoS; otherwise the visible pane's default.
        qos.follow(host_work_class());
        let mut count = match pty_reader.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => count,
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::Interrupted | std::io::ErrorKind::WouldBlock
                ) =>
            {
                continue;
            }
            Err(_) => break,
        };
        // A flood: the bytes already waiting go into the same frame, so a
        // frame is up to the buffer, not one PTY read (1 KiB on macOS). Each
        // frame is a parser hand-off, a daemon frame and a mirror parse.
        let ended = fill_waiting_pty_bytes(&mut *pty_reader, pty_poll_fd, &mut buffer, &mut count);
        cmux_flow_trace::hop_id("host.pty.read", 0, reader_host.terminal_id.as_bytes());
        let read = buffer.get(..count).unwrap_or(&buffer);
        if !publish_pty_output(reader_host, kitty_media.rewrite_borrowed(read, &mut kitty_scratch))
        {
            break;
        }
        if ended {
            break;
        }
    }
    // An unfinished command at end of stream goes out as it came.
    let mut held = Vec::new();
    kitty_media.finish(&mut held);
    let _ = publish_pty_output(reader_host, &held);
    // Drain is ordered after the final source byte. The parser worker,
    // rather than the reader, publishes the drained rendezvous.
    let _source_order = reader_host.source_order_lock.lock().recover_poison();
    let _ = reader_host.parser_commands.send(ParserCommand::Drain);
}

/// Reads the bytes the PTY already holds into `buffer` after its first
/// `count` bytes, until the buffer is full or a read would wait. True when
/// the stream ended (end of file or a read error) after those bytes; the
/// caller publishes them first. A non-blocking PTY (the host's own) is read
/// until a read finds it empty, with no poll per read; a blocking one is
/// polled before each read. A lone key echo finds nothing more, so it goes
/// out at once.
// perf-hot: 1us terminal-host-output (every PTY read)
pub(crate) fn fill_waiting_pty_bytes(
    pty_reader: &mut dyn Read,
    pty_poll_fd: sys::PtyPollHandle,
    buffer: &mut [u8],
    count: &mut usize,
) -> bool {
    let drains = sys::pty_reads_without_waiting(pty_poll_fd);
    while *count < buffer.len() && (drains || sys::pty_readable_now(pty_poll_fd)) {
        let Some(rest) = buffer.get_mut(*count..) else { return false };
        match pty_reader.read(rest) {
            Ok(0) => return true,
            Ok(read) => *count += read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => return false,
            Err(_) => return true,
        }
    }
    false
}

/// The most one Output frame carries; a rewritten Kitty image can be larger
/// than the read it came from.
const PTY_READ_BYTES: usize = 64 * 1024;

/// The PTY reader's buffer, zero-filled on its thread's stack. A PTY read
/// returns at most 1 KiB on macOS and 4 KiB on Linux (the tty layer's read
/// buffer), so 16 KiB holds every read; a 64 KiB buffer kept 48 KiB more of
/// every host's stack dirty for no read. A ConPTY pipe read returns up to
/// the buffer, so Windows keeps the frame size.
#[cfg(unix)]
const PTY_READ_BUFFER_BYTES: usize = 16 * 1024;
#[cfg(not(unix))]
const PTY_READ_BUFFER_BYTES: usize = PTY_READ_BYTES;

/// Publishes PTY output to viewers and the parser in frames of at most one
/// read; a rewritten Kitty image can be larger than the read it came from.
/// False when the parser is gone.
pub(crate) fn publish_pty_output(host: &HostShared, bytes: &[u8]) -> bool {
    bytes.chunks(PTY_READ_BYTES).all(|piece| publish_pty_frame(host, piece))
}

/// One copy of the read: the Output frame that the smart retention, every
/// smart tap and the parser share.
// perf-hot: 1us terminal-host-output (every PTY read)
fn publish_pty_frame(host: &HostShared, bytes: &[u8]) -> bool {
    let count = bytes.len();
    // The daemon's mirror sets the drain's pace (it parses slower than a
    // flood drains): wait for room in its queue before taking any lock, so a
    // resize or a new client never waits behind the mirror.
    host.smart.successor_hold.wait();
    host.smart.wait_for_owner_room(crate::terminal_host_protocol::HEADER_LEN.saturating_add(count));
    let mut _source_order = host.source_order_lock.lock().recover_poison();
    // A successor fence can land between the wait above and this lock: wait
    // again without the lock so these bytes go to the next owner too.
    while host.smart.successor_hold.is_held() {
        drop(_source_order);
        host.smart.successor_hold.wait();
        _source_order = host.source_order_lock.lock().recover_poison();
    }
    host.parser_budget.reserve(count);
    // Publication deliberately precedes parser enqueue. The bounded queue
    // limits memory while letting a fast renderer consume source bytes
    // independently of parser throughput.
    let (source_cursor, frame) =
        host.smart.publish_shared(Frame::new(MessageKind::Output, bytes.to_vec()));
    enqueue_parser_output(
        &host.parser_commands,
        &host.parser_budget,
        &host.smart,
        frame,
        source_cursor,
        count,
    )
}
