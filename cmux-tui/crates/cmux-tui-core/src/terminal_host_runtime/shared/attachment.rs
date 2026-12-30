//! Daemon-side attachment to a terminal host (cx-ko2e table B): the
//! authenticated admin connection (`HostAttachment`) over the
//! `sys::HostStream` seam, the owner handshake and protocol fallback
//! (`connect_record*`), the receipt a durable input write waits on, and the
//! launch-time ownership of the host process (`SpawnedHostProcess`).

use crate::panic_free::RecoverPoison;
use std::io as std_io;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Context;

/// The longest a frame other than the input port's own waits for the frames the port took before it (S1.6b). Order
/// holds while the port drains within it: a frame still in its write after it (a large paste to a host that reads
/// slowly) lets the waiting frame go, and the frames the port queued behind that write may then follow it.
const INPUT_ORDER_WAIT: Duration = Duration::from_secs(2);

/// The end of a wait for the input port's earlier frames: [`INPUT_ORDER_WAIT`] from now, or the caller's own
/// `deadline` when it is sooner.
pub(super) fn input_order_deadline(deadline: Option<Instant>) -> Instant {
    let cap = Instant::now().checked_add(INPUT_ORDER_WAIT).unwrap_or_else(Instant::now);
    deadline.map_or(cap, |deadline| deadline.min(cap))
}

pub(crate) use super::super::sys::SpawnedHostProcess;
use super::super::sys::{HostStream, PtyCustody, connect_with_retry};
use super::super::*;
use super::clipboard_read::{OwnerIntent, owner_rights_for};
use super::codec::{
    PayloadDecoder, clear_history_ack_failure, decode_hex_array, decode_kitty_graphics_limits,
    decode_snapshot_with_program_status, encode_default_colors_payload,
    encode_kitty_graphics_limits, protocol_io_error, read_required_frame,
};
use super::control_responses::{ControlResponseWaiter, ControlResponses};
use super::host_state::{
    HOST_HANDSHAKE_TRANSIENT_RETRIES, HOST_LAUNCH_ROLLBACK_WAIT, MAX_PENDING_INPUT_ACK_BYTES,
};
use super::records::{acknowledge_terminal_host_exit_record, terminal_host_exit_record};
use super::renderer_grant::ControlRequestUnanswered;

mod connect;
pub(crate) mod launch;
mod pending_control;
#[cfg(unix)]
use cmux_tui_runtime::terminal_host_shared::room_check;
pub(crate) use pending_control::PendingControlResponse;
#[cfg(all(test, target_vendor = "apple"))]
pub(crate) use room_check::room_check_queues;
mod terminate;
// Only the Unix host calls these until the Windows host lands.
#[cfg_attr(not(unix), allow(unused_imports))]
pub(crate) use connect::{connect_current_record_with_timeout, connect_record};
#[cfg(all(unix, test))]
pub(crate) use connect::{connect_record_at_version, connect_record_with_timeout};

pub(crate) struct InputAckReceipt {
    pub(crate) request_id: u64,
    pub(crate) receiver: Receiver<Frame>,
    pub(crate) control_responses: Arc<ControlResponses>,
    pub(crate) shutdown: Arc<HostStream>,
    pub(crate) bytes: usize,
}

impl InputAckReceipt {
    pub(crate) fn abort_connection(&self) {
        let _ = self.shutdown.shutdown(std::net::Shutdown::Both);
    }

    pub(crate) fn wait(self) -> std::io::Result<()> {
        self.wait_for(CONTROL_RESPONSE_TIMEOUT)
    }

    pub(crate) fn wait_for(self, timeout: Duration) -> std::io::Result<()> {
        match self.receiver.recv_timeout(timeout) {
            Ok(frame) => {
                if !frame.payload.is_empty() {
                    self.abort_connection();
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "terminal host returned a malformed input acknowledgement",
                    ));
                }
                Ok(())
            }
            Err(error) => {
                self.control_responses.waiters.lock().recover_poison().remove(&self.request_id);
                // Shutdown uses a separately cloned socket handle. A timed-out
                // receipt therefore does not wait behind another frame writer
                // before it can abort the broken attachment.
                self.abort_connection();
                let kind = match error {
                    RecvTimeoutError::Timeout => std::io::ErrorKind::TimedOut,
                    RecvTimeoutError::Disconnected => std::io::ErrorKind::ConnectionAborted,
                };
                Err(std::io::Error::new(
                    kind,
                    format!("terminal host did not acknowledge receipted input: {error}"),
                ))
            }
        }
    }
}

impl Drop for InputAckReceipt {
    fn drop(&mut self) {
        let abandoned = self
            .control_responses
            .waiters
            .lock()
            .recover_poison()
            .remove(&self.request_id)
            .is_some();
        self.control_responses.release_input_ack(self.bytes);
        if abandoned {
            // A submitted request whose confirmation is abandoned can still
            // produce a late targeted ACK. Close this attachment now rather
            // than letting that late frame fail the production reader later.
            self.abort_connection();
        }
    }
}

/// The process of a host that a launch started, with the host's seat among
/// the session's terminals (`diagnostics/terminal_seats.rs`).
///
/// The seat is never held without the process: it ends before the process
/// is given to the reaper or is waited for. The system keeps the process id
/// of an ended child until its parent waits for it, so the host's process
/// id names this host for as long as its seat is there (a daemon for which
/// the system does not keep it takes no seat, `HostSeating::seat`).
pub(crate) struct LaunchedHost {
    seat: crate::diagnostics::HostSeat,
    process: SpawnedHostProcess,
}

impl LaunchedHost {
    pub(crate) fn new(process: SpawnedHostProcess, seat: crate::diagnostics::HostSeat) -> Self {
        Self { seat, process }
    }

    /// The host's process, after its seat ended.
    fn into_process(self) -> SpawnedHostProcess {
        drop(self.seat);
        self.process
    }
}

pub struct HostAttachment {
    pub record: TerminalHostRecord,
    pub record_path: PathBuf,
    pub snapshot: HostSnapshot,
    pub(crate) protocol_version: u16,
    pub(crate) smart_renderer: bool,
    pub(crate) reader: Option<HostStream>,
    pub(crate) writer: Arc<Mutex<HostStream>>,
    pub(crate) control_responses: Arc<ControlResponses>,
    pub(crate) next_request: AtomicU64,
    pub(crate) viewer_size: Mutex<Option<(u16, u16)>>,
    /// The host acknowledges a `ViewerSize` that carries a request id
    /// (`FLAG_VIEWER_SIZE_ACKS`), after the resize it caused.
    pub(crate) viewer_size_acks: bool,
    /// Exact process ownership retained only between a successful launch
    /// handshake and complete Surface materialization. Adoption never
    /// carries this guard.
    pub(crate) launch_process: Option<LaunchedHost>,
    /// The first authenticated admin attachment may inherit a protocol-v4
    /// launch barrier. A launcher releases it after committing topology;
    /// an adopter releases an abandoned barrier after validating the host.
    pub(crate) launch_activation_pending: bool,
    /// The owner's copy of this host's PTY master (`pty_custody.rs`).
    pub(crate) pty_custody: Option<PtyCustody>,
    /// The terminal's input port order (R-DAEMON-STATE S1.6b): every other frame this attachment writes waits until
    /// the port wrote the keys it took before, so no frame passes a key. Set by the terminal that owns the attachment.
    pub(crate) input_order: Option<crate::surface::input_port::PortOrder>,
    /// The room check of this connection's inline keys, shared by every route of the connection.
    #[cfg(unix)]
    pub(crate) input_room: Arc<room_check::RoomCheck>,
}

impl std::fmt::Debug for HostAttachment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HostAttachment")
            .field("terminal_id", &self.record.terminal_id)
            .field("incarnation", &self.record.incarnation)
            .field("endpoint", &self.record.endpoint)
            .finish_non_exhaustive()
    }
}

/// Where a terminal's interactive input goes without the terminal's runtime lock (R-DAEMON-STATE stage S1 step 6):
/// the writer of one host connection, shared with its attachment. The terminal publishes the route of its current
/// connection whenever the connection changes (`surface::input_port`).
#[derive(Clone)]
pub(crate) struct HostInputRoute {
    writer: Arc<Mutex<HostStream>>,
    protocol_version: u16,
    /// The connection's room check for its inline keys (`room_check.rs`); every clone of the route shares it.
    #[cfg(unix)]
    room: Arc<room_check::RoomCheck>,
}

impl HostInputRoute {
    /// One frame on the route's connection, as `HostAttachment::send` writes it.
    pub(crate) fn send(&self, kind: MessageKind, payload: &[u8]) -> std::io::Result<()> {
        send_host_frame(&self.writer, self.protocol_version, kind, payload)
    }

    /// One small frame on the route's connection on the caller's turn, only when that cannot wait: the connection's
    /// writer is free and the host socket takes the whole frame now. True when it was written. False (nothing
    /// written) when another writer holds the connection, the frame is larger than [`INLINE_FRAME_MAX`], or the
    /// socket cannot take it whole at once; the caller then queues the frame for the terminal's input port. A frame
    /// the socket refused with an error is not written either: the port's writer meets the same error and handles it
    /// (a lost host's reconnect).
    #[cfg(unix)]
    pub(crate) fn try_send_now(&self, kind: MessageKind, payload: &[u8]) -> bool {
        use std::os::fd::AsRawFd as _;
        if payload.len() > INLINE_FRAME_MAX {
            return false;
        }
        // A writer poisoned by a panic is recovered, as `send_host_frame` recovers it.
        let writer = match self.writer.try_lock() {
            Ok(writer) => writer,
            Err(std::sync::TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(std::sync::TryLockError::WouldBlock) => return false,
        };
        // Room first, where a send cannot be trusted to return at once (macOS: room_check.rs). The writer held here is
        // the socket's only writer, so nothing takes that room before the send.
        let Ok(payload_len) = u32::try_from(payload.len()) else { return false };
        let Some(total) = crate::terminal_host_protocol::HEADER_LEN.checked_add(payload.len())
        else {
            return false;
        };
        if !self.room.has_room(writer.as_raw_fd(), total) {
            return false;
        }
        let header = crate::terminal_host_protocol::input_frame_header(
            self.protocol_version,
            kind,
            payload_len,
        );
        // One send of the header (on the stack) and the payload (in place): no heap copy of the key. MSG_DONTWAIT as
        // well, where it is honoured. With room for the whole frame, a Unix stream socket takes it whole: a partial
        // write cannot happen, and if one ever did the stream would be corrupt, so the connection is shut down as
        // `send_host_frame` does after a failed write (the port's writer then sends the frame on the reconnected host).
        let sent = send_frame_now(writer.as_raw_fd(), &header, payload);
        if usize::try_from(sent).is_ok_and(|sent| sent == total) {
            return true;
        }
        if sent > 0 {
            let _ = writer.shutdown(std::net::Shutdown::Both);
        }
        false
    }
}

/// The largest frame payload [`HostInputRoute::try_send_now`] writes on the caller's turn: a person's key (a few
/// bytes, a short paste of a word). Larger input goes through the port's writer. With its 32-byte header the frame
/// stays under the 2048-byte send low-water mark that the macOS room check promises (`room_check.rs`).
#[cfg(unix)]
pub(crate) const INLINE_FRAME_MAX: usize = 1024;

// The room the macOS room check promises (the default 2048-byte send low-water mark) must hold a whole inline frame, or
// a send after it could still wait or write part of the frame.
#[cfg(unix)]
const _: () = assert!(
    INLINE_FRAME_MAX + crate::terminal_host_protocol::HEADER_LEN < 2048,
    "an inline frame must fit the room the room check promises"
);

/// Sends `header` and `payload` as one message with MSG_DONTWAIT (and no SIGPIPE): the bytes the socket took, or -1.
#[cfg(unix)]
fn send_frame_now(fd: std::os::fd::RawFd, header: &[u8], payload: &[u8]) -> isize {
    let mut parts = [
        libc::iovec { iov_base: header.as_ptr().cast_mut().cast(), iov_len: header.len() },
        libc::iovec { iov_base: payload.as_ptr().cast_mut().cast(), iov_len: payload.len() },
    ];
    // SAFETY: zeroed msghdr is a valid empty message.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = parts.as_mut_ptr();
    message.msg_iovlen = 2;
    // SAFETY: the descriptor is the connection's open socket, kept alive by the caller's writer guard; both parts are
    // live buffers of their given lengths, and sendmsg only reads them.
    unsafe { libc::sendmsg(fd, &message, libc::MSG_DONTWAIT | SEND_NO_SIGNAL) }
}

/// No SIGPIPE from a send to a host that closed its end: the error is returned instead. Elsewhere (Apple targets) std
/// sets SO_NOSIGPIPE on the sockets it creates and the Rust runtime ignores SIGPIPE, as for every other write on this
/// socket; the send fails with EPIPE. The same gate as `pty_custody`'s sends.
#[cfg(any(target_os = "linux", target_os = "android"))]
const SEND_NO_SIGNAL: libc::c_int = libc::MSG_NOSIGNAL;
#[cfg(all(unix, not(any(target_os = "linux", target_os = "android"))))]
const SEND_NO_SIGNAL: libc::c_int = 0;

/// One frame on a daemon-to-host connection's writer.
pub(crate) fn send_host_frame(
    writer: &Mutex<HostStream>,
    protocol_version: u16,
    kind: MessageKind,
    payload: &[u8],
) -> std::io::Result<()> {
    let mut writer = writer.lock().recover_poison();
    let mut frame = Frame::new(kind, payload.to_vec());
    frame.version = protocol_version;
    let result = write_frame(&mut *writer, &frame).map_err(protocol_io_error);
    if result.is_err() {
        // A timed-out write may have emitted only part of a frame.
        // Poison this connection so the reader takes a fresh atomic
        // Snapshot instead of ever appending to a corrupt stream.
        let _ = writer.shutdown(std::net::Shutdown::Both);
    }
    result
}

impl HostAttachment {
    pub fn take_reader(&mut self) -> anyhow::Result<HostStream> {
        self.reader.take().ok_or_else(|| anyhow::anyhow!("terminal-host reader already taken"))
    }

    pub(crate) fn is_smart_renderer(&self) -> bool {
        self.smart_renderer
    }

    pub fn send(&self, kind: MessageKind, payload: &[u8]) -> std::io::Result<()> {
        self.wait_input_order(None);
        send_host_frame(&self.writer, self.protocol_version, kind, payload)
    }

    /// The terminal's input port order for this attachment's frames (S1.6b).
    pub(crate) fn set_input_order(&mut self, order: crate::surface::input_port::PortOrder) {
        self.input_order = Some(order);
    }

    /// Before a frame other than the port's own: the frames the port took before are written first (S1.6b), within
    /// [`input_order_deadline`] of the caller's `deadline`.
    pub(crate) fn wait_input_order(&self, deadline: Option<Instant>) {
        if let Some(order) = &self.input_order {
            order.barrier(input_order_deadline(deadline));
        }
    }

    /// A viewer-size frame (`ViewerSize`, `ReleaseViewer`): behind the frames the input port holds, on the port, with
    /// no wait (a key that moves the grid sends one on its own turn, under the sizing lock); written directly when
    /// the port holds none (S1.6c, `PortOrder::enqueue_after_pending`).
    fn send_after_port(&self, kind: MessageKind, payload: &[u8]) -> std::io::Result<()> {
        if let Some(order) = &self.input_order
            && order.enqueue_after_pending(kind, payload)
        {
            return Ok(());
        }
        send_host_frame(&self.writer, self.protocol_version, kind, payload)
    }

    /// The writer for a frame other than the port's own, after the port's earlier frames (S1.6b).
    fn direct_writer(&self) -> std::sync::MutexGuard<'_, HostStream> {
        self.direct_writer_until(None)
    }

    /// [`Self::direct_writer`] for a caller with its own deadline: the wait for the port ends by it.
    fn direct_writer_until(
        &self,
        deadline: Option<Instant>,
    ) -> std::sync::MutexGuard<'_, HostStream> {
        self.wait_input_order(deadline);
        self.writer.lock().recover_poison()
    }

    /// The route the terminal's input port writes this connection's interactive input on.
    pub(crate) fn input_route(&self) -> HostInputRoute {
        HostInputRoute {
            writer: self.writer.clone(),
            protocol_version: self.protocol_version,
            #[cfg(unix)]
            room: Arc::clone(&self.input_room),
        }
    }

    pub(crate) fn begin_input_confirmed(
        &self,
        payload: &[u8],
    ) -> Result<InputAckReceipt, ConfirmedInputFailure> {
        // InputAck responses need the protocol that has them even when the record advertises support.
        if !self.record.supports_input_ack || self.protocol_version < INPUT_ACK_PROTOCOL_VERSION {
            return Err(ConfirmedInputFailure::Known(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                "terminal host cannot acknowledge receipted input",
            )));
        }
        if payload.len() > MAX_PENDING_INPUT_ACK_BYTES {
            return Err(ConfirmedInputFailure::Known(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "terminal input is too large to confirm in one write",
            )));
        }
        if !self.control_responses.try_reserve_input_ack(payload.len()) {
            return Err(ConfirmedInputFailure::Known(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "terminal host receipted-input window is full",
            )));
        }

        let shutdown =
            self.control_responses.input_ack_shutdown_handle(&self.writer).map_err(|error| {
                self.control_responses.release_input_ack(payload.len());
                ConfirmedInputFailure::Known(error)
            })?;

        let request_id = self.next_request.fetch_add(1, Ordering::Relaxed);
        if request_id == 0 {
            self.control_responses.release_input_ack(payload.len());
            return Err(ConfirmedInputFailure::Known(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "terminal host input request id exhausted",
            )));
        }
        let (sender, receiver) = sync_channel(1);
        {
            let mut waiters = self.control_responses.waiters.lock().recover_poison();
            if waiters.contains_key(&request_id) {
                self.control_responses.release_input_ack(payload.len());
                return Err(ConfirmedInputFailure::Known(std::io::Error::new(
                    std::io::ErrorKind::WouldBlock,
                    "terminal host input request id collision",
                )));
            }
            waiters.insert(
                request_id,
                ControlResponseWaiter::Blocking { kind: MessageKind::InputAck, sender },
            );
        }

        let mut frame = Frame::new(MessageKind::Input, payload.to_vec());
        frame.version = self.protocol_version;
        frame.request_id = request_id;
        let write_result = {
            let mut writer = self.direct_writer();
            let result = write_frame(&mut *writer, &frame).map_err(protocol_io_error);
            if result.is_err() {
                let _ = writer.shutdown(std::net::Shutdown::Both);
            }
            result
        };
        if let Err(error) = write_result {
            self.control_responses.waiters.lock().recover_poison().remove(&request_id);
            self.control_responses.release_input_ack(payload.len());
            return Err(ConfirmedInputFailure::Indeterminate(error));
        }

        Ok(InputAckReceipt {
            request_id,
            receiver,
            control_responses: self.control_responses.clone(),
            shutdown,
            bytes: payload.len(),
        })
    }

    /// Update the authoritative parser defaults on a feature-advertising
    /// host. Legacy records deliberately skip the unknown control while
    /// the disposable frontend still updates its local defaults.
    pub fn send_default_colors(&self, colors: DefaultColors) -> std::io::Result<bool> {
        if !self.record.supports_set_defaults {
            return Ok(false);
        }
        self.send(MessageKind::SetDefaults, &encode_default_colors_payload(colors))?;
        Ok(true)
    }

    pub fn send_clear_history(
        &self,
        fallback_key: Option<&KeyInput>,
    ) -> Result<bool, ClearHistoryFailure> {
        match self.begin_clear_history(fallback_key)? {
            Some(pending) => pending.wait().map(|()| true),
            None => Ok(false),
        }
    }

    pub fn supports_clear_history(&self) -> bool {
        self.record.supports_clear_history
    }

    /// Re-send the latest viewer size with a request id and return the
    /// receiver of its acknowledgement. The host answers frames in order, so
    /// the acknowledgement arrives after the resize transition of every
    /// viewer size sent before it, and the daemon's reader applies those to
    /// the mirror before it resolves the acknowledgement. `None` when the
    /// host does not acknowledge viewer sizes, no size was sent, or the
    /// write failed.
    pub(crate) fn begin_viewer_size_barrier(&self, deadline: Instant) -> Option<Receiver<Frame>> {
        if !self.viewer_size_acks {
            return None;
        }
        // Held while writing, as `send_viewer_size` does, so a newer size
        // cannot be overtaken by this re-send of an older one.
        let viewer_size = self.viewer_size.lock().recover_poison();
        let (cols, rows) = (*viewer_size)?;
        let request_id = self.next_request.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = sync_channel(1);
        self.control_responses.waiters.lock().recover_poison().insert(
            request_id,
            ControlResponseWaiter::Blocking { kind: MessageKind::ResizeAck, sender },
        );
        let mut payload = Vec::with_capacity(4);
        payload.extend_from_slice(&cols.to_le_bytes());
        payload.extend_from_slice(&rows.to_le_bytes());
        let mut frame = Frame::new(MessageKind::ViewerSize, payload);
        frame.version = self.protocol_version;
        frame.request_id = request_id;
        let written = write_frame(&mut *self.direct_writer_until(Some(deadline)), &frame).is_ok();
        drop(viewer_size);
        if !written {
            self.control_responses.waiters.lock().recover_poison().remove(&request_id);
            return None;
        }
        // A late acknowledgement after the caller stops waiting still finds
        // this waiter, so it never reaches the reader as an unknown response.
        Some(receiver)
    }

    /// Ask the host for a viewer size. Returns `Ok(false)` without a write
    /// when this size is already the requested lease, `Ok(true)` when the
    /// request was written.
    pub fn send_viewer_size(&self, cols: u16, rows: u16) -> std::io::Result<bool> {
        let (cols, rows) = normalize_terminal_geometry(cols, rows).map_err(|error| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, error.to_string())
        })?;
        let mut viewer_size = self.viewer_size.lock().recover_poison();
        if *viewer_size == Some((cols, rows)) {
            return Ok(false);
        }
        // This is the daemon's desired logical lease, not an
        // acknowledgement from the host. Retain it across a failed write
        // so reconnect can replay the newest mux state instead of a stale
        // reservation from the dead socket.
        *viewer_size = Some((cols, rows));
        let mut payload = Vec::with_capacity(4);
        payload.extend_from_slice(&cols.to_le_bytes());
        payload.extend_from_slice(&rows.to_le_bytes());
        self.send_after_port(MessageKind::ViewerSize, &payload)?;
        Ok(true)
    }

    /// Commit frontend cell metrics in the durable host before updating
    /// this daemon's disposable mirror. Protocol-v1 hosts do not expose
    /// this transaction, so callers leave their mirror unchanged.
    pub fn send_cell_pixel_size(&self, width_px: u16, height_px: u16) -> anyhow::Result<bool> {
        self.send_cell_pixel_size_until(
            width_px,
            height_px,
            Instant::now() + CONTROL_RESPONSE_TIMEOUT,
        )
    }

    pub(crate) fn send_cell_pixel_size_until(
        &self,
        width_px: u16,
        height_px: u16,
        deadline: Instant,
    ) -> anyhow::Result<bool> {
        if self.protocol_version < 2 {
            return Ok(false);
        }
        if Instant::now() >= deadline {
            return Err(CellPixelRequestDeadlineElapsed.into());
        }
        let width_px = width_px.max(1);
        let height_px = height_px.max(1);
        let request_id = self.next_request.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = sync_channel(1);
        self.control_responses.waiters.lock().recover_poison().insert(
            request_id,
            ControlResponseWaiter::Blocking { kind: MessageKind::CellPixelSizeAck, sender },
        );
        let mut payload = Vec::with_capacity(4);
        payload.extend_from_slice(&width_px.to_le_bytes());
        payload.extend_from_slice(&height_px.to_le_bytes());
        let mut frame = Frame::new(MessageKind::SetCellPixelSize, payload);
        frame.version = self.protocol_version;
        frame.request_id = request_id;
        let write_result = {
            let mut writer = self.direct_writer_until(Some(deadline));
            write_frame(&mut *writer, &frame).map_err(protocol_io_error)
        };
        if let Err(error) = write_result {
            let _ = self.writer.lock().recover_poison().shutdown(std::net::Shutdown::Both);
            self.control_responses.waiters.lock().recover_poison().remove(&request_id);
            return Err(error.into());
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        let response =
            match (!remaining.is_zero()).then(|| receiver.recv_timeout(remaining)).transpose() {
                Ok(Some(response)) => response,
                Ok(None) | Err(RecvTimeoutError::Timeout) => {
                    match self.defer_or_receive_raced_cell_pixel_ack(
                        request_id,
                        (width_px, height_px),
                        &receiver,
                    )? {
                        Some(response) => response,
                        None => return Err(DeferredCellPixelAck.into()),
                    }
                }
                Err(RecvTimeoutError::Disconnected) => {
                    self.control_responses.waiters.lock().recover_poison().remove(&request_id);
                    anyhow::bail!(
                        "terminal host connection closed before acknowledging cell pixel size"
                    );
                }
            };
        if response.kind != MessageKind::CellPixelSizeAck
            || response.payload.as_slice()
                != [width_px.to_le_bytes(), height_px.to_le_bytes()].concat()
        {
            let _ = self.writer.lock().recover_poison().shutdown(std::net::Shutdown::Both);
            anyhow::bail!("terminal host returned a malformed cell pixel size acknowledgement");
        }
        Ok(true)
    }

    /// Commit Kitty resource limits in the authoritative host before
    /// returning control to the disposable mirror. Protocol-v1/v2 hosts
    /// cannot synchronize this sidecar state and therefore keep graphics
    /// disabled in new mirrors.
    pub fn send_kitty_graphics_limits(&self, limits: KittyGraphicsLimits) -> anyhow::Result<bool> {
        self.send_kitty_graphics_limits_until(limits, Instant::now() + CONTROL_RESPONSE_TIMEOUT)
    }

    pub fn send_kitty_graphics_limits_until(
        &self,
        limits: KittyGraphicsLimits,
        deadline: Instant,
    ) -> anyhow::Result<bool> {
        match self.begin_kitty_graphics_limits(limits, deadline)? {
            Some(pending) => pending.wait().map(|()| true),
            None => Ok(false),
        }
    }

    pub(crate) fn reconfigure_kitty_graphics_for_adoption(
        &mut self,
        limits: KittyGraphicsLimits,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.protocol_version >= 3,
            "terminal host cannot synchronize Kitty graphics limits"
        );
        let limits = limits
            .validate()
            .map_err(|_| anyhow::anyhow!("Kitty graphics limits are out of range"))?;
        let mut payload = Vec::with_capacity(KITTY_GRAPHICS_LIMITS_ENCODED_LEN);
        encode_kitty_graphics_limits(&mut payload, limits)?;
        let request_id = self.next_request.fetch_add(1, Ordering::Relaxed);
        if request_id == 0 {
            self.disconnect();
            anyhow::bail!("terminal host control request id exhausted");
        }
        let mut request = Frame::new(MessageKind::SetKittyGraphicsLimits, payload);
        request.version = self.protocol_version;
        request.request_id = request_id;
        let write_result = {
            let mut writer = self.direct_writer();
            write_frame(&mut *writer, &request).map_err(protocol_io_error)
        };
        if let Err(error) = write_result {
            self.disconnect();
            return Err(error.into());
        }

        // No Surface reader exists yet. Drain the old live stream through
        // the targeted acknowledgement, then reconnect for the fresh
        // authoritative Snapshot produced before that acknowledgement.
        let protocol_version = self.protocol_version;
        let deadline = Instant::now() + CONTROL_RESPONSE_TIMEOUT;
        let result = (|| -> anyhow::Result<()> {
            let reader = self
                .reader
                .as_mut()
                .ok_or_else(|| anyhow::anyhow!("terminal-host reader already taken"))?;
            let previous_timeout = reader
                .read_timeout()
                .context("read terminal-host timeout before Kitty quota adoption")?;
            let response = (|| -> anyhow::Result<()> {
                loop {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    anyhow::ensure!(
                        !remaining.is_zero(),
                        "terminal host did not apply Kitty graphics limits before adoption"
                    );
                    set_link_read_timeout(reader, Some(remaining.max(Duration::from_millis(1))))
                        .context("set terminal-host Kitty quota adoption timeout")?;
                    let frame = read_frame(reader, MAX_FRAME_PAYLOAD)
                        .map_err(protocol_io_error)?
                        .ok_or_else(|| {
                        anyhow::anyhow!(
                            "terminal host disconnected while applying Kitty graphics limits"
                        )
                    })?;
                    anyhow::ensure!(
                        frame.version == protocol_version,
                        "terminal host changed protocol during Kitty quota adoption"
                    );
                    if frame.request_id == 0 {
                        continue;
                    }
                    anyhow::ensure!(
                        frame.request_id == request_id
                            && frame.kind == MessageKind::KittyGraphicsLimitsAck
                            && frame.flags == 0
                            && frame.sequence == 0,
                        "terminal host returned an invalid Kitty quota adoption response"
                    );
                    let mut decoder = PayloadDecoder::new(&frame.payload);
                    let acknowledged = decode_kitty_graphics_limits(&mut decoder)?;
                    decoder.finish()?;
                    anyhow::ensure!(
                        acknowledged == limits,
                        "terminal host acknowledged different Kitty graphics limits"
                    );
                    return Ok(());
                }
            })();
            let restored = set_link_read_timeout(reader, previous_timeout)
                .context("restore terminal-host timeout after Kitty quota adoption");
            response.and(restored)
        })();
        if result.is_err() {
            self.disconnect();
        }
        result
    }

    pub(crate) fn defer_or_receive_raced_cell_pixel_ack(
        &self,
        request_id: u64,
        expected: (u16, u16),
        receiver: &Receiver<Frame>,
    ) -> anyhow::Result<Option<Frame>> {
        if self.control_responses.defer_cell_pixel(request_id, expected) {
            return Ok(None);
        }
        // resolve() removes the waiter while holding the same mutex
        // before delivering the response. An absent entry therefore
        // means a response won the timeout race or the connection failed.
        receiver.recv().map(Some).map_err(|_| {
            anyhow::anyhow!("terminal host connection closed while acknowledging cell pixel size")
        })
    }

    pub fn release_viewer_size(&self) -> std::io::Result<bool> {
        let mut viewer_size = self.viewer_size.lock().recover_poison();
        if viewer_size.is_none() {
            return Ok(false);
        }
        // Preserve the desired released state even if this disposable
        // admin connection has already failed; reconnect starts without
        // an implicit lease and therefore needs no compensating message.
        *viewer_size = None;
        self.send_after_port(MessageKind::ReleaseViewer, &[])?;
        Ok(true)
    }

    pub fn viewer_size(&self) -> Option<(u16, u16)> {
        *self.viewer_size.lock().recover_poison()
    }

    pub fn protocol_version(&self) -> u16 {
        self.protocol_version
    }

    pub fn disconnect(&self) {
        let _ = self.writer.lock().recover_poison().shutdown(std::net::Shutdown::Both);
    }

    /// Remove this daemon from host publication only after the reader has
    /// consumed every source frame admitted before the request. Record-v4
    /// hosts implement the source fence; older hosts cannot make this
    /// shutdown guarantee.
    /// `for_successor` asks the host to hold its PTY reader until the next
    /// owner subscribes ([`DETACH_FOR_SUCCESSOR`]).
    pub(crate) fn detach_for_daemon_shutdown_until(
        &self,
        deadline: Instant,
        for_successor: bool,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.smart_renderer && self.record.record_version >= HOST_RECORD_VERSION,
            "terminal host does not support a source-ordered detach fence"
        );
        let response = self
            .send_control_request_until(
                MessageKind::Detach,
                MessageKind::DetachAck,
                if for_successor {
                    crate::terminal_host_protocol::DETACH_FOR_SUCCESSOR.to_vec()
                } else {
                    Vec::new()
                },
                deadline,
            )
            .map_err(ClearHistoryFailure::into_error)?;
        anyhow::ensure!(response.is_empty(), "terminal host returned a malformed detach fence");
        Ok(())
    }

    pub(crate) fn supports_journal_detach_fence(&self) -> bool {
        self.smart_renderer && self.record.record_version >= HOST_RECORD_VERSION
    }

    /// Commit the launch ownership handoff after every fallible Surface
    /// setup step succeeds. Until then, dropping this attachment exact-
    /// kills and waits the child process through SpawnedHostProcess.
    pub(crate) fn commit_launched_host(&mut self) {
        if let Some(launched) = self.launch_process.take() {
            launched.into_process().commit();
        }
    }

    /// The uncommitted launched host runs inside the daemon's kill-on-close
    /// job (Windows, breakaway denied): its terminal ends with that job.
    pub(crate) fn launch_ends_with_daemon_job(&self) -> bool {
        self.launch_process.as_ref().is_some_and(|host| host.process.ends_with_daemon_job())
    }

    /// Release a newly launched protocol-v4 host only after its public
    /// topology is durable. The state flips after the complete frame is
    /// accepted by the local socket, so a retry cannot duplicate it.
    pub(crate) fn activate_launched_host(&mut self) -> std::io::Result<bool> {
        if !self.launch_activation_pending {
            return Ok(false);
        }
        debug_assert!(self.protocol_version >= LAUNCH_ACTIVATION_PROTOCOL_VERSION);
        self.send(MessageKind::Activate, &[])?;
        self.launch_activation_pending = false;
        Ok(true)
    }

    pub fn identity(&self) -> TerminalHostIdentity {
        TerminalHostIdentity {
            terminal_id: self.record.terminal_id.clone(),
            incarnation: self.record.incarnation.clone(),
        }
    }

    pub(crate) fn exit_record_path(&self) -> PathBuf {
        self.record_path.with_extension("exit")
    }

    pub(crate) fn discovery_record(&self) -> (TerminalHostRecord, PathBuf) {
        (self.record.clone(), self.record_path.clone())
    }

    pub(crate) fn control_responses(&self) -> Arc<ControlResponses> {
        self.control_responses.clone()
    }

    pub(crate) fn send_control_request(
        &self,
        request_kind: MessageKind,
        response_kind: MessageKind,
        payload: Vec<u8>,
    ) -> Result<Vec<u8>, ClearHistoryFailure> {
        self.send_control_request_until(
            request_kind,
            response_kind,
            payload,
            Instant::now() + CONTROL_RESPONSE_TIMEOUT,
        )
    }

    pub(crate) fn send_control_request_until(
        &self,
        request_kind: MessageKind,
        response_kind: MessageKind,
        payload: Vec<u8>,
        deadline: Instant,
    ) -> Result<Vec<u8>, ClearHistoryFailure> {
        self.send_control_request_with_policy(request_kind, response_kind, payload, deadline, true)
    }

    /// `disconnect_on_timeout` = false keeps the channel alive when the
    /// ack misses the deadline. Responses are matched by request id and
    /// an unknown id is dropped on arrival, so a late ack is harmless.
    /// Advisory controls (Kitty graphics limits) use this: tearing down
    /// a healthy host over a slow ack forced a full terminal reconnect,
    /// which reset the budget blocklist and re-armed the retry storm.
    pub(crate) fn send_control_request_with_policy(
        &self,
        request_kind: MessageKind,
        response_kind: MessageKind,
        payload: Vec<u8>,
        deadline: Instant,
        disconnect_on_timeout: bool,
    ) -> Result<Vec<u8>, ClearHistoryFailure> {
        self.begin_control_request(request_kind, response_kind, payload, deadline)?
            .wait(disconnect_on_timeout)
    }

    /// Name `workspace_key` in the host's record (its recovery mirror; the
    /// registry is the placement authority). The write is queued off the
    /// caller's path (`record_mirror`), so a move does not wait for it.
    pub fn persist_workspace(&mut self, workspace_key: &str) -> anyhow::Result<()> {
        if self.record.workspace_key == workspace_key {
            return Ok(());
        }
        let mut updated = self.record.clone();
        updated.workspace_key = workspace_key.to_string();
        super::record_mirror::queue(&self.record_path, updated.clone());
        self.record = updated;
        Ok(())
    }
}

impl Drop for HostAttachment {
    fn drop(&mut self) {
        let Some(launched) = self.launch_process.take() else { return };
        let mut process = launched.into_process();
        // Surface setup failed after an authenticated launch. Ask the
        // still-live host to perform its bounded PTY group shutdown and
        // record cleanup, then wait on the exact owned host process. Only
        // a wedged host that exceeds that bound is SIGKILLed by the
        // SpawnedHostProcess fallback below.
        let _ = self.terminate();
        if !process.wait_timeout(HOST_LAUNCH_ROLLBACK_WAIT) {
            drop(process);
        }

        // This attachment still owns an uncommitted launch, so no
        // registry transition can consume its crash-recovery evidence.
        // Process exit is ordered after durable sidecar publication.
        // Remove only the receipt for this exact launch incarnation.
        let identity = self.identity();
        if let Ok(Some((exit_path, exit))) = terminal_host_exit_record(&self.record_path)
            && exit.terminal_id == identity.terminal_id
            && exit.incarnation == identity.incarnation
        {
            let _ = acknowledge_terminal_host_exit_record(&exit_path, &exit);
        }
    }
}

/// Sets the read timeout of a host link, where a link the host already closed
/// counts as set. macOS fails setsockopt with EINVAL (or ENOTCONN) once both
/// directions of the socket are shut down, as after the host ended. A read on
/// that link returns its queued frames and then EOF without a wait, so no
/// timeout is needed: the queued response (an exit frame, a terminate or
/// Kitty limits acknowledgement) or the end of the stream decides the result.
fn set_link_read_timeout(link: &HostStream, timeout: Option<Duration>) -> std::io::Result<()> {
    match link.set_read_timeout(timeout) {
        Err(error) if matches!(error.raw_os_error(), Some(libc::EINVAL | libc::ENOTCONN)) => Ok(()),
        result => result,
    }
}
