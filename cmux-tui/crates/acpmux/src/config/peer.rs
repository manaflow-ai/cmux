//! `peers` in config.json: the remote daemons this daemon mirrors.

use serde::{Deserialize, Serialize};

/// A remote acpmux daemon this daemon mirrors. Sessions there appear here as
/// `<peer>/<name>` and every request is forwarded.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PeerConfig {
    pub url: String,
    /// Optional encrypted route. Tokens and application authorization are unchanged.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wireguard: Option<crate::wireguard::StaticPeer>,
    /// `linkHost`: the paired install (`inst_...`) this machine's cmux link reaches the peer
    /// at, for the link's `acpmux` service (`peer_carriers.rs`). Unset, the link's pairing
    /// whose key is `wireguard.publicKey` is used, when it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    /// The peer daemon's peer token (`server/peer_auth.rs`), for a `ws://`
    /// or `wss://` peer; an `ssh://` peer reads it over ssh at each connect.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_token: Option<String>,
    /// `vmBoundary`: this caller lets the peer run its remote chains' Claude
    /// Code without the platform sandbox, the VM being the boundary
    /// (`hub/vm_boundary.rs`). Never set by `peer_add`: a fleet tool writes it
    /// for a VM its registry says is a dedicated agent VM, and a Cloud link's
    /// lease carries it when the Cloud API said the caller owns that VM.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub vm_boundary: bool,
    /// `githubBroker`: this Mac lends the peer its `gh` login for the broker's fixed actions
    /// (`github_broker.rs`). Add Machine (`acpmux host enroll`) sets it for the person's own
    /// machine; a plain `peer_add` and a Cloud lease never do.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub github_broker: bool,
    /// `paused`: the person is not maintaining this machine for now (its lanes are on a break).
    /// The peer stays saved, with its chats' last-known rows, but this daemon never dials it and
    /// closes a link that is up: no use wakes it, only clearing the flag (a config reload, no
    /// restart). Unlike an unused peer, which dials when something asks, a paused one does not.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub paused: bool,
    /// `group`: `"own"` or `"agent"`, where the person put this machine in their machine
    /// pickers. Wins over what acpmux derives (`hub/agent_vm.rs` `group_of`); unset, nothing
    /// is overridden. Edit config.json, or `acpmux machine group NAME own|agent`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
}

impl PeerConfig {
    /// Whether this config names a route of its own (`wireguard` or `linkHost`). Such a peer
    /// never gets an overlay path found for it (`peer_overlay.rs`), whatever runs.
    pub fn names_route(&self) -> bool {
        self.wireguard.is_some() || self.link_host.is_some()
    }
}
