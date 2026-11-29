//! Machines as link peers (docs/multi-machine-sessions.md, "Pairing").
//!
//! A phone and a machine pair the same way (`auth`, `pairing.rs`). What they
//! may do differs: a phone keeps today's lanes; a machine gets only the grants
//! the person gave it on this Mac. Grants are set by the app on this Mac (the
//! `devices` line), never by the peer, the hub or the registry.

use serde::{Deserialize, Serialize};

/// What kind of device proved its key.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PeerKind {
    /// A paired iPhone: today's lanes, unchanged.
    #[default]
    Phone,
    /// Another of the person's Macs.
    Mac,
    /// One of the person's Linux machines running hostd.
    Linux,
}

impl PeerKind {
    /// The `kind` of an `auth` request; absent is a phone (every phone app so far).
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "" | "phone" => Some(Self::Phone),
            "mac" => Some(Self::Mac),
            "linux" => Some(Self::Linux),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Phone => "phone",
            Self::Mac => "mac",
            Self::Linux => "linux",
        }
    }

    pub fn is_machine(self) -> bool {
        self != Self::Phone
    }
}

/// One thing a machine peer may do here.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Grant {
    /// See this machine's workspaces and chats; read files in chat roots. Never
    /// given at pairing: the person grants it (pairing alone opens only
    /// `echo`, `version` and `machine`, which say nothing about the person's work).
    View,
    /// Type into terminals, answer agents, open and close tabs (the phone's lanes).
    Control,
    /// Start agents and workspaces in listed folders (typed request, no commands).
    Run,
    /// Install a cmux build it sends, after this Mac verifies its signature.
    Install,
    /// Move a workspace in or out.
    Move,
}

impl Grant {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::View => "view",
            Self::Control => "control",
            Self::Run => "run",
            Self::Install => "install",
            Self::Move => "move",
        }
    }
}

/// The grants of a `devices` record, dropping words this hostd does not know
/// (a newer app's grant), so one new word never voids the whole trust list.
pub fn known_grants<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Vec<Grant>, D::Error> {
    let words = Vec::<String>::deserialize(deserializer)?;
    Ok(words
        .iter()
        .filter_map(|word| serde_json::from_value(serde_json::Value::from(word.as_str())).ok())
        .collect())
}

/// What a machine peer needs to open a service.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Need {
    /// Only to be paired: the service says nothing about the person's work.
    Paired,
    /// This grant, which the person gave it on this Mac.
    Grant(Grant),
}

/// What a machine peer needs to open `service`. `None`: the service is not
/// offered to machines at all (refused `not_offered` whatever it holds).
///
/// Phones never come here: their lanes are `policy.rs` and the service list
/// in `services.rs`, unchanged.
pub fn need_for(service: &str) -> Option<Need> {
    Some(match service {
        "echo" | "version" | "machine" => Need::Paired,
        "file" | "file-preview" | "needs-you" | "appearance" | "appearance-wallpaper" | "tabs" => {
            Need::Grant(Grant::View)
        }
        // `bundle` (`bundle.rs`) needs what `upload` needs; its `get` reads only what `file` reads
        // (the same shared roots, the same open checks).
        // Answering a pairing request waiting here (`pair_requests.rs`) is answering for the
        // person, as `acpmux` answers agents.
        "daemon" | "acpmux" | "chief" | "upload" | "bundle" | "browser" | "surface" | "localhost"
        | "pair-requests" => Need::Grant(Grant::Control),
        // Cloud chats ride the Mac's own Cloud session: a phone's lane only.
        _ => return None,
    })
}

/// Whether `grants` lets a paired machine open `service`.
pub fn allows(grants: &[Grant], service: &str) -> Result<(), &'static str> {
    match need_for(service) {
        Some(Need::Paired) => Ok(()),
        Some(Need::Grant(needed)) if grants.contains(&needed) => Ok(()),
        Some(Need::Grant(_)) => Err("not_granted"),
        None => Err("not_offered"),
    }
}

#[cfg(test)]
#[path = "peer_tests.rs"]
mod tests;
