//! `cmux live auto`: save router extracted to `cmux_tui_stores::live_auto`.
//!
//! Keeps only the `Mux` event-bus bridge (`resume`) in `cmux-tui-core`.

use std::path::Path;
use std::sync::{Arc, Weak};

use serde_json::Value;

pub use cmux_tui_stores::live_auto::*;

use crate::Mux;

/// At daemon start: keeps the bus to emit on, and watches again every
/// checkout this socket's daemon watched (rust-live may just have swapped
/// it), reporting the receipts that came while no daemon ran.
pub fn resume(mux: &Arc<Mux>, socket: &Path) {
    let weak: Weak<Mux> = Arc::downgrade(mux);
    let emit: Emit = Arc::new(move |payload: Value| {
        if let Some(mux) = weak.upgrade() {
            mux.emit(crate::MuxEvent::SwapDone(Arc::new(payload)));
        }
    });
    resume_with_emitter(socket, emit);
}
