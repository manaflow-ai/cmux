//! Agent-to-agent message policy, release, SQLite store, and unsend logic.

use std::time::{SystemTime, UNIX_EPOCH};

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

pub mod agent_message_policy;
pub mod agent_message_release;
pub mod agent_message_store;
pub mod agent_message_unsend;
