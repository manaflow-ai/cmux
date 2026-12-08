//! What a terminal host connection tells the daemon's clipboard-read broker (`server/clipboard_read.rs`):
//! a read it asks about, or one it withdraws. The surface's host reader (`surface/clipboard_read.rs`) builds
//! these, so they live outside the connection layer (RFD 0174 slice 5 step 4).

use ghostty_vt::ClipboardLocation;

use crate::SurfaceId;

/// Answers one host read: `Some(text)` grants it, `None` refuses it. True
/// when the answer reached the host.
pub(crate) type CompleteRead = Box<dyn FnOnce(Option<Vec<u8>>) -> bool + Send>;

/// One read a host asks about.
pub(crate) struct HostRead {
    pub(crate) surface: SurfaceId,
    /// The terminal's public id; a read without one is refused.
    pub(crate) terminal: Option<String>,
    pub(crate) token: u64,
    pub(crate) location: ClipboardLocation,
    pub(crate) complete: CompleteRead,
}

/// What a host connection tells the broker. It runs on that connection's
/// frame reader thread and never blocks on a frontend.
pub(crate) enum HostSignal {
    Request(HostRead),
    /// The host refused the read itself (timeout, terminal end) or its
    /// connection ended: withdraw the question, do not answer it.
    Cancel {
        surface: SurfaceId,
        token: u64,
    },
}
