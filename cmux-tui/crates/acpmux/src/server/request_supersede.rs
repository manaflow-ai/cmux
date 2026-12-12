//! Requests a newer request of the same key makes moot, taken out of their connection's work
//! budget as the newer one is read.
//!
//! A client names each spec of a chat window with a generation (`_acpmux/chats_window {window,
//! gen}`, `chat_windows.rs`), and acpmux keeps only the newest: an older open or close that runs
//! later answers `stale`. But an older one still waiting held its work slot (`REQUEST_WORK_LIMIT`)
//! until it ran, and each ran a whole scan of the index first, one at a time per connection. The
//! app's chats palette asks once per keystroke over one connection: with a slow index the asks
//! queued behind each other's scans, the next were refused `connection.busy` (262 of 287 in a probe
//! of the live daemon, #76735), and the newest answer came 106 s late.
//!
//! Now a request of a key here, read on a connection, takes every request of its key on that
//! connection with an older generation out of the connection's requests in flight
//! (`in_flight.rs` [`InFlight::supersede`]), in order, before its own slot is taken: the older
//! one's slot is free at once, its task is dropped as a cancel drops it, and it is answered now
//! with the `stale` answer it would have given had it run. A request with no generation (an older
//! client) supersedes nothing and is never superseded. An equal generation is a resend of the same
//! spec (a client that lost a diff asks again): both run.
//!
//! These are every request method of the daemon whose newer request supersedes an older one of
//! the same key: the only ones that carry a generation of a key.
//!
//! [`InFlight::supersede`]: super::in_flight::InFlight::supersede

use serde_json::{Value, json};

/// What a request supersedes, and what it answers when a newer one supersedes it.
#[derive(Debug, Clone)]
pub(crate) struct Supersede {
    /// Its method's family and the key within it (a window's name).
    pub key: String,
    pub generation: u64,
    /// Its answer when superseded: what it answers when it runs after the newer one.
    pub answer: Value,
}

/// The key and generation of a request of `method` with `params` that supersedes the older ones
/// of its key, and is superseded by newer ones. None for every other request.
pub(crate) fn of(method: &str, params: Option<&Value>) -> Option<Supersede> {
    let opens = match method {
        "_acpmux/chats_window" => true,
        "_acpmux/chats_window_close" => false,
        _ => return None,
    };
    let params = params?;
    let window = params.get("window")?.as_str()?;
    let generation = params.get("gen")?.as_u64()?;
    // The answers `chat_windows::open` and `close` give an older generation.
    let answer = if opens {
        json!({"window": window, "gen": generation, "stale": true})
    } else {
        json!({"window": window, "closed": false, "stale": true})
    };
    Some(Supersede { key: format!("_acpmux/chats_window\u{0}{window}"), generation, answer })
}

impl Supersede {
    /// Whether a request of `self` makes `older` moot: same key, an older generation.
    pub(crate) fn supersedes(&self, older: &Supersede) -> bool {
        older.key == self.key && older.generation < self.generation
    }
}

#[cfg(test)]
#[path = "request_supersede_tests.rs"]
mod tests;
