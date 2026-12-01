//! The access requests this daemon keeps for a Cloud machine's agents (`access-request-v1`).
//! The verbs that make, list, read and answer them are in
//! `server/agent_transfer/access_requests.rs`; the store sits below `server` so `Mux`
//! (`Mux.access_requests`) names no server type (RFD 0174 slice 5, breaking cmux-tui-core's
//! cycle at `server`).

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::Instant;

use zeroize::Zeroizing;

/// The requests this daemon keeps.
#[derive(Default)]
pub(crate) struct AccessRequests {
    pub(crate) requests: Mutex<BTreeMap<String, Request>>,
}

pub(crate) struct Request {
    pub(crate) kind: &'static str,
    /// A file request's path on the Mac.
    pub(crate) path: Option<String>,
    /// A secret request's name.
    pub(crate) name: Option<String>,
    pub(crate) session: Option<String>,
    pub(crate) reason: Option<String>,
    /// The asker's capability to read a secret's value: answered to the
    /// `access-request` call only, never listed.
    pub(crate) read_token: Zeroizing<String>,
    pub(crate) made: Instant,
    /// When it was answered, and how.
    pub(crate) answer: Option<(Instant, Answer)>,
}

pub(crate) enum Answer {
    Delivered(String),
    /// A secret the person shared, until its first status read takes it
    /// (then None). Wiped from memory when taken or forgotten.
    Secret(Option<Zeroizing<String>>),
    Denied(Option<String>),
}
