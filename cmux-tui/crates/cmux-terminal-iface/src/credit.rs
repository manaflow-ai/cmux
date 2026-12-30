//! The one credit and offset rule (`dataPlane.credit`, `dataPlane.continuity`).
//!
//! Each direction of a channel has one [`SendWindow`] at the sender and one
//! [`ReceiveWindow`] at the receiver, both starting at the open answer's
//! `window_bytes`. The receiver grants credit as it consumes, so bytes in
//! flight plus bytes received and not yet consumed never pass the window.

use crate::error::BackendError;
use crate::frames::{Direction, FrameBody, Lost};

/// The sender's side: never sends past the granted credit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendWindow {
    window: u32,
    offset: u64,
    limit: u64,
}

impl SendWindow {
    /// A new channel: offset 0, `window_bytes` of credit.
    pub fn new(window_bytes: u32) -> Self {
        Self::resume_at(0, window_bytes)
    }

    /// A resumed terminal: its offsets continue from `offset`.
    pub fn resume_at(offset: u64, window_bytes: u32) -> Self {
        Self { window: window_bytes, offset, limit: offset.saturating_add(u64::from(window_bytes)) }
    }

    /// The running byte total sent so far.
    #[inline]
    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// Bytes that may be sent now.
    #[inline]
    pub fn available(&self) -> u64 {
        self.limit.saturating_sub(self.offset)
    }

    /// Takes credit for `bytes` and answers the data frame to send. More
    /// than [`Self::available`] is `unavailable` (retryable after credit);
    /// nothing is taken then.
    #[inline]
    pub fn send(&mut self, bytes: Vec<u8>) -> Result<FrameBody, BackendError> {
        let len = bytes.len() as u64;
        if len > self.available() {
            return Err(BackendError::Unavailable {
                reason: format!("{len} bytes exceed the {} bytes of credit", self.available()),
                retryable: true,
            });
        }
        self.offset = self.offset.saturating_add(len);
        Ok(FrameBody::Data { offset: self.offset, bytes })
    }

    /// A credit frame from the receiver. Credit that would let more than
    /// one window be in flight is a protocol violation: the answer is the
    /// `lost` that ends the channel, and nothing is granted.
    #[inline]
    pub fn grant(&mut self, bytes: u32) -> Result<(), Lost> {
        let limit = self.limit.checked_add(u64::from(bytes));
        match limit {
            Some(limit) if limit.saturating_sub(self.offset) <= u64::from(self.window) => {
                self.limit = limit;
                Ok(())
            }
            _ => Err(Lost::new("credit", false)),
        }
    }
}

/// The receiver's side: checks continuity and credit, and grants credit as
/// it consumes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiveWindow {
    window: u32,
    /// Running byte total received.
    offset: u64,
    /// Running byte total the receiver has consumed (at most `offset`).
    consumed: u64,
    /// Running byte total the sender may reach.
    limit: u64,
}

impl ReceiveWindow {
    pub fn new(window_bytes: u32) -> Self {
        Self::resume_at(0, window_bytes)
    }

    /// A resumed terminal: data continues from `offset`.
    pub fn resume_at(offset: u64, window_bytes: u32) -> Self {
        Self {
            window: window_bytes,
            offset,
            consumed: offset,
            limit: offset.saturating_add(u64::from(window_bytes)),
        }
    }

    /// The running byte total received so far.
    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// Checks one data frame. A gap, an overlap or data past the credit ends
    /// the channel: the answer is the `lost` to send, never retryable.
    #[inline]
    pub fn receive(&mut self, offset: u64, len: usize) -> Result<(), Lost> {
        let Some(expected) = self.offset.checked_add(len as u64) else {
            return Err(Lost::new("credit", false));
        };
        if offset < expected {
            return Err(Lost::new("overlap", false));
        }
        if offset > expected {
            return Err(Lost::new("gap", false));
        }
        if expected > self.limit {
            return Err(Lost::new("credit", false));
        }
        self.offset = expected;
        Ok(())
    }

    /// The receiver consumed `bytes` more; answers the credit frame to send
    /// (`None` when nothing new is granted). Consuming more than was received
    /// is `invalid`.
    #[inline]
    pub fn consume(
        &mut self,
        direction: Direction,
        bytes: u64,
    ) -> Result<Option<FrameBody>, BackendError> {
        let consumed = self.consumed.saturating_add(bytes);
        if consumed > self.offset {
            return Err(BackendError::invalid("consumed more bytes than were received"));
        }
        self.consumed = consumed;
        let limit = consumed.saturating_add(u64::from(self.window));
        let grant = limit.saturating_sub(self.limit);
        if grant == 0 {
            return Ok(None);
        }
        self.limit = limit;
        // The window is at most 1 MiB, so one grant always fits in u32.
        let bytes = u32::try_from(grant).unwrap_or(u32::MAX);
        Ok(Some(FrameBody::Credit { direction, bytes }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn send_and_receive_window_credit_and_continuity() {
        let mut sw = SendWindow::new(64);
        assert_eq!(sw.offset(), 0);
        assert_eq!(sw.available(), 64);

        let frame = sw.send(vec![b'a'; 40]).expect("send 40");
        assert_eq!(frame, FrameBody::Data { offset: 40, bytes: vec![b'a'; 40] });
        assert_eq!(sw.available(), 24);
        assert!(matches!(
            sw.send(vec![b'b'; 25]),
            Err(BackendError::Unavailable { retryable: true, .. })
        ));
        assert_eq!(sw.offset(), 40);

        // Grant within window succeeds; granting past window fails as non-retryable Lost("credit")
        assert!(sw.grant(40).is_ok());
        assert_eq!(sw.available(), 64);
        let lost = sw.grant(1).unwrap_err();
        assert_eq!(lost, Lost::new("credit", false));

        // ReceiveWindow continuity & consume
        let mut rw = ReceiveWindow::new(64);
        assert!(rw.receive(40, 40).is_ok());
        assert_eq!(rw.offset(), 40);
        assert_eq!(rw.receive(39, 1).unwrap_err(), Lost::new("overlap", false));
        assert_eq!(rw.receive(42, 1).unwrap_err(), Lost::new("gap", false));
        assert_eq!(rw.receive(65, 25).unwrap_err(), Lost::new("credit", false));

        assert!(rw.consume(Direction::Out, 41).is_err());
        assert_eq!(rw.consume(Direction::Out, 0).expect("zero"), None);
        assert_eq!(
            rw.consume(Direction::Out, 40).expect("consume"),
            Some(FrameBody::Credit { direction: Direction::Out, bytes: 40 })
        );
    }

    #[test]
    fn resume_at_high_offset_handles_overflow_without_panicking() {
        let mut sw = SendWindow::resume_at(u64::MAX - 10, 64);
        assert_eq!(sw.available(), 10);
        assert!(sw.grant(1).is_err());

        let mut rw = ReceiveWindow::resume_at(u64::MAX - 5, 64);
        assert_eq!(rw.receive(u64::MAX, 10).unwrap_err(), Lost::new("credit", false));
    }
}
