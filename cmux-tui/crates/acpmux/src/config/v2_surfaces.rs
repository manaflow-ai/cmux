//! The opt-in `acpmux.v2` surfaces (moved from `config.rs`, unchanged).

use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashSet};

pub const V2_SURFACES: [&str; 5] = ["books", "list", "chat", "peers", "start"];

/// The opt-in v2 surfaces. Unknown names are intentionally ignored so a newer
/// config remains readable by an older daemon.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(transparent)]
pub struct V2Surfaces(pub Vec<String>);

impl V2Surfaces {
    pub fn enabled(&self) -> BTreeSet<&str> {
        let mut known = BTreeSet::new();
        for name in &self.0 {
            if V2_SURFACES.contains(&name.as_str()) {
                known.insert(name.as_str());
            } else {
                log_unknown_surface(name);
            }
        }
        // `start` is the opt-in for the actor service: it turns on chat routing and the books.
        if known.contains("start") {
            known.insert("chat");
        }
        if known.contains("chat") {
            known.insert("books");
        }
        known
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

fn log_unknown_surface(name: &str) {
    static SEEN: std::sync::OnceLock<std::sync::Mutex<HashSet<String>>> =
        std::sync::OnceLock::new();
    let seen = SEEN.get_or_init(|| std::sync::Mutex::new(HashSet::new()));
    if let Ok(mut names) = seen.lock()
        && names.insert(name.to_owned())
    {
        tracing::warn!(surface = name, "ignoring unknown acpmux.v2 surface");
    }
}
