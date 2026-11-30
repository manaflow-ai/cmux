//! The relay's batch framing: several frames in one WebSocket message, and the size check every
//! frame passes (split from `relay.rs`).

use super::*;

pub(super) fn relay_batch_encoded_len(frames: &[Bytes]) -> Option<usize> {
    frames.iter().try_fold(RELAY_BATCH_HEADER_BYTES, |total, frame| {
        total.checked_add(RELAY_BATCH_ENTRY_HEADER_BYTES)?.checked_add(frame.len())
    })
}

pub(super) fn encode_relay_batch(frames: &[Bytes]) -> Result<Bytes, LinkError> {
    if frames.is_empty() || frames.len() > MAX_RELAY_BATCH_FRAMES {
        return Err(LinkError::Protocol("relay batch has an invalid frame count".into()));
    }
    let encoded_len = relay_batch_encoded_len(frames)
        .filter(|size| *size <= MAX_RELAY_BATCH_BYTES)
        .ok_or_else(|| LinkError::Protocol("relay batch exceeds its carrier limit".into()))?;
    let mut encoded = Vec::with_capacity(encoded_len);
    encoded.extend_from_slice(&RELAY_BATCH_MAGIC);
    encoded.push(RELAY_BATCH_VERSION);
    encoded.push(frames.len() as u8);
    encoded.extend_from_slice(&[0, 0]);
    for frame in frames {
        let frame_len = u32::try_from(frame.len())
            .map_err(|_| LinkError::Protocol("relay batch frame length overflowed".into()))?;
        encoded.extend_from_slice(&frame_len.to_be_bytes());
        encoded.extend_from_slice(frame);
    }
    Ok(Bytes::from(encoded))
}

pub(super) fn decode_relay_batch(
    encoded: Bytes,
    maximum: usize,
) -> Result<VecDeque<Bytes>, LinkError> {
    if encoded.len() < RELAY_BATCH_HEADER_BYTES
        || encoded[..4] != RELAY_BATCH_MAGIC
        || encoded[4] != RELAY_BATCH_VERSION
        || encoded[6..8] != [0, 0]
    {
        return Err(LinkError::Protocol("relay batch header is invalid".into()));
    }
    let count = usize::from(encoded[5]);
    if count == 0 || count > MAX_RELAY_BATCH_FRAMES {
        return Err(LinkError::Protocol("relay batch has an invalid frame count".into()));
    }
    let mut frames = VecDeque::with_capacity(count);
    let mut offset = RELAY_BATCH_HEADER_BYTES;
    for _ in 0..count {
        let length_end = offset
            .checked_add(RELAY_BATCH_ENTRY_HEADER_BYTES)
            .filter(|end| *end <= encoded.len())
            .ok_or_else(|| LinkError::Protocol("relay batch is truncated".into()))?;
        let length = u32::from_be_bytes(encoded[offset..length_end].try_into().unwrap()) as usize;
        if length == 0 || length > maximum {
            return Err(LinkError::FrameTooLarge { actual: length, maximum });
        }
        let frame_end = length_end
            .checked_add(length)
            .filter(|end| *end <= encoded.len())
            .ok_or_else(|| LinkError::Protocol("relay batch frame is truncated".into()))?;
        frames.push_back(encoded.slice(length_end..frame_end));
        offset = frame_end;
    }
    if offset != encoded.len() {
        return Err(LinkError::Protocol("relay batch has trailing bytes".into()));
    }
    Ok(frames)
}

pub(super) fn ensure_relay_frame_size(actual: usize, maximum: usize) -> Result<(), LinkError> {
    if actual > maximum { Err(LinkError::FrameTooLarge { actual, maximum }) } else { Ok(()) }
}
