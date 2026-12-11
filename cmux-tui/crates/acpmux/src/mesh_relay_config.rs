//! `meshRelay` in config.json: the mesh hub over HTTPS (`mesh_http.rs`) and who may run
//! lifecycle controls through it.

use serde::{Deserialize, Serialize};

/// `meshRelay` in config.json.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeshRelayConfig {
    /// The hub's origin, `https://` (`http://` only for a loopback address).
    pub url: String,
    /// The program that prints a cmux access token, and its own arguments.
    #[serde(default)]
    pub token_command: Vec<String>,
    /// Team-scoped addresses and inboxes (`@member/agent`, `@team/role`). On wherever a hub is
    /// configured; `"teamMessaging": false` turns them off (Leo, 2026-10-29: "can this be a proper
    /// feat inside acpmux/the multiplayer and team situation?").
    #[serde(default = "team_messaging_on", skip_serializing_if = "is_on")]
    pub team_messaging: bool,
    /// Read the joined machine credential from the owner-only store.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credential: Option<String>,
    /// Senders whose authenticated mesh messages may run lifecycle controls here. An empty
    /// list is fail-closed. `host join` writes one [`MeshControlFrom::same_user`] entry; any
    /// other sender the machine owner opts in by its daemon id.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub control_from: Vec<MeshControlFrom>,
    /// While the hub is down, a send the hub provably never took goes straight to its machine's
    /// daemon over the hub carrier, and this daemon takes such sends from the person's other
    /// machines (`server/mesh_direct.rs`, RFD 0086). Off unless `"directSend": true`: new
    /// security policy, so never on by default (Leo, TBD d-a6cc56afd2: "Yes, behind a switch,
    /// only machines in your mesh book").
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub direct_send: bool,
}

/// An owner-configured control sender: one daemon by its hub-stamped id (`daemonId`), or every
/// daemon the hub stamps with this machine's own person (`sameUser`, the person recorded at
/// `host join`). Claimed session, name and host fields are never authority, and only listed ops
/// are granted.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeshControlFrom {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub daemon_id: String,
    /// Any daemon whose hub-stamped `from.user` is this machine's own person (Tailscale's
    /// `autogroup:self`): "allow access for any user that is authenticated as the same user as
    /// the source". A machine with no recorded person grants nothing through it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub same_user: bool,
    /// Omitted means all three lifecycle operations; an explicit empty list grants nothing.
    #[serde(default = "lifecycle_ops")]
    pub ops: Vec<String>,
    /// The widest permission policy a control through this entry runs under here. Omitted means
    /// `ask`: a start settles into asking mode as a remote start does, and one asking for more is
    /// held to this. `approve-all` makes the sender this machine's owner for the control, as the
    /// owner's own daemon over the peer token is (cmux#50026): its start runs in the policy it
    /// names. `host join` writes it on the person's own `sameUser` entry ([`Self::same_user`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_policy: Option<crate::config::PermissionPolicy>,
}

impl Default for MeshRelayConfig {
    fn default() -> Self {
        Self {
            url: String::new(),
            token_command: Vec::new(),
            team_messaging: true,
            credential: None,
            control_from: Vec::new(),
            direct_send: false,
        }
    }
}

fn team_messaging_on() -> bool {
    true
}

fn is_on(on: &bool) -> bool {
    *on
}

/// The control op that moves a chat here from another of the person's machines
/// (`hub/transfer_pull.rs`). Off unless an entry's `ops` lists it.
pub const MOVE_OP: &str = "move";
/// The control op that asks the source machine to move one of its chats elsewhere. It has the
/// same owner-only grant as [`MOVE_OP`], but is distinct so a caller cannot smuggle a source-side
/// move through the target-side transfer handler.
pub const MOVE_OUT_OP: &str = "move_out";
/// The control op that gives up a move a source's watch ended (`transfer_forget` here).
pub const MOVE_FORGET_OP: &str = "move_forget";

fn lifecycle_ops() -> Vec<String> {
    ["start", "resume", "stop"].map(str::to_owned).to_vec()
}

/// What `host join` grants the person's own other machines: every lifecycle op and [`MOVE_OP`].
/// A chat moves between one person's Macs by default (Leo, 2026-12-09: "it'll assume it's a
/// user-owned mac"); before, the join entry left `move` out, so every Move to <machine> between
/// two of the person's own joined Macs was refused `mesh.control_not_allowed`.
fn join_ops() -> Vec<String> {
    ["start", "resume", "stop", MOVE_OP].map(str::to_owned).to_vec()
}

impl MeshControlFrom {
    /// The entry `host join` writes: the person's own other machines, for every lifecycle op and
    /// moves between them. `move` stays `sameUser`-only ([`Self::allows`]).
    pub fn same_user() -> Self {
        Self {
            daemon_id: String::new(),
            same_user: true,
            ops: join_ops(),
            max_policy: Some(crate::config::PermissionPolicy::ApproveAll),
        }
    }

    /// The entry a join wrote before it granted moves (lifecycle ops at `approve-all`), untouched
    /// by its owner: it becomes [`Self::same_user`] as the unmarked one does.
    pub fn is_join_entry_without_move(&self) -> bool {
        self.same_user
            && self.daemon_id.is_empty()
            && self.ops == lifecycle_ops()
            && self.max_policy == Some(crate::config::PermissionPolicy::ApproveAll)
    }

    /// The `sameUser` entry a join wrote before `maxPolicy` existed, untouched by its owner. A
    /// join or `host join --status` upgrades it to [`Self::same_user`]; any other entry stays as
    /// the owner left it.
    pub fn is_unmarked_join_entry(&self) -> bool {
        self.same_user
            && self.daemon_id.is_empty()
            && self.ops == lifecycle_ops()
            && self.max_policy.is_none()
    }

    /// The widest policy a control through this entry runs under: [`Self::max_policy`], else
    /// `ask`.
    pub fn policy_cap(&self) -> crate::config::PermissionPolicy {
        self.max_policy.unwrap_or(crate::config::PermissionPolicy::Ask)
    }

    /// Whether this entry lets `from` run `op` here. `from` is the hub-stamped sender (its
    /// `daemonId` and `user` come from the sender's verified credential); `own_user` is the
    /// person this machine recorded at join, if any. A `read` (one page of a session, nothing
    /// changed) is granted to a sender this entry trusts with any lifecycle op, or one that lists
    /// `read`; an explicit empty list grants nothing.
    ///
    /// A move (`move`, `move_out`, and `move_forget`, which ends one) is granted only by an entry
    /// that lists `move` itself, never by the lifecycle default or `read`, and only through
    /// `sameUser`: a chat moves between the person's own machines alone (`hub/transfer_pull.rs`). It also
    /// needs the sender's hub-stamped daemon id, which the target dials back for the pages.
    pub fn allows(&self, from: &crate::mesh::Sender, own_user: Option<&str>, op: &str) -> bool {
        let granted = match op {
            "start" | "resume" | "stop" => self.ops.iter().any(|allowed| allowed == op),
            "read" => self
                .ops
                .iter()
                .any(|allowed| matches!(allowed.as_str(), "start" | "resume" | "stop" | "read")),
            MOVE_OP | MOVE_OUT_OP | MOVE_FORGET_OP => {
                self.ops.iter().any(|allowed| allowed == MOVE_OP)
            }
            _ => false,
        };
        if !granted {
            return false;
        }
        fn present(value: Option<&str>) -> Option<&str> {
            value.filter(|value| !value.is_empty())
        }
        let by_daemon = present(Some(&self.daemon_id))
            .is_some_and(|id| present(from.daemon_id.as_deref()) == Some(id));
        let by_user = self.same_user
            && present(own_user).is_some_and(|own| present(from.user.as_deref()) == Some(own));
        if matches!(op, MOVE_OP | MOVE_OUT_OP | MOVE_FORGET_OP) {
            return by_user && present(from.daemon_id.as_deref()).is_some();
        }
        by_daemon || by_user
    }
}

/// How much a policy runs without asking: nothing (`ask`, `deny-all`), reads (`approve-reads`,
/// `review`), reads and edits (`approve-edits`), everything (`approve-all`).
pub fn policy_reach(policy: crate::config::PermissionPolicy) -> u8 {
    use crate::config::PermissionPolicy as P;
    match policy {
        P::Ask | P::DenyAll => 0,
        P::ApproveReads | P::Review => 1,
        P::ApproveEdits => 2,
        P::ApproveAll => 3,
    }
}

/// The `sameUser` entry an older join wrote (no `maxPolicy`, or no `move`, untouched by its owner)
/// becomes the one a join writes now, so the person's own machines keep starting chats on each
/// other in the policy they name and move chats between them. An entry the owner changed keeps
/// its choice. True when one changed.
pub fn upgrade_join_entries(control_from: &mut [MeshControlFrom]) -> bool {
    let mut changed = false;
    for entry in control_from
        .iter_mut()
        .filter(|entry| entry.is_unmarked_join_entry() || entry.is_join_entry_without_move())
    {
        *entry = MeshControlFrom::same_user();
        changed = true;
    }
    changed
}

/// The widest cap among `entries` that grant `op` to `from` here (each entry's
/// [`MeshControlFrom::policy_cap`]), or None when none grants it.
pub fn control_cap(
    entries: &[MeshControlFrom],
    from: &crate::mesh::Sender,
    own_user: Option<&str>,
    op: &str,
) -> Option<crate::config::PermissionPolicy> {
    entries
        .iter()
        .filter(|entry| entry.allows(from, own_user, op))
        .map(MeshControlFrom::policy_cap)
        .max_by_key(|cap| policy_reach(*cap))
}

impl MeshRelayConfig {
    /// The origin without a trailing slash, when it is one the relay may use.
    pub fn origin(&self) -> Result<String, String> {
        let url = reqwest::Url::parse(self.url.trim())
            .map_err(|e| format!("meshRelay.url is no URL: {e}"))?;
        let loopback = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
        if !(url.scheme() == "https" || (url.scheme() == "http" && loopback)) {
            return Err("meshRelay.url must be https (http only on a loopback address)".into());
        }
        // Nothing secret may ride in the URL: it is logged, and the token goes in a header.
        if !url.username().is_empty() || url.password().is_some() {
            return Err("meshRelay.url must carry no user or password".into());
        }
        if url.query().is_some() || url.fragment().is_some() {
            return Err("meshRelay.url must carry no query or fragment".into());
        }
        if self.credential.as_deref() != Some("join")
            && self.token_command.first().is_none_or(|p| p.trim().is_empty())
        {
            return Err("meshRelay.tokenCommand names no program".into());
        }
        let path = url.path().trim_end_matches('/');
        // The person named this host (meshRelay.url); a redirect off it is still checked.
        cmux_egress::allow_named(url.as_str());
        Ok(format!("{}{path}", url.origin().ascii_serialization()))
    }

    /// What a log may say of the hub: its scheme, host and port, never its path.
    pub fn shown(&self) -> String {
        reqwest::Url::parse(self.url.trim())
            .map(|u| u.origin().ascii_serialization())
            .unwrap_or_default()
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mesh_relay_config_tests.rs"]
mod tests;
