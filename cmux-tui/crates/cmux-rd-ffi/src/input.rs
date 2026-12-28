//! The viewer's input channel in safe Rust: events in, `Input` datagrams out,
//! `InputAck` datagrams in. Wraps `cmux_rd_core::input::InputSender` (repeat
//! until acknowledged, exactly once at the host) and adds the resend timer:
//! every `resend_us` the window from the oldest unacknowledged event goes out
//! again, so a lost last event (a key release) repeats without new input, and
//! lost older events repeat while new input keeps flowing. The C ABI in
//! `input_ffi.rs` is a thin shell over this type.

use cmux_rd_core::input::InputSender;
use cmux_rd_proto::{
    DatagramHeader, DatagramKind, DecodeError, HEADER_LEN, InputEvent, STREAM_DATAGRAM,
};

use crate::receiver::{Carrier, ReceiverError};

/// Viewer input state for one session.
#[derive(Debug)]
pub struct InputChannel {
    carrier: Carrier,
    resend_us: u64,
    sender: InputSender,
    /// When the window from the oldest event last went out.
    last_repeat_us: u64,
}

impl InputChannel {
    /// `resend_us`: how long unacknowledged events wait before they go out
    /// again when no new input arrives (about one RTT; at least 1).
    pub fn new(carrier: Carrier, resend_us: u64) -> Self {
        Self { carrier, resend_us: resend_us.max(1), sender: InputSender::new(), last_repeat_us: 0 }
    }

    /// Queues an event and returns its sequence number. The next
    /// [`Self::packet`] call sends it.
    pub fn push(&mut self, event: InputEvent) -> u32 {
        self.sender.push(event)
    }

    /// Applies an `InputAck` datagram from the host (header included, as the
    /// receiver hands it out). On the stream carrier pass the datagram without
    /// its stream frame prefix (the receiver already removed it).
    pub fn on_ack(&mut self, datagram: &[u8]) -> Result<(), ReceiverError> {
        let (header, payload) = DatagramHeader::decode(datagram).map_err(ReceiverError::Invalid)?;
        let applied: [u8; 4] = match (header.kind, payload.try_into()) {
            (DatagramKind::InputAck, Ok(bytes)) => bytes,
            _ => return Err(ReceiverError::Invalid(DecodeError::Invalid("input ack"))),
        };
        self.sender.ack(u32::from_le_bytes(applied));
        Ok(())
    }

    /// When [`Self::packet`] must run next: `Some(0)` when an event was never
    /// sent, the repeat time while sent events wait for an acknowledgement,
    /// `None` when nothing is queued.
    pub fn next_deadline_us(&self) -> Option<u64> {
        if self.sender.has_unsent() {
            Some(0)
        } else if self.sender.is_empty() {
            None
        } else {
            Some(self.repeat_at())
        }
    }

    fn repeat_at(&self) -> u64 {
        self.last_repeat_us.saturating_add(self.resend_us)
    }

    /// The next `Input` datagram (stream-framed on the stream carrier), or
    /// `None` when nothing is due. Call again until it returns `None`: one
    /// datagram holds at most `MAX_PACKET_PAYLOAD` bytes of events. A due
    /// repeat of the oldest window goes first, then never-sent events.
    pub fn packet(&mut self, now_us: u64) -> Option<Vec<u8>> {
        let packet = if self.sender.oldest_was_sent() && self.repeat_at() <= now_us {
            self.last_repeat_us = now_us;
            self.sender.repeat_packet()?
        } else if self.sender.has_unsent() {
            // A packet that starts at the oldest event repeats it too.
            let starts_at_oldest = !self.sender.oldest_was_sent();
            let packet = self.sender.packet()?;
            if starts_at_oldest {
                self.last_repeat_us = now_us;
            }
            packet
        } else {
            return None;
        };
        let payload = packet.encode();
        let datagram_len = HEADER_LEN + payload.len();
        let header = DatagramHeader {
            flags: 0,
            kind: DatagramKind::Input,
            stream: 0,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        };
        Some(match self.carrier {
            Carrier::Datagram => {
                let mut datagram = Vec::with_capacity(datagram_len);
                header.encode_into(&mut datagram);
                datagram.extend_from_slice(&payload);
                datagram
            }
            Carrier::Stream => {
                // An input datagram is far below the stream frame limit.
                let mut out = Vec::with_capacity(5 + datagram_len);
                out.push(STREAM_DATAGRAM);
                out.extend_from_slice(&(datagram_len as u32).to_le_bytes());
                header.encode_into(&mut out);
                out.extend_from_slice(&payload);
                out
            }
        })
    }
}
