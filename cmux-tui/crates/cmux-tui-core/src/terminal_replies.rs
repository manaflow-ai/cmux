//! PTY replies from the authoritative parser, queued until it releases the terminal lock.

use std::sync::{Arc, Mutex, PoisonError};

pub(crate) fn queue(pending: Arc<Mutex<Vec<u8>>>) -> impl FnMut(&[u8]) + Send {
    move |reply| {
        // The renderer's pixel coordinates can disagree with the PTY's cell size.
        // Let applications probing for SGR pixels keep using SGR cells (1006).
        // Ghostty sends one complete mode report per callback. Only change the
        // reset reply, so a client that explicitly set 1016 can still query it.
        let reply = match reply {
            b"\x1b[?1016;2$y" => b"\x1b[?1016;0$y",
            other => other,
        };
        pending.lock().unwrap_or_else(PoisonError::into_inner).extend_from_slice(reply);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sgr_pixel_probe_keeps_neighboring_replies_in_order() {
        let pending = Arc::new(Mutex::new(Vec::new()));
        let mut write = queue(pending.clone());
        write(b"\x1b[?1006;1$y");
        write(b"\x1b[?1016;2$y");
        write(b"\x1b[6;16;8t");
        assert_eq!(*pending.lock().unwrap(), b"\x1b[?1006;1$y\x1b[?1016;0$y\x1b[6;16;8t");
    }

    #[test]
    fn sgr_pixel_probe_preserves_explicit_mode_and_unrelated_bytes() {
        let pending = Arc::new(Mutex::new(Vec::new()));
        let mut write = queue(pending.clone());
        for reply in [
            &b"\x1b[?1016;1$y"[..],
            b"\x1b[?1016;0$y",
            b"\x1b[?1006;2$y",
            b"\x1b[1016;2$y",
            b"\x1bPpayload\x1b[?1016;2$y\x1b\\",
        ] {
            write(reply);
            assert_eq!(std::mem::take(&mut *pending.lock().unwrap()), reply);
        }
    }
}
