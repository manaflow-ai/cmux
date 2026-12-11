//! Detached conversations (`detached-conversations-v1`): an agent chat of
//! this machine's acpmux with no workspace, pane or tab here. Another
//! session's layout shows it as a remote-conversation tab
//! (`remote-object-tabs-v1`, state/remote_terminal_tabs_store.rs), and the app
//! attaches to it over this daemon's own connection with the agent-session
//! verbs, as it does for a chat tab of this store.
//!
//! Each one has a stable runtime surface id,
//! [`DETACHED_CONVERSATION_SURFACE_BASE`] plus its row's `seq`, so the
//! surface-addressed agent-session verbs reach it by that id across daemon
//! restarts. The base is below 2^53, so a JSON client keeps the id exact,
//! and far above any surface id the mux allocates.
//!
//! The life cycle is a typestate: a [`DetachedConversation<Pending>`] has no
//! acpmux session yet and cannot attach; `agent-session-start` binds it once
//! (compare-and-swap on a null session) into a
//! [`DetachedConversation<Bound>`], the only state that names a session.
//! Stored rows load as the plain [`StoredDetachedConversation`] enum, because
//! the row decides the state.

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Value, json};

use crate::SurfaceId;
use crate::mux::Mux;
use crate::state::conversation_tabs_store::{validate_harness, validate_session};

/// The first runtime surface id of a detached conversation (`seq` is added).
pub(crate) const DETACHED_CONVERSATION_SURFACE_BASE: SurfaceId = 1 << 52;

pub(crate) fn create_detached_conversations_schema(
    transaction: &Transaction<'_>,
) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS detached_conversations (
           seq INTEGER PRIMARY KEY AUTOINCREMENT,
           id TEXT UNIQUE NOT NULL,
           session TEXT,
           harness TEXT,
           created_at_ms INTEGER NOT NULL
         );",
    )?;
    Ok(())
}

/// A detached conversation with no acpmux session yet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Pending;

/// A detached conversation bound to its acpmux session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Bound {
    session: String,
}

/// One detached conversation in state `S` ([`Pending`] or [`Bound`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DetachedConversation<S> {
    seq: i64,
    id: String,
    harness: Option<String>,
    state: S,
}

impl<S> DetachedConversation<S> {
    pub(crate) fn id(&self) -> &str {
        &self.id
    }

    pub(crate) fn harness(&self) -> Option<&str> {
        self.harness.as_deref()
    }

    /// Its stable runtime surface id.
    pub(crate) fn surface(&self) -> SurfaceId {
        DETACHED_CONVERSATION_SURFACE_BASE + self.seq as SurfaceId
    }
}

impl DetachedConversation<Pending> {
    /// Bind the chat's acpmux session, once: the row's session goes from
    /// null to `session` in one statement, so a second start (or a race)
    /// finds it bound and gets `None`.
    pub(crate) fn bind(
        self,
        connection: &Connection,
        session: &str,
        harness: Option<&str>,
    ) -> anyhow::Result<Option<DetachedConversation<Bound>>> {
        validate_session(session)?;
        if let Some(harness) = harness {
            validate_harness(harness)?;
        }
        let harness = harness.map(str::to_string).or(self.harness);
        let changed = connection.execute(
            "UPDATE detached_conversations SET session = ?2, harness = ?3
             WHERE seq = ?1 AND session IS NULL",
            params![self.seq, session, harness],
        )?;
        Ok((changed == 1).then(|| DetachedConversation {
            seq: self.seq,
            id: self.id,
            harness,
            state: Bound { session: session.to_string() },
        }))
    }
}

impl DetachedConversation<Bound> {
    /// The acpmux session: only a bound conversation attaches.
    pub(crate) fn session(&self) -> &str {
        &self.state.session
    }
}

/// A stored detached conversation, in the state its row names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum StoredDetachedConversation {
    Pending(DetachedConversation<Pending>),
    Bound(DetachedConversation<Bound>),
}

impl StoredDetachedConversation {
    fn of_row(seq: i64, id: String, session: Option<String>, harness: Option<String>) -> Self {
        match session {
            None => Self::Pending(DetachedConversation { seq, id, harness, state: Pending }),
            Some(session) => {
                Self::Bound(DetachedConversation { seq, id, harness, state: Bound { session } })
            }
        }
    }

    pub(crate) fn surface(&self) -> SurfaceId {
        match self {
            Self::Pending(conversation) => conversation.surface(),
            Self::Bound(conversation) => conversation.surface(),
        }
    }

    pub(crate) fn harness(&self) -> Option<&str> {
        match self {
            Self::Pending(conversation) => conversation.harness(),
            Self::Bound(conversation) => conversation.harness(),
        }
    }

    pub(crate) fn id(&self) -> &str {
        match self {
            Self::Pending(conversation) => conversation.id(),
            Self::Bound(conversation) => conversation.id(),
        }
    }

    /// The session of a bound one; `None` while it is pending.
    pub(crate) fn session(&self) -> Option<&str> {
        match self {
            Self::Pending(_) => None,
            Self::Bound(conversation) => Some(conversation.session()),
        }
    }

    /// `{id, surface, session, harness}` on the wire.
    pub(crate) fn wire(&self) -> Value {
        json!({
            "id": self.id(),
            "surface": self.surface(),
            "session": self.session(),
            "harness": self.harness(),
        })
    }
}

/// Whether `id` is a detached conversation id: 32 lowercase hex digits.
pub(crate) fn validate_id(id: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        id.len() == 32 && id.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')),
        "bad request: id must be 32 lowercase hex digits"
    );
    Ok(())
}

const SELECT: &str = "SELECT seq, id, session, harness FROM detached_conversations";

fn read_one(
    connection: &Connection,
    filter: &str,
    value: &dyn rusqlite::ToSql,
) -> anyhow::Result<Option<StoredDetachedConversation>> {
    Ok(connection
        .query_row(&format!("{SELECT} WHERE {filter} = ?1"), [value], |row| {
            Ok(StoredDetachedConversation::of_row(
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
            ))
        })
        .optional()?)
}

impl Mux {
    /// Create detached conversation `id`, or answer the one it already names
    /// (`true`: it existed).
    pub(crate) fn new_detached_conversation(
        &self,
        id: &str,
        harness: Option<&str>,
    ) -> anyhow::Result<(StoredDetachedConversation, bool)> {
        validate_id(id)?;
        if let Some(harness) = harness {
            validate_harness(harness)?;
        }
        let now = crate::workspace_registry::unix_epoch_ms()?;
        self.read_registry_state(|connection| {
            if let Some(existing) = read_one(connection, "id", &id)? {
                return Ok((existing, true));
            }
            connection.execute(
                "INSERT INTO detached_conversations(id, harness, created_at_ms) VALUES(?1, ?2, ?3)",
                params![id, harness, i64::try_from(now).unwrap_or(i64::MAX)],
            )?;
            let created = read_one(connection, "id", &id)?
                .ok_or_else(|| anyhow::anyhow!("detached conversation {id} was not stored"))?;
            Ok((created, false))
        })
    }

    /// Detached conversation `id`, if this store has it.
    pub(crate) fn detached_conversation(
        &self,
        id: &str,
    ) -> anyhow::Result<Option<StoredDetachedConversation>> {
        validate_id(id)?;
        self.read_registry_state(|connection| read_one(connection, "id", &id))
    }

    /// The detached conversation whose runtime surface is `surface`; `None`
    /// for every other surface (no store read below the base).
    pub(crate) fn detached_conversation_at(
        &self,
        surface: SurfaceId,
    ) -> Option<StoredDetachedConversation> {
        let seq = i64::try_from(surface.checked_sub(DETACHED_CONVERSATION_SURFACE_BASE)?).ok()?;
        self.read_registry_state(|connection| read_one(connection, "seq", &seq)).ok().flatten()
    }

    /// Bind the pending detached conversation at `surface` to `session`
    /// (Pending -> Bound). `None` when it is bound already or not there.
    pub(crate) fn bind_detached_conversation(
        &self,
        surface: SurfaceId,
        session: &str,
        harness: Option<&str>,
    ) -> anyhow::Result<Option<DetachedConversation<Bound>>> {
        let Some(StoredDetachedConversation::Pending(pending)) =
            self.detached_conversation_at(surface)
        else {
            return Ok(None);
        };
        self.read_registry_state(|connection| pending.bind(connection, session, harness))
    }
}
