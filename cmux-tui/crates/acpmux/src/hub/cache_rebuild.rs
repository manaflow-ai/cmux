//! Part of `Hub`; see `hub/mod.rs`. Stamps a turn's cache rebuild fields on its `turn_result`; the
//! rule and its state live in base (`cache_rebuild.rs`, RFD 0280) and are re-exported here.

use serde_json::{Map, Value};

pub use crate::cache_rebuild::*;

use super::Session;

/// `rebuild_fields` for `session`'s turn: adds them to `msg` and keeps the state on its meta.
pub(super) fn add_cache_rebuild(session: &Session, msg: &mut Map<String, Value>) {
    let now_ms = crate::store::now_ms();
    let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
    let (fields, next) = rebuild_fields(msg, now_ms, meta.cache_rebuild);
    msg.remove(CALLS_FIELD);
    meta.cache_rebuild = next;
    drop(meta);
    msg.extend(fields);
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "cache_rebuild_tests.rs"]
mod tests;
