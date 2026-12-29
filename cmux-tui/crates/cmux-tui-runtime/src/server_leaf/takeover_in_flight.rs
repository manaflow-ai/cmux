//! The connections the old owner sent the new one stay open here until the
//! new owner says it has them.
//!
//! On macOS a descriptor that is only in flight (its sender closed every copy
//! and the receiver has not taken it yet) can be reclaimed: any Unix socket
//! closed meanwhile anywhere runs the kernel's in-flight descriptor collector
//! (`unp_gc`), which scans only sockets that were in flight themselves, so it
//! does not find the descriptor in the side socket's buffer, takes it for an
//! unreachable cycle and flushes the socket: the new owner reads the end
//! with the request unread and the client sees its connection close
//! unanswered. The old owner closes many sockets at its shutdown, at the
//! moment it forwards. So it keeps a copy of each until the new owner
//! acknowledges it (one byte per descriptor on the side socket) or this
//! process exits; a new owner that does not acknowledge (an older build)
//! only makes the exit wait [`ACKED_WITHIN`].

use std::io::{Read as _, Write as _};
use std::os::unix::net::UnixStream;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::platform::transport;

/// What the new owner writes for each descriptor it received.
const ACK: u8 = b'k';

/// How long the old owner, before it exits, waits for the new owner to
/// acknowledge the descriptors it sent.
const ACKED_WITHIN: Duration = Duration::from_secs(1);

/// The old owner's copies of the descriptors it sent, and the side socket
/// the acknowledgements come back on.
#[derive(Default)]
pub struct InFlight {
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    acks: Option<UnixStream>,
    kept: Vec<Box<dyn transport::Stream>>,
}

impl InFlight {
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The listener went over `side`: acknowledgements come back on it.
    pub fn watch(&self, side: &UnixStream) {
        self.state().acks = side.try_clone().ok();
    }

    /// `stream` was sent: keep this copy open until it is acknowledged.
    pub fn keep(&self, stream: Box<dyn transport::Stream>) {
        self.state().kept.push(stream);
    }

    /// Before this owner exits: wait (bounded) until the new owner has every
    /// descriptor sent so far, then close the copies.
    pub fn settle(&self) {
        let mut state = self.state();
        let mut want = state.kept.len();
        let deadline = Instant::now().checked_add(ACKED_WITHIN).unwrap_or_else(Instant::now);
        if let Some(mut acks) = state.acks.as_ref() {
            let mut buffer = [0_u8; 64];
            while want > 0 {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() || acks.set_read_timeout(Some(left)).is_err() {
                    break;
                }
                match acks.read(buffer.get_mut(..want.min(64)).unwrap_or_default()) {
                    Ok(0) => break,
                    Ok(read) => {
                        let acked = buffer.get(..read).unwrap_or_default();
                        want =
                            want.saturating_sub(acked.iter().filter(|byte| **byte == ACK).count());
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(_) => break,
                }
            }
        }
        state.kept.clear();
    }
}

/// The new owner's half: say that one descriptor arrived.
pub fn acknowledge(mut side: &UnixStream) {
    let _ = side.write_all(&[ACK]);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settle_waits_for_each_acknowledgement_then_closes_the_copies() {
        let (old, new) = UnixStream::pair().unwrap();
        let in_flight = InFlight::default();
        in_flight.watch(&old);
        for _ in 0..3 {
            let (sent, _peer) = UnixStream::pair().unwrap();
            in_flight.keep(Box::new(sent));
        }
        let acker = std::thread::spawn(move || {
            for _ in 0..3 {
                std::thread::sleep(Duration::from_millis(5));
                acknowledge(&new);
            }
            new
        });
        let started = Instant::now();
        in_flight.settle();
        assert!(started.elapsed() < ACKED_WITHIN, "every descriptor was acknowledged");
        assert!(in_flight.state().kept.is_empty());
        drop(acker.join().unwrap());
    }

    #[test]
    fn settle_without_acknowledgements_is_bounded() {
        let (old, _new) = UnixStream::pair().unwrap();
        let in_flight = InFlight::default();
        in_flight.watch(&old);
        let (sent, _peer) = UnixStream::pair().unwrap();
        in_flight.keep(Box::new(sent));
        let started = Instant::now();
        in_flight.settle();
        assert!(started.elapsed() >= ACKED_WITHIN);
        assert!(in_flight.state().kept.is_empty());
    }
}
