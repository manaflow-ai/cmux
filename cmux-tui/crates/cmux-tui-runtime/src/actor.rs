//! Durable mutation actor identity (`workspace_registry::Actor`).

pub const LEGACY_ACTOR: &str = "legacy";
pub const LOCAL_USER_ID: &str = "user_local";

/// Who caused a durable mutation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Actor {
    /// The daemon's own work (startup, reaps, reducers): no caller.
    Daemon,
    /// The local OS user on a connection with no stronger proof.
    User { id: String },
    /// The verified cmux app on this machine (`verified_app`).
    Frontend { install_id: String },
    /// An app, as only the in-process app supervisor sets it.
    App { id: String },
    /// Written before actors existed, or by a daemon without them.
    Legacy,
    /// A connection from another machine: a `cmux link` peer
    /// (`link:<install>`), or a WebSocket or remote-entry connection.
    Peer { id: String },
    /// A process in a cmux terminal, proved by its launch credential or socket-peer ancestry.
    Terminal { id: String },
    /// An agent in an acpmux ACP session, proved by its launch credential;
    /// `agent` is the principal the local user named when minting it.
    AcpSession { id: String, agent: Option<String> },
    /// A helper app (a separate native process shown in a pane), proved by
    /// its launch credential; `id` is the key the cmux app derives for it.
    /// Never the frontend and never the person: what it may ask for is its
    /// grant's (`server/origin_gate/helper_control.rs`).
    Helper { id: String },
}

impl Actor {
    pub fn local_user() -> Self {
        Self::User { id: LOCAL_USER_ID.to_string() }
    }

    /// The stored form: `daemon`, `user:<id>`, `frontend:<install id>`, `app:<id>`,
    /// `peer:<id>`, `terminal:<id>`, `acp_session:<id>[;agent=<agent>]`,
    /// `helper:<key>`.
    pub fn wire(&self) -> String {
        match self {
            Self::Daemon => "daemon".to_string(),
            Self::User { id } => format!("user:{id}"),
            Self::Frontend { install_id } => format!("frontend:{install_id}"),
            Self::App { id } => format!("app:{id}"),
            Self::Peer { id } => format!("peer:{id}"),
            Self::Terminal { id } => format!("terminal:{id}"),
            Self::AcpSession { id, agent: None } => format!("acp_session:{id}"),
            Self::AcpSession { id, agent: Some(agent) } => {
                format!("acp_session:{id};agent={agent}")
            }
            Self::Helper { id } => format!("helper:{id}"),
            Self::Legacy => LEGACY_ACTOR.to_string(),
        }
    }

    /// The actor of a stored [`Actor::wire`] value; anything unknown is `legacy`.
    pub fn from_wire(wire: &str) -> Self {
        let owned = |id: &str| id.to_string();
        match wire.split_once(':') {
            None if wire == "daemon" => Self::Daemon,
            Some(("user", id)) => Self::User { id: owned(id) },
            Some(("frontend", id)) => Self::Frontend { install_id: owned(id) },
            Some(("app", id)) => Self::App { id: owned(id) },
            Some(("peer", id)) => Self::Peer { id: owned(id) },
            Some(("terminal", id)) => Self::Terminal { id: owned(id) },
            Some(("helper", id)) => Self::Helper { id: owned(id) },
            Some(("acp_session", id)) => match id.split_once(";agent=") {
                Some((id, agent)) => Self::AcpSession { id: owned(id), agent: Some(owned(agent)) },
                None => Self::AcpSession { id: owned(id), agent: None },
            },
            _ => Self::Legacy,
        }
    }
}

