//! Incremental decoder for nonblocking or callback-driven terminal-host streams.

use super::{Frame, HEADER_LEN, Header, MAX_FRAME_PAYLOAD, ProtocolError, parse_header};

/// Incremental decoder for nonblocking or callback-driven stream readers.
/// It parses and validates the header before retaining any payload bytes, so
/// an advertised oversized frame cannot force a correspondingly large
/// allocation.
pub struct FrameDecoder {
    header_buf: [u8; HEADER_LEN],
    header_len: usize,
    pending_header: Option<Header>,
    payload: Vec<u8>,
    max_payload: usize,
    failed: bool,
}

impl FrameDecoder {
    pub fn new(max_payload: usize) -> Self {
        Self {
            header_buf: [0u8; HEADER_LEN],
            header_len: 0,
            pending_header: None,
            payload: Vec::new(),
            max_payload: max_payload.min(MAX_FRAME_PAYLOAD),
            failed: false,
        }
    }

    pub fn push(&mut self, mut input: &[u8]) -> Result<Vec<Frame>, ProtocolError> {
        if self.failed {
            return Err(ProtocolError::DecoderFailed);
        }
        let result = self.push_inner(&mut input);
        if result.is_err() {
            self.failed = true;
        }
        result
    }

    fn push_inner(&mut self, input: &mut &[u8]) -> Result<Vec<Frame>, ProtocolError> {
        let mut frames = Vec::new();
        loop {
            // Fast path: no buffered bytes; decode whole frames directly out of `input`
            // without an intermediate staging buffer or post-parse header `drain()`.
            if self.header_len == 0 && self.pending_header.is_none() {
                if input.is_empty() {
                    break;
                }
                if input.len() >= HEADER_LEN {
                    let header = parse_header(input, self.max_payload)?;
                    let total = HEADER_LEN.saturating_add(header.payload_len);
                    if input.len() >= total {
                        let payload = input.get(HEADER_LEN..total).unwrap_or_default().to_vec();
                        *input = input.get(total..).unwrap_or_default();
                        frames.push(Frame {
                            version: header.version,
                            kind: header.kind,
                            flags: header.flags,
                            request_id: header.request_id,
                            sequence: header.sequence,
                            payload,
                        });
                        continue;
                    }
                    let partial = input.get(HEADER_LEN..).unwrap_or_default();
                    let mut payload = Vec::with_capacity(header.payload_len);
                    payload.extend_from_slice(partial);
                    self.header_len = HEADER_LEN;
                    self.pending_header = Some(header);
                    self.payload = payload;
                    *input = &[];
                    break;
                }
                let take = input.len();
                if let Some(dst) = self.header_buf.get_mut(..take) {
                    dst.copy_from_slice(input);
                    self.header_len = take;
                }
                *input = &[];
                break;
            }

            if self.pending_header.is_none() {
                if input.is_empty() {
                    break;
                }
                let need = HEADER_LEN.saturating_sub(self.header_len);
                let take = need.min(input.len());
                let next_len = self.header_len.saturating_add(take);
                if let Some((taken, rest)) = input.split_at_checked(take)
                    && let Some(dst) = self.header_buf.get_mut(self.header_len..next_len)
                {
                    dst.copy_from_slice(taken);
                    self.header_len = next_len;
                    *input = rest;
                }
                if self.header_len < HEADER_LEN {
                    break;
                }
                let header = parse_header(&self.header_buf, self.max_payload)?;
                self.pending_header = Some(header);
                if header.payload_len > 0 {
                    self.payload = Vec::with_capacity(header.payload_len);
                }
            }

            let Some(header) = self.pending_header else {
                break;
            };
            let need = header.payload_len.saturating_sub(self.payload.len());
            if need > 0 {
                if input.is_empty() {
                    break;
                }
                let take = need.min(input.len());
                if let Some((taken, rest)) = input.split_at_checked(take) {
                    self.payload.extend_from_slice(taken);
                    *input = rest;
                }
                if self.payload.len() < header.payload_len {
                    break;
                }
            }

            let payload = std::mem::take(&mut self.payload);
            self.header_len = 0;
            self.pending_header = None;
            frames.push(Frame {
                version: header.version,
                kind: header.kind,
                flags: header.flags,
                request_id: header.request_id,
                sequence: header.sequence,
                payload,
            });
        }
        Ok(frames)
    }

    pub fn finish(&self) -> Result<(), ProtocolError> {
        if self.failed {
            return Err(ProtocolError::DecoderFailed);
        }
        if self.header_len == 0 && self.pending_header.is_none() {
            return Ok(());
        }
        Err(ProtocolError::Truncated {
            expected: self
                .pending_header
                .map_or(HEADER_LEN, |h| HEADER_LEN.saturating_add(h.payload_len)),
            actual: self.buffered_len(),
        })
    }

    pub fn buffered_len(&self) -> usize {
        self.header_len.saturating_add(self.payload.len())
    }
}
