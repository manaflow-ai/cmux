//! The write half of a byte attachment. See the module docs for the thread
//! contract.

use super::{CellSize, Outbound, Shared, lock};
use crate::client::{CmuxError, Result};
use crate::generated::Id;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::Serialize;
use std::io::{ErrorKind, Write};
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// Raw input bytes per `send` frame. Base64 keeps a frame near 1.4 MiB, well
/// under the daemon's 16 MiB inbound line limit.
const SEND_CHUNK_BYTES: usize = 1024 * 1024;
/// The daemon's inbound line limit (`transports.md`).
const INBOUND_FRAME_LIMIT: usize = 16 * 1024 * 1024;
/// Cap on retained reusable write buffer capacity after large pastes.
const REUSABLE_WRITE_BUF_CAP: usize = 64 * 1024;

/// Sends input and view-geometry commands on the attachment connection.
/// `Clone + Send + Sync`; dropping the last clone detaches the view.
#[derive(Clone)]
pub struct ByteAttachmentWriter {
    handle: Arc<Handle>,
}

/// Owned by every clone; its drop is the last clone's drop.
struct Handle {
    shared: Arc<Shared>,
}

impl Drop for Handle {
    fn drop(&mut self) {
        let _ = detach(&self.shared);
    }
}

#[derive(Serialize)]
struct ResizeFrame<'a> {
    id: u64,
    cmd: &'static str,
    surface: Id,
    lease: &'a str,
    cols: u16,
    rows: u16,
}

#[derive(Serialize)]
struct SizingFrame {
    id: u64,
    cmd: &'static str,
    surface: Id,
    enabled: bool,
    exclusive: bool,
}

#[derive(Serialize)]
struct LeaseFrame<'a> {
    id: u64,
    cmd: &'static str,
    surface: Id,
    lease: &'a str,
}

impl ByteAttachmentWriter {
    pub(super) fn new(shared: Arc<Shared>) -> Self {
        Self { handle: Arc::new(Handle { shared }) }
    }

    fn shared(&self) -> &Shared {
        &self.handle.shared
    }

    /// The attached numeric surface.
    pub fn surface(&self) -> Id {
        self.shared().surface
    }

    /// The opaque view lease of this attach stream.
    pub fn lease(&self) -> &str {
        &self.shared().lease
    }

    /// Writes input bytes to the PTY with `send {surface, bytes}`. Input
    /// larger than 1 MiB goes out as consecutive frames with no other request
    /// between them. Empty input sends nothing.
    pub fn send_bytes(&self, bytes: &[u8]) -> Result<()> {
        let mut outbound = self.outbound()?;
        for chunk in bytes.chunks(SEND_CHUNK_BYTES) {
            write_send_chunk(self.shared(), &mut outbound, chunk)?;
        }
        Ok(())
    }

    /// Reports this view's grid with `resize-attached-view`. Skipped when it
    /// equals the last report (the attach size counts as the first report).
    /// Never call it because another client resized the terminal.
    pub fn resize(&self, size: CellSize) -> Result<()> {
        let size = size.clamped();
        let mut outbound = self.outbound()?;
        if outbound.last_reported == Some(size) {
            return Ok(());
        }
        self.report(&mut outbound, size)
    }

    /// Makes this view the geometry owner. Reports `report` (or the last
    /// report) first, because the daemon accepts a claim only from a view
    /// that has reported a size, then sends `set-client-sizing`.
    pub fn claim_geometry(&self, report: Option<CellSize>) -> Result<()> {
        let mut outbound = self.outbound()?;
        if let Some(size) = report.map(CellSize::clamped).or(outbound.last_reported) {
            self.report(&mut outbound, size)?;
        }
        let shared = self.shared();
        write_serialized(shared, &mut outbound, "set-client-sizing", |id| SizingFrame {
            id,
            cmd: "set-client-sizing",
            surface: shared.surface,
            enabled: true,
            exclusive: true,
        })
    }

    /// Keeps the stream for cached rendering but withdraws this view's size
    /// (`release-attached-view-size`). Call it when the view is hidden.
    pub fn release_geometry(&self) -> Result<()> {
        let mut outbound = self.outbound()?;
        outbound.last_reported = None;
        let shared = self.shared();
        write_serialized(shared, &mut outbound, "release-attached-view-size", |id| LeaseFrame {
            id,
            cmd: "release-attached-view-size",
            surface: shared.surface,
            lease: &shared.lease,
        })
    }

    /// Sends `detach-attached-view` and closes the connection. The terminal
    /// keeps running. Idempotent; the reader then ends with
    /// [`EndReason::ClosedByClient`](super::EndReason::ClosedByClient).
    pub fn detach(&self) -> Result<()> {
        detach(self.shared())
    }

    fn outbound(&self) -> Result<std::sync::MutexGuard<'_, Outbound>> {
        if self.shared().is_closed() {
            return Err(CmuxError::Closed);
        }
        let outbound = lock(&self.shared().outbound);
        if self.shared().is_closed() {
            return Err(CmuxError::Closed);
        }
        Ok(outbound)
    }

    fn report(&self, outbound: &mut Outbound, size: CellSize) -> Result<()> {
        let shared = self.shared();
        write_serialized(shared, outbound, "resize-attached-view", |id| ResizeFrame {
            id,
            cmd: "resize-attached-view",
            surface: shared.surface,
            lease: &shared.lease,
            cols: size.cols,
            rows: size.rows,
        })?;
        outbound.last_reported = Some(size);
        Ok(())
    }
}

fn next_frame_id(outbound: &mut Outbound) -> u64 {
    let id = outbound.next_id;
    outbound.next_id = outbound.next_id.wrapping_add(1).max(super::FIRST_WRITER_ID);
    id
}

/// Encodes `send {id, cmd, surface, bytes}` directly into `outbound.write_buf`
/// without allocating an intermediate base64 `String` or `serde_json::Map`.
fn write_send_chunk(shared: &Shared, outbound: &mut Outbound, chunk: &[u8]) -> Result<()> {
    let id = next_frame_id(outbound);
    let b64_len = base64::encoded_len(chunk.len(), true).unwrap_or(usize::MAX);
    outbound.write_buf.clear();
    outbound.write_buf.reserve(b64_len.saturating_add(64));
    let _ = write!(
        outbound.write_buf,
        "{{\"id\":{id},\"cmd\":\"send\",\"surface\":{},\"bytes\":\"",
        shared.surface
    );
    let b64_start = outbound.write_buf.len();
    outbound.write_buf.resize(b64_start.saturating_add(b64_len), 0);
    if let Some(dest) = outbound.write_buf.get_mut(b64_start..) {
        let written = STANDARD
            .encode_slice(chunk, dest)
            .map_err(|error| CmuxError::Decode(error.to_string()))?;
        outbound.write_buf.truncate(b64_start.saturating_add(written));
    }
    outbound.write_buf.extend_from_slice(b"\"}\n");
    flush_frame(shared, outbound, id, "send")
}

/// Serializes a typed control frame directly into `outbound.write_buf`.
fn write_serialized<T: Serialize>(
    shared: &Shared,
    outbound: &mut Outbound,
    command: &'static str,
    build: impl FnOnce(u64) -> T,
) -> Result<()> {
    let id = next_frame_id(outbound);
    let frame = build(id);
    outbound.write_buf.clear();
    serde_json::to_writer(&mut outbound.write_buf, &frame)
        .map_err(|error| CmuxError::Decode(error.to_string()))?;
    outbound.write_buf.push(b'\n');
    flush_frame(shared, outbound, id, command)
}

/// Writes the prepared newline-terminated frame in `outbound.write_buf`. A
/// failed write poisons the connection, because the daemon may have received a
/// partial line.
fn flush_frame(
    shared: &Shared,
    outbound: &mut Outbound,
    id: u64,
    command: &'static str,
) -> Result<()> {
    let payload_len = outbound.write_buf.len().saturating_sub(1);
    if payload_len >= INBOUND_FRAME_LIMIT {
        if outbound.write_buf.capacity() > REUSABLE_WRITE_BUF_CAP {
            outbound.write_buf = Vec::new();
        }
        return Err(CmuxError::FrameTooLarge { size: payload_len, limit: INBOUND_FRAME_LIMIT });
    }
    shared.track(id, command);
    let write_result = outbound.socket.write_all(&outbound.write_buf);
    if outbound.write_buf.capacity() > REUSABLE_WRITE_BUF_CAP {
        outbound.write_buf = Vec::new();
    }
    if let Err(error) = write_result {
        shared.take_pending(id);
        let message = format!("{command} write failed: {error}");
        shared.set_poison(message.clone());
        return Err(match error.kind() {
            ErrorKind::WouldBlock | ErrorKind::TimedOut => CmuxError::Timeout(message),
            _ => CmuxError::Connection(message),
        });
    }
    Ok(())
}

fn detach(shared: &Shared) -> Result<()> {
    if shared.detached.swap(true, Ordering::AcqRel) {
        return Ok(());
    }
    let ended = shared.ended.load(Ordering::Acquire)
        || shared.control.closed.load(Ordering::Acquire)
        || lock(&shared.poisoned).is_some();
    let result = if ended {
        Ok(())
    } else {
        let mut outbound = lock(&shared.outbound);
        write_serialized(shared, &mut outbound, "detach-attached-view", |id| LeaseFrame {
            id,
            cmd: "detach-attached-view",
            surface: shared.surface,
            lease: &shared.lease,
        })
    };
    shared.shutdown();
    result
}
