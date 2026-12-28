//! Provenance metadata for who created an acpmux session.

use serde::{Deserialize, Serialize};

/// Who created a session (`hub/created_by.rs`), the shape cmux-tui's
/// `workspace.create {created_by}` takes.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(schemars::JsonSchema))]
pub struct CreatedBy {
    pub kind: CreatorKind,
    /// The cmux workspace it was created from (lowercase UUID): the agent session's
    /// workspace for an agent, else the one the create named.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    /// The acpmux session whose agent created it; only for `agent`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    /// For a `script`: the program that ran the create, as this machine's kernel shows the unix
    /// socket peer's process chain (`hub/created_by.rs`, named as `sender_program.rs` names a
    /// send's): `backup.py`, `rotate.py`. Provenance only, never proof.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub by: Option<String>,
    /// For a `script`: the service-manager job that started it, a launchd label
    /// (`com.example.backup`) or a systemd unit (`backup.service`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub via: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(schemars::JsonSchema))]
#[serde(rename_all = "lowercase")]
pub enum CreatorKind {
    /// This host's app, or a connection that proved it is the person.
    Person,
    /// An agent session: its shell's `acpmux new` (a proven caller token) or its
    /// `start_session` tool.
    Agent,
    /// Any other client: a script or the CLI outside a chat.
    Script,
}
