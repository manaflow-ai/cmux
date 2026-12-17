//! The repair data of a link's tunnel, for the app to log on its own device.
//!
//! The Rust core's own log reaches nobody on a phone unless the app runs with `CMUX_MOBILE_LOG`
//! ([`crate::init_logging`]). So the lines that say when the tunnel's repair data turns on, why,
//! and what it costs come here as values, and the app writes them to its log. Nothing here is
//! sent anywhere, and nothing is read per datagram: a note comes when the repair data turns on
//! or off and every 10 s while it stays on.

use std::sync::Arc;

use tokio::sync::Mutex;

use crate::LinkHandle;

/// One note: a turn of the repair data, or its counters while it stays on
/// (`cmux_mobile_link::RepairNote`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RepairLine {
    /// The repair data just turned on or off; false for the note while it stays on.
    pub turned: bool,
    pub on: bool,
    /// What turned it on: `resent` (segments sent again), `lost` or `gap` (datagrams missing on
    /// the way in); `clean` when it turned off. After it, in the same words the Mac's host
    /// logs: the resends taken back, and the delay window, bytes on the wire and segments
    /// waiting of the connection that waits most (`sending taken_back=0 window=4800 ...`).
    /// They ride in this field so the record keeps its shape.
    pub why: String,
    pub resent: u64,
    pub lost: u64,
    pub gaps: u64,
    /// The tunnel's counters now.
    pub turned_on: u64,
    pub rebuilt: u64,
    pub repair_bytes: u64,
    pub data_bytes: u64,
}

impl From<cmux_mobile_link::RepairNote> for RepairLine {
    fn from(note: cmux_mobile_link::RepairNote) -> Self {
        Self {
            turned: note.turned,
            on: note.on,
            why: format!(
                "{} taken_back={} window={} flight={} queued={}",
                note.why, note.taken_back, note.window, note.flight, note.queued
            ),
            resent: note.resent,
            lost: note.lost,
            gaps: note.gaps,
            turned_on: note.turned_on,
            rebuilt: note.rebuilt,
            repair_bytes: note.repair_bytes,
            data_bytes: note.data_bytes,
        }
    }
}

/// The notes of one link's tunnel, in order.
#[derive(uniffi::Object)]
pub struct RepairNotes {
    feed: Arc<Mutex<cmux_mobile_link::RepairFeed>>,
}

#[uniffi::export]
impl RepairNotes {
    /// The next note; nil once the tunnel is gone. One caller.
    pub async fn next(&self) -> Option<RepairLine> {
        let feed = Arc::clone(&self.feed);
        crate::on_runtime(async move { feed.lock().await.next().await }).await.map(Into::into)
    }
}

#[uniffi::export]
impl LinkHandle {
    /// The repair notes of this link's tunnel; nil for a link that has none (WebRTC).
    pub fn repair_notes(&self) -> Option<Arc<RepairNotes>> {
        let feed = self.link.repair_feed()?;
        Some(Arc::new(RepairNotes { feed: Arc::new(Mutex::new(feed)) }))
    }
}
