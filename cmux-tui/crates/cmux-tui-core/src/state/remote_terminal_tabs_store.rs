//! `remote-terminal-tabs-v1`: the store record of a remote-object tab
//! (plans/cmux-next/data-model.md 1.2b): a tab in this session's layout that
//! references a terminal, or (`remote-object-tabs-v1`) a detached
//! conversation, on another session. The home workspace store owns the
//! reference; the other session owns the object, and this daemon never
//! attaches, spawns or bootstraps anything for it. One record serves both
//! kinds (`kind`, default `terminal`, so a row stored before the column loads
//! as a terminal); the `terminal_id` column holds the object id of either.
//!
//! Like a conversation tab (state/conversation_tabs_store.rs) it reuses the
//! frontend-rendered tab plumbing: a browser surface with no CDP target and a
//! `frontend_browser_tabs` row (engine `webkit`, URL `about:blank`, title =
//! the tab's display title, so a restart restores it). The row here names the
//! session and terminal and is written in the same commit as that frontend
//! row. The stored text snapshot is a view cache of what the showing app last
//! saw; it is never journaled and never part of the tree.

use std::collections::HashMap;

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::json;

use crate::workspace_registry::presentation_store::{
    append_presentation_record, validate_frontend_browser_title,
};
use crate::workspace_registry::{JournalSubject, WorkspaceRegistry};
use cmux_json::JsonSet as _;

pub(crate) const REMOTE_TERMINAL_TABS_CAPABILITY: &str = "remote-terminal-tabs-v1";
/// The raw tab `kind` of a remote-terminal tab.
pub(crate) const REMOTE_TERMINAL_KIND: &str = "remote-terminal";
/// `new-remote-tab`: one reference for another session's terminal or
/// detached conversation. A conversation reference is a raw tab of the
/// existing `kind:"conversation"` with a `remote` object and no
/// `conversation` record, so no reader meets a new tab kind (the tab kind
/// enum only grows with a dated API version, spec/api-versioning.md).
pub(crate) const REMOTE_OBJECT_TABS_CAPABILITY: &str = "remote-object-tabs-v1";
/// The frontend record of a remote-terminal tab: no page is loaded.
pub(crate) const REMOTE_TERMINAL_TAB_URL: &str = "about:blank";
pub(crate) const REMOTE_TERMINAL_TAB_ENGINE: &str = "webkit";
/// Longest accepted session name, in bytes.
pub(crate) const MAX_SESSION_NAME_BYTES: usize = 255;
/// Largest accepted text snapshot, in UTF-8 bytes.
pub(crate) const MAX_SNAPSHOT_BYTES: usize = 64 * 1024;

pub(crate) fn create_remote_terminal_tabs_schema(
    transaction: &Transaction<'_>,
) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS remote_terminal_tabs (
           browser_id TEXT PRIMARY KEY NOT NULL,
           session_id TEXT NOT NULL,
           terminal_id TEXT NOT NULL,
           session_name TEXT NOT NULL,
           title TEXT,
           snapshot TEXT
         );",
    )?;
    add_kind(transaction)
}

/// The `kind` column (`remote-object-tabs-v1`): a row stored before it is a
/// terminal reference.
fn add_kind(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    let present = transaction
        .prepare("SELECT 1 FROM pragma_table_info('remote_terminal_tabs') WHERE name = 'kind'")?
        .exists([])?;
    if !present {
        transaction.execute_batch(
            "ALTER TABLE remote_terminal_tabs ADD COLUMN kind TEXT NOT NULL DEFAULT 'terminal'",
        )?;
    }
    Ok(())
}

/// What a remote-object tab references on the other session: plain data, as
/// the wire and the stored row name it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoteObject {
    /// A terminal's host id: 32 lowercase hex digits.
    Terminal(String),
    /// A detached conversation's id (`detached-conversations-v1`): 32
    /// lowercase hex digits.
    Conversation(String),
}

impl RemoteObject {
    /// The object of a wire or stored `kind` and `id`.
    pub fn from_parts(kind: &str, id: String) -> anyhow::Result<Self> {
        match kind {
            "terminal" => Ok(Self::Terminal(id)),
            "conversation" => Ok(Self::Conversation(id)),
            other => {
                anyhow::bail!("bad request: kind {other:?} (want \"terminal\" or \"conversation\")")
            }
        }
    }

    pub fn kind(&self) -> &'static str {
        match self {
            Self::Terminal(_) => "terminal",
            Self::Conversation(_) => "conversation",
        }
    }

    pub fn id(&self) -> &str {
        match self {
            Self::Terminal(id) | Self::Conversation(id) => id,
        }
    }

    /// The raw tree `kind` of a tab that references it.
    pub(crate) fn tab_kind(&self) -> &'static str {
        match self {
            Self::Terminal(_) => REMOTE_TERMINAL_KIND,
            Self::Conversation(_) => super::conversation_tabs_store::CONVERSATION_KIND,
        }
    }
}

/// The reference a remote-object tab holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteObjectRecord {
    /// The other session's durable id: a lowercase UUID.
    pub session_id: String,
    /// The terminal or conversation on that session.
    pub object: RemoteObject,
    /// The name the frontend shows for that session.
    pub session_name: String,
    pub title: Option<String>,
}

impl RemoteObjectRecord {
    pub fn validate(&self) -> anyhow::Result<()> {
        validate_session_id(&self.session_id)?;
        let id = self.object.id();
        anyhow::ensure!(
            id.len() == 32 && id.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')),
            "bad request: {} id must be 32 lowercase hex digits",
            self.object.kind()
        );
        validate_session_name(&self.session_name)?;
        if let Some(title) = &self.title {
            validate_frontend_browser_title(title)?;
        }
        Ok(())
    }

    /// The tab title: the recorded one, else "Terminal on <session>" or
    /// "Chat on <session>".
    pub fn display_title(&self) -> String {
        match (&self.title, &self.object) {
            (Some(title), _) if !title.is_empty() => title.clone(),
            (_, RemoteObject::Terminal(_)) => format!("Terminal on {}", self.session_name),
            (_, RemoteObject::Conversation(_)) => format!("Chat on {}", self.session_name),
        }
    }

    /// The tab's `remote` object on the wire: `kind` and `id`, and for a
    /// terminal also `terminal_id`, which clients before
    /// `remote-object-tabs-v1` read.
    pub(crate) fn wire(&self) -> serde_json::Value {
        let mut wire = json!({
            "session_id": self.session_id,
            "session_name": self.session_name,
            "kind": self.object.kind(),
            "id": self.object.id(),
        });
        if let RemoteObject::Terminal(id) = &self.object {
            wire.set("terminal_id", json!(id));
        }
        wire
    }

    /// The record of a stored row's columns.
    fn from_row(
        session_id: String,
        kind: String,
        id: String,
        session_name: String,
        title: Option<String>,
    ) -> rusqlite::Result<Self> {
        let object = RemoteObject::from_parts(&kind, id).map_err(|error| {
            rusqlite::Error::FromSqlConversionFailure(1, rusqlite::types::Type::Text, error.into())
        })?;
        Ok(Self { session_id, object, session_name, title })
    }
}

fn validate_session_id(value: &str) -> anyhow::Result<()> {
    let bytes = value.as_bytes();
    let well_formed = bytes.len() == 36
        && bytes.iter().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => *byte == b'-',
            _ => matches!(byte, b'0'..=b'9' | b'a'..=b'f'),
        });
    anyhow::ensure!(well_formed, "bad request: session_id must be a lowercase UUID");
    Ok(())
}

fn validate_session_name(value: &str) -> anyhow::Result<()> {
    anyhow::ensure!(!value.is_empty(), "bad request: session_name cannot be empty");
    anyhow::ensure!(
        value.len() <= MAX_SESSION_NAME_BYTES,
        "bad request: session_name exceeds {MAX_SESSION_NAME_BYTES} bytes"
    );
    anyhow::ensure!(
        !value.chars().any(char::is_control),
        "bad request: session_name contains a control character"
    );
    Ok(())
}

/// Changes to a remote-object record: `None` leaves a field unchanged;
/// `Some(None)` clears the title or the snapshot.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RemoteTerminalUpdate {
    pub title: Option<Option<String>>,
    pub session_name: Option<String>,
    pub snapshot: Option<Option<String>>,
}

/// What an update changed: the stored record (title or session name), what
/// a tab shows of it, and, separately, the snapshot.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RemoteTerminalChange {
    /// The stored record changed. A spinner frame changes it: the raw title
    /// is stored.
    pub presentation: bool,
    /// What the tab shows of its display title ([`crate::TabTitle::terminal`])
    /// changed. A spinner frame of one text does not change it, and neither
    /// does a session name change under an explicit title.
    pub title: bool,
    /// Something a tab shows changed: `title` or the session name.
    pub tab: bool,
    pub snapshot: bool,
}

/// Write the reference in the transaction that registers its frontend row.
pub(crate) fn write_remote_terminal(
    transaction: &Transaction<'_>,
    browser_id: &str,
    record: &RemoteObjectRecord,
) -> anyhow::Result<()> {
    transaction.execute(
        "INSERT INTO remote_terminal_tabs(
           browser_id, session_id, kind, terminal_id, session_name, title)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            browser_id,
            record.session_id,
            record.object.kind(),
            record.object.id(),
            record.session_name,
            record.title
        ],
    )?;
    Ok(())
}

/// Every remote-object record whose placeholder browser is not
/// tombstoned, keyed by that browser's content id.
pub(crate) fn read_remote_terminals(
    connection: &Connection,
) -> anyhow::Result<HashMap<String, RemoteObjectRecord>> {
    let mut statement = connection.prepare(
        "SELECT r.browser_id, r.session_id, r.kind, r.terminal_id, r.session_name, r.title
         FROM remote_terminal_tabs AS r
         WHERE NOT EXISTS (
           SELECT 1 FROM resource_browsers AS b
           WHERE b.public_id = r.browser_id AND b.lifecycle = 'tombstoned'
         )",
    )?;
    let rows = statement.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            RemoteObjectRecord::from_row(
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
            )?,
        ))
    })?;
    rows.collect::<Result<HashMap<_, _>, _>>().map_err(Into::into)
}

fn browser_subject(browser_id: &str) -> JournalSubject {
    JournalSubject { kind: "browser".into(), id: browser_id.to_string() }
}

/// Apply `update` to the record of `browser_id`. A title or session name
/// change also rewrites the frontend row's title (what a restart restores)
/// and appends one presentation record; the snapshot is stored silently.
pub(crate) fn update_remote_terminal(
    registry: &mut WorkspaceRegistry,
    browser_id: &str,
    update: &RemoteTerminalUpdate,
) -> anyhow::Result<(RemoteObjectRecord, RemoteTerminalChange)> {
    if let Some(Some(snapshot)) = &update.snapshot {
        anyhow::ensure!(
            snapshot.len() <= MAX_SNAPSHOT_BYTES,
            "bad request: snapshot exceeds {MAX_SNAPSHOT_BYTES} bytes"
        );
    }
    let db = registry.connection.get();
    let tx = db.unchecked_transaction()?;
    let (before, snapshot_before) = tx
        .query_row(
            "SELECT session_id, kind, terminal_id, session_name, title, snapshot
             FROM remote_terminal_tabs WHERE browser_id = ?1",
            [browser_id],
            |row| {
                Ok((
                    RemoteObjectRecord::from_row(
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    )?,
                    row.get::<_, Option<String>>(5)?,
                ))
            },
        )
        .optional()?
        .ok_or_else(|| anyhow::anyhow!("browser {browser_id} is not a remote-terminal tab"))?;
    let mut record = before.clone();
    if let Some(title) = &update.title {
        record.title = title.clone();
    }
    if let Some(session_name) = &update.session_name {
        record.session_name = session_name.clone();
    }
    record.validate()?;
    let snapshot = update.snapshot.clone().unwrap_or_else(|| snapshot_before.clone());
    let title = crate::TabTitle::terminal(&record.display_title())
        != crate::TabTitle::terminal(&before.display_title());
    let change = RemoteTerminalChange {
        presentation: record != before,
        title,
        tab: title || record.session_name != before.session_name,
        snapshot: snapshot != snapshot_before,
    };
    if change.presentation {
        tx.execute(
            "UPDATE remote_terminal_tabs SET session_name = ?2, title = ?3 WHERE browser_id = ?1",
            params![browser_id, record.session_name, record.title],
        )?;
        tx.execute(
            "UPDATE frontend_browser_tabs SET title = ?2 WHERE browser_id = ?1",
            params![browser_id, record.display_title()],
        )?;
        append_presentation_record(
            &tx,
            "remote_terminal.updated",
            vec![browser_subject(browser_id)],
            &json!({"browser_id": browser_id, "remote_terminal": record.closed_wire()}),
        )?;
    }
    if change.snapshot {
        tx.execute(
            "UPDATE remote_terminal_tabs SET snapshot = ?2 WHERE browser_id = ?1",
            params![browser_id, snapshot],
        )?;
    }
    tx.commit()?;
    Ok((record, change))
}

/// The stored text snapshot of the remote-terminal tab `browser_id`.
pub(crate) fn read_snapshot(
    connection: &Connection,
    browser_id: &str,
) -> anyhow::Result<Option<String>> {
    connection
        .query_row(
            "SELECT snapshot FROM remote_terminal_tabs WHERE browser_id = ?1",
            [browser_id],
            |row| row.get::<_, Option<String>>(0),
        )
        .optional()?
        .ok_or_else(|| anyhow::anyhow!("browser {browser_id} is not a remote-terminal tab"))
}

/// The reference of the remote-object tab `tab_id` as a closed-history
/// record (`remote` plus `title`), so Reopen Closed Tab brings it back as the
/// same kind of tab; `None` when it is no remote-object tab.
pub(crate) fn tab_remote_wire(
    connection: &Connection,
    tab_id: &str,
) -> anyhow::Result<Option<serde_json::Value>> {
    let record = connection
        .query_row(
            "SELECT r.session_id, r.kind, r.terminal_id, r.session_name, r.title
             FROM resource_tabs AS t
             JOIN remote_terminal_tabs AS r ON r.browser_id = t.content_id
             WHERE t.public_id = ?1",
            [tab_id],
            |row| {
                RemoteObjectRecord::from_row(
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                )
            },
        )
        .optional()?;
    Ok(record.map(|record| record.closed_wire()))
}

impl RemoteObjectRecord {
    /// [`Self::wire`] plus the recorded title: the closed-history record.
    pub(crate) fn closed_wire(&self) -> serde_json::Value {
        let mut wire = self.wire();
        wire.set("title", json!(self.title));
        wire
    }

    /// The record [`tab_remote_wire`] stored for a closed tab. A record
    /// stored before `remote-object-tabs-v1` has no `kind` or `id`: it names
    /// a terminal by `terminal_id`.
    pub(crate) fn from_wire(value: &serde_json::Value) -> Option<Self> {
        let kind = value["kind"].as_str().unwrap_or("terminal");
        let id = value["id"].as_str().or_else(|| value["terminal_id"].as_str())?;
        Some(Self {
            session_id: value["session_id"].as_str()?.to_string(),
            object: RemoteObject::from_parts(kind, id.to_string()).ok()?,
            session_name: value["session_name"].as_str()?.to_string(),
            title: value["title"].as_str().map(str::to_string),
        })
    }
}
