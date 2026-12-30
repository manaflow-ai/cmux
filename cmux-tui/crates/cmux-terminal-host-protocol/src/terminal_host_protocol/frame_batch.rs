//! Frames written with one vectored write: each frame's header and payload,
//! and a run of queued frames, go to the socket in one `writev` instead of two
//! `write` calls per frame. The bytes on the wire are exactly those of
//! [`super::write_frame`] called once per frame, so a peer of any build reads
//! them the same way.

use std::borrow::Borrow;
use std::io::{self, IoSlice, Write};

use super::{Frame, HEADER_LEN, MAX_FRAME_PAYLOAD, ProtocolError, encode_header};

/// The most frames one [`write_frames`] call is given by a queue drain. Two
/// slices per frame stays far below every platform's `IOV_MAX` (1024).
pub const MAX_BATCH_FRAMES: usize = 64;

/// The most frame bytes (headers and payloads) a queue drain gathers before
/// it writes. One PTY read is at most 64 KiB, so a batch never holds back a
/// single large frame, and a drain that stops here writes at once.
pub const MAX_BATCH_BYTES: usize = 256 * 1024;

/// Writes `frames` in order, byte for byte as [`super::write_frame`] writes
/// each one, in as few vectored writes as the writer takes. A frame that
/// cannot be encoded ends the batch: the frames before it are written and
/// flushed, then its error returns, as a run of single writes would do.
pub fn write_frames<F: Borrow<Frame>>(
    writer: &mut impl Write,
    frames: &[F],
) -> Result<(), ProtocolError> {
    write_frames_with(writer, frames, None)
}

/// [`write_frames`] with every header at `version`: a host serving a peer that negotiated an
/// older protocol writes the shared broadcast frames at that peer's version, so the peer's
/// exact frame-version checks still pass and an older build keeps its session.
pub fn write_frames_at_version<F: Borrow<Frame>>(
    writer: &mut impl Write,
    frames: &[F],
    version: u16,
) -> Result<(), ProtocolError> {
    write_frames_with(writer, frames, Some(version))
}

fn encode_batch_header(
    frame: &Frame,
    version: Option<u16>,
) -> Result<[u8; HEADER_LEN], ProtocolError> {
    match version {
        Some(version) if version != frame.version => {
            let mut header = encode_header(frame, MAX_FRAME_PAYLOAD)?;
            if version == 0 {
                return Err(ProtocolError::InvalidVersion(version));
            }
            if let Some(slot) = header.get_mut(4..6) {
                slot.copy_from_slice(&version.to_le_bytes());
            }
            Ok(header)
        }
        _ => encode_header(frame, MAX_FRAME_PAYLOAD),
    }
}

fn write_frames_with<F: Borrow<Frame>>(
    writer: &mut impl Write,
    frames: &[F],
    version: Option<u16>,
) -> Result<(), ProtocolError> {
    if frames.is_empty() {
        writer.flush()?;
        return Ok(());
    }
    // Single-frame fast path (every `write_frame` call): avoids zero-initializing
    // the 4 KiB stack batch arrays (`headers[64]` + `slices[128]`).
    if let [single] = frames {
        let frame = single.borrow();
        let header = encode_batch_header(frame, version)?;
        if frame.payload.is_empty() {
            let mut slices = [IoSlice::new(&header)];
            write_all_vectored(writer, &mut slices, HEADER_LEN)?;
        } else {
            let mut slices = [IoSlice::new(&header), IoSlice::new(&frame.payload)];
            write_all_vectored(
                writer,
                &mut slices,
                HEADER_LEN.saturating_add(frame.payload.len()),
            )?;
        }
        writer.flush()?;
        return Ok(());
    }
    if frames.len() <= MAX_BATCH_FRAMES {
        let mut headers = [[0u8; HEADER_LEN]; MAX_BATCH_FRAMES];
        let mut header_count = 0usize;
        let mut failure = None;
        for frame in frames {
            match encode_batch_header(frame.borrow(), version) {
                Ok(header) => {
                    if let Some(slot) = headers.get_mut(header_count) {
                        *slot = header;
                        header_count = header_count.saturating_add(1);
                    }
                }
                Err(error) => {
                    failure = Some(error);
                    break;
                }
            }
        }
        let mut slices = [IoSlice::new(&[]); MAX_BATCH_FRAMES * 2];
        let mut slice_count = 0usize;
        let mut total_bytes = 0usize;
        for (header, frame) in headers.get(..header_count).unwrap_or_default().iter().zip(frames) {
            if let Some(slot) = slices.get_mut(slice_count) {
                *slot = IoSlice::new(header);
                slice_count = slice_count.saturating_add(1);
                total_bytes = total_bytes.saturating_add(HEADER_LEN);
            }
            let payload = &frame.borrow().payload;
            if !payload.is_empty()
                && let Some(slot) = slices.get_mut(slice_count)
            {
                *slot = IoSlice::new(payload);
                slice_count = slice_count.saturating_add(1);
                total_bytes = total_bytes.saturating_add(payload.len());
            }
        }
        if let Some(active) = slices.get_mut(..slice_count) {
            write_all_vectored(writer, active, total_bytes)?;
        }
        writer.flush()?;
        return match failure {
            Some(error) => Err(error),
            None => Ok(()),
        };
    }

    let mut headers: Vec<[u8; HEADER_LEN]> = Vec::with_capacity(frames.len());
    let mut failure = None;
    for frame in frames {
        match encode_batch_header(frame.borrow(), version) {
            Ok(header) => headers.push(header),
            Err(error) => {
                failure = Some(error);
                break;
            }
        }
    }
    let mut slices = Vec::with_capacity(headers.len().saturating_mul(2));
    let mut total_bytes = 0usize;
    for (header, frame) in headers.iter().zip(frames) {
        slices.push(IoSlice::new(header));
        total_bytes = total_bytes.saturating_add(HEADER_LEN);
        let payload = &frame.borrow().payload;
        if !payload.is_empty() {
            slices.push(IoSlice::new(payload));
            total_bytes = total_bytes.saturating_add(payload.len());
        }
    }
    write_all_vectored(writer, &mut slices, total_bytes)?;
    writer.flush()?;
    match failure {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

/// `write_all` over several buffers: retries `Interrupted`, resumes after a
/// short write, and fails with `WriteZero` when the writer takes nothing.
fn write_all_vectored(
    writer: &mut impl Write,
    slices: &mut [IoSlice<'_>],
    mut remaining: usize,
) -> io::Result<()> {
    let mut slices = slices;
    while !slices.is_empty() {
        match writer.write_vectored(slices) {
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "failed to write a whole terminal-host frame",
                ));
            }
            Ok(written) => {
                if written > remaining {
                    return Err(io::Error::other("a writer reported more bytes than it was given"));
                }
                remaining = remaining.saturating_sub(written);
                IoSlice::advance_slices(&mut slices, written);
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "frame_batch_tests.rs"]
mod tests;
