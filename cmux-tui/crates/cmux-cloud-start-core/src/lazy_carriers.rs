//! When a Cloud machine's carrier starts (its `cmux carrier serve` and its daemon dial): at the list read, or on first
//! use. Part B of "one supervisor, carriers start lazily (on first use)"; Part A (one supervisor) is cmux#66520.
//!
//! Lazy (`CMUX_CLOUD_LAZY_CARRIERS=1`, default off until tested on real machines): a machine that only came in with
//! the list waits, and a record that turns running leaves it waiting; an attach or an explicit connect (opening a
//! workspace or terminal, a click, a start's or move's wait) ends the wait and connects. A create's or a claim's
//! machine connects at once. Off: every machine connects when added, as before.
//!
//! Before #66520, Leo's NIGHTLY ran 417 carrier processes for 209 machines (load 623); lazy, a list of 200 machines
//! starts 0 carriers until one is used.

use serde::{Deserialize, Serialize};

/// Why the app asks.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Event {
    /// A machine came in with the list read.
    Listed,
    /// A machine the person created or claimed now.
    Created,
    /// The record's edge asks to connect or retry (it turned running, or resumed).
    Edge,
    /// An attach or an explicit connect.
    Used,
}

/// The facts the app reads for one machine.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub event: Event,
    /// The machine waits for its first use now.
    #[serde(default)]
    pub waiting: bool,
    /// `CMUX_CLOUD_LAZY_CARRIERS` as set, if it is.
    #[serde(default)]
    pub lazy_env: Option<String>,
}

/// What the app does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    /// Connect (start the carrier serve and dial) now.
    pub connect: bool,
    /// The machine waits for its first use after this.
    pub waiting: bool,
}

/// Whether `CMUX_CLOUD_LAZY_CARRIERS` turns lazy start on (`1`, `on`, `true`, `yes`).
pub fn enabled(lazy_env: Option<&str>) -> bool {
    lazy_env
        .map(|value| {
            matches!(value.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true" | "yes")
        })
        .unwrap_or(false)
}

pub fn answer(request: &Request) -> Answer {
    match request.event {
        Event::Listed if enabled(request.lazy_env.as_deref()) => {
            Answer { connect: false, waiting: true }
        }
        Event::Listed | Event::Created | Event::Used => Answer { connect: true, waiting: false },
        Event::Edge => Answer { connect: !request.waiting, waiting: request.waiting },
    }
}

#[cfg(test)]
#[path = "lazy_carriers_tests.rs"]
mod tests;
