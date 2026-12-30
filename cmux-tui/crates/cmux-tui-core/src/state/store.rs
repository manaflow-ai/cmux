//! Durable commit path of the cmux next state resources
//! (plans/cmux-next/state-ownership.md steps A and B).
//!
//! Every state mutation runs in one transaction that checks the idempotency
//! record first, then the revision precondition, then writes its rows,
//! advances the public resource revision, stores the replay record, and
//! appends one resource journal batch. Clients read the batch on
//! `session.events`: shared and personal state resources arrive as
//! `state_upsert` and `state_delete` changes, and workspace, screen, tab,
//! and browser rows arrive as ordinary upserts whose `extra` carries the new
//! fields. A personal change also advances `personal_revision` and appends
//! its `personal.*` journal fact, so the raw `personal-changed` readers stay
//! current.
//!
//! The tables here are additive and carry no foreign keys: an older binary
//! that opens the registry ignores them. Screen presentation and screen
//! groups live in `screen_store`'s tables (one storage for the raw screen
//! commands and the v2 operations).

use anyhow::Context;
use rusqlite::{Connection, OptionalExtension, Transaction};
use serde_json::{Value, json};

use crate::workspace_registry::personal_store::personal_revision;
use crate::workspace_registry::resource_store::{prune_resource_mutations, resource_patch_replay};
use crate::workspace_registry::session_journal::resource_record::append_state_journal_record;
use crate::workspace_registry::session_journal::subjects::DocumentSubjects;
use crate::workspace_registry::{
    ResourcePatchCommit, WorkspaceMutation, WorkspaceRegistry, canonical_json,
    insert_resource_mutation, transaction_resource_revision, validate_identifier,
};

const SAVED_GROUPS_MIGRATED_META_KEY: &str = "personal_saved_tab_groups_v1";

pub(crate) fn create_state_schema(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS workspace_state (
           workspace_id TEXT PRIMARY KEY NOT NULL,
           ephemeral INTEGER NOT NULL DEFAULT 0 CHECK(ephemeral IN (0,1))
         );
         CREATE TABLE IF NOT EXISTS tab_state (
           tab_id TEXT PRIMARY KEY NOT NULL,
           zoom REAL,
           back_json TEXT,
           forward_json TEXT,
           icon TEXT
         );
         CREATE TABLE IF NOT EXISTS workspace_status_entries (
           workspace_id TEXT NOT NULL,
           status_key TEXT NOT NULL,
           text TEXT NOT NULL,
           icon TEXT,
           color TEXT,
           updated_at_ms INTEGER NOT NULL CHECK(updated_at_ms >= 0),
           position INTEGER NOT NULL,
           PRIMARY KEY(workspace_id, status_key)
         );
         CREATE TABLE IF NOT EXISTS workspace_progress (
           workspace_id TEXT PRIMARY KEY NOT NULL,
           value REAL,
           label TEXT,
           updated_at_ms INTEGER NOT NULL CHECK(updated_at_ms >= 0)
         );
         CREATE TABLE IF NOT EXISTS workspace_log (
           workspace_id TEXT NOT NULL,
           sequence INTEGER NOT NULL,
           level TEXT NOT NULL,
           source TEXT,
           text TEXT NOT NULL,
           at_ms INTEGER NOT NULL CHECK(at_ms >= 0),
           PRIMARY KEY(workspace_id, sequence)
         );
         CREATE TABLE IF NOT EXISTS personal_saved_tab_groups (
           saved_id TEXT PRIMARY KEY NOT NULL,
           profile_id TEXT NOT NULL,
           name TEXT NOT NULL DEFAULT '',
           color TEXT NOT NULL,
           members_json TEXT NOT NULL,
           position INTEGER NOT NULL CHECK(position >= 0),
           updated_at_ms INTEGER NOT NULL CHECK(updated_at_ms >= 0),
           icon TEXT
         );",
    )?;
    super::tab_state_store::add_tab_icon_column(transaction)?;
    super::tab_state_store::add_tab_marked_unread_column(transaction)?;
    super::tab_state_store::add_tab_attention_column(transaction)?;
    super::browser_devices::add_tab_emulation_column(transaction)?;
    super::browser_devices::create_schema(transaction)?;
    crate::workspace_registry::presentation_store::add_group_icon_column(
        transaction,
        "personal_saved_tab_groups",
    )?;
    super::closed_history_store::create_closed_history_schema(transaction)?;
    super::command_history_store::create_command_history_schema(transaction)?;
    // Archives of closed terminals (ARCHIVE-1): after closed_groups, whose
    // triggers drop an archive with its group.
    crate::workspace_registry::terminal_archive_store::create_schema(transaction)?;
    super::agent_folder::create_agent_folder_schema(transaction)?;
    super::created_by::create_schema(transaction)?;
    super::agent_message_schema::create_agent_message_schema(transaction)?;
    super::window_record_store::create_window_record_schema(transaction)?;
    super::sidebar_layout_store::create_sidebar_layout_schema(transaction)?;
    super::sidebar_doc_store::create_sidebar_doc_schema(transaction)?;
    super::projects_store::create_projects_schema(transaction)?;
    super::palette_usage_store::create_palette_usage_schema(transaction)?;
    super::stash_store::create_stash_schema(transaction)?;
    super::conductor_import_store::create_conductor_import_schema(transaction)?;
    super::kept_tab_store::create_kept_tab_schema(transaction)?;
    super::status_meta::create_status_meta_schema(transaction)?;
    super::workspace_checklist_store::create_checklist_schema(transaction)?;
    super::home_store::create_home_schema(transaction)?;
    super::app_workspaces::create_app_tabs_schema(transaction)?;
    super::conversation_tabs_store::create_conversation_tabs_schema(transaction)?;
    super::remote_terminal_tabs_store::create_remote_terminal_tabs_schema(transaction)?;
    super::frontend_browser_keys::create_frontend_browser_keys_schema(transaction)?;
    Ok(())
}

/// Whether this registry has the state tables yet. Migrations of older
/// registries append resource journal batches before the current schema
/// exists; those batches carry no state.
pub(crate) fn state_tables_ready(connection: &Connection) -> anyhow::Result<bool> {
    Ok(connection
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'state_pending_changes'",
            [],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// One-time move of the shared saved tab groups into the personal table,
/// all in the `default` room. Idempotent: a `meta` flag records it, and the
/// shared rows are read only here.
pub(crate) fn migrate_saved_tab_groups_to_personal(connection: &Connection) -> anyhow::Result<()> {
    let tx = connection.unchecked_transaction()?;
    let migrated =
        tx.query_row("SELECT 1 FROM meta WHERE key = ?1", [SAVED_GROUPS_MIGRATED_META_KEY], |_| {
            Ok(())
        })
        .optional()?
        .is_some();
    if !migrated {
        tx.execute(
            "INSERT OR IGNORE INTO personal_saved_tab_groups(
               saved_id, profile_id, name, color, members_json, position, updated_at_ms
             )
             SELECT saved_id, ?1, name, color, members_json, position, updated_at_ms
             FROM saved_tab_groups",
            [crate::workspace_registry::personal_store::DEFAULT_PROFILE_ID],
        )?;
        tx.execute(
            "INSERT INTO meta(key, value) VALUES(?1, '1')",
            [SAVED_GROUPS_MIGRATED_META_KEY],
        )?;
    }
    tx.commit()?;
    Ok(())
}

/// What one state mutation wrote: its result and its public changes.
pub(crate) struct StateChanges {
    pub(crate) result: Value,
    pub(crate) changes: Vec<Value>,
    /// The mutation found the stored state equal to what it asks for and
    /// wrote nothing ([`StateChanges::unchanged`]).
    pub(crate) unchanged: bool,
    /// The journal subjects of a document that `changes` state whole
    /// ([`StateChanges::naming`]); `None`: each public id in `changes` is a
    /// subject.
    pub(crate) documents: Option<DocumentSubjects>,
}

impl StateChanges {
    pub(crate) fn new(result: Value, changes: Vec<Value>) -> Self {
        Self { result, changes, unchanged: false, documents: None }
    }

    /// The journal record of these changes names `documents.changed` for the
    /// documents of `documents.resource`, not each id that such a document
    /// holds ([`DocumentSubjects`]).
    pub(crate) fn naming(mut self, documents: DocumentSubjects) -> Self {
        self.documents = Some(documents);
        self
    }

    /// The answer of a mutation that changes nothing: the stored state is
    /// already what it asks for, and `apply` wrote no row. The registry then
    /// commits nothing: no revision, no ledger row, no journal record, no
    /// WAL frame. A retry under the same key applies again and gets the same
    /// answer, so no ledger row is needed to replay it.
    pub(crate) fn unchanged(result: Value) -> Self {
        Self { result, changes: Vec::new(), unchanged: true, documents: None }
    }
}

/// The outcome of a committed or replayed state mutation.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct StateCommit {
    pub(crate) revision: u64,
    pub(crate) result: Value,
    pub(crate) replayed: bool,
    /// The new `personal_revision` when personal rows changed.
    pub(crate) personal_revision: Option<u64>,
}

impl From<ResourcePatchCommit> for StateCommit {
    fn from(commit: ResourcePatchCommit) -> Self {
        Self {
            revision: commit.revision,
            result: commit.result,
            replayed: commit.replayed,
            personal_revision: None,
        }
    }
}

/// An ordinary resource upsert. Sequences are assigned at commit.
pub(crate) fn resource_upsert(resource: &str, id: &str, value: Value) -> Value {
    json!({"kind": "upsert", "sequence": 0, "resource": resource, "id": id, "value": value})
}

pub(crate) fn state_upsert(resource: &str, id: &str, value: Value) -> Value {
    json!({"kind": "state_upsert", "sequence": 0, "resource": resource, "id": id, "value": value})
}

pub(crate) fn state_delete(resource: &str, id: &str) -> Value {
    json!({"kind": "state_delete", "sequence": 0, "resource": resource, "id": id})
}

/// Keep the last change for each `(kind family, resource, id)` and number
/// the batch. A later restatement of the same resource supersedes an earlier
/// one in the same batch.
pub(crate) fn finish_changes(changes: Vec<Value>) -> Vec<Value> {
    let key = |change: &Value| {
        let family = match change["kind"].as_str() {
            Some("upsert" | "delete") => "resource",
            _ => "state",
        };
        (
            family.to_string(),
            change["resource"].as_str().unwrap_or_default().to_string(),
            change["id"].as_str().unwrap_or_default().to_string(),
        )
    };
    let mut output: Vec<Value> = Vec::with_capacity(changes.len());
    for change in changes {
        let identity = key(&change);
        output.retain(|existing| key(existing) != identity);
        output.push(change);
    }
    for (sequence, change) in output.iter_mut().enumerate() {
        change["sequence"] = json!(sequence);
    }
    output
}

impl WorkspaceRegistry {
    /// Commit one state mutation. `apply` runs only when the idempotency key
    /// is new and the revision precondition holds; a replay returns the
    /// stored result without calling it.
    pub(crate) fn commit_state_mutation(
        &mut self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
        apply: impl FnOnce(&Transaction<'_>) -> anyhow::Result<StateChanges>,
    ) -> anyhow::Result<StateCommit> {
        let mut apply = Some(apply);
        self.commit_state_mutation_dyn(
            mutation,
            operation,
            fingerprint,
            expected_revision,
            &mut |transaction| {
                let Some(apply) = apply.take() else {
                    anyhow::bail!("commit_state_mutation apply ran twice");
                };
                apply(transaction)
            },
        )
    }

    #[inline(never)]
    pub(crate) fn commit_state_mutation_dyn(
        &mut self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
        apply: &mut dyn FnMut(&Transaction<'_>) -> anyhow::Result<StateChanges>,
    ) -> anyhow::Result<StateCommit> {
        validate_identifier("mutation id", &mutation.id)?;
        validate_identifier("mutation origin", &mutation.origin)?;
        validate_identifier("resource operation", operation)?;
        let fingerprint = canonical_json(fingerprint)?;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        if let Some(replayed) = resource_patch_replay(&tx, mutation, operation, &fingerprint)? {
            return Ok(replayed.into());
        }
        let previous_revision = transaction_resource_revision(&tx)?;
        if let Some(expected) = expected_revision
            && expected != previous_revision
        {
            anyhow::bail!(
                "resource revision conflict: expected {expected}, current {previous_revision}"
            );
        }
        let revision = previous_revision
            .checked_add(1)
            .ok_or_else(|| anyhow::anyhow!("resource revision exhausted"))?;
        let sqlite_revision =
            i64::try_from(revision).context("resource revision exceeds SQLite range")?;
        let personal_before = personal_revision(&tx)?;
        let StateChanges { result, changes, unchanged, documents } = apply(&tx)?;
        if unchanged {
            // `apply` wrote nothing: the transaction ends with no write, and
            // the answer names the revision that already holds this state.
            drop(tx);
            return Ok(StateCommit {
                revision: previous_revision,
                result,
                replayed: false,
                personal_revision: None,
            });
        }
        let changes = Value::Array(finish_changes(changes));
        // Personal mutations advance `personal_revision` and append their own
        // `personal.*` fact; the raw `personal-changed` event follows it.
        let personal_after = personal_revision(&tx)?;
        let personal_revision = (personal_after != personal_before).then_some(personal_after);
        tx.execute(
            "UPDATE meta SET value = ?1 WHERE key = 'resource_revision'",
            [revision.to_string()],
        )?;
        insert_resource_mutation(
            &tx,
            mutation,
            operation,
            &fingerprint,
            &canonical_json(&result)?,
            sqlite_revision,
        )?;
        append_state_journal_record(
            &tx,
            revision,
            previous_revision,
            &mutation.origin,
            &mutation.id,
            operation,
            &result,
            &changes,
            documents.as_ref(),
        )?;
        prune_resource_mutations(&tx)?;
        tx.commit()?;
        Ok(StateCommit { revision, result, replayed: false, personal_revision })
    }

    /// What [`Self::commit_state_mutation`] answers before it applies
    /// anything: `Some` replay of the first result of a retry under the same
    /// key, or its refusal of a key reused with other input or of a stale
    /// `expected_revision`; `None` when it would apply. For a mutation that
    /// acts outside the registry before its commit.
    pub(crate) fn state_mutation_replay(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        fingerprint: &Value,
        expected_revision: Option<u64>,
    ) -> anyhow::Result<Option<StateCommit>> {
        let fingerprint = canonical_json(fingerprint)?;
        let db = self.connection.get();
        if let Some(replayed) = resource_patch_replay(&db, mutation, operation, &fingerprint)? {
            return Ok(Some(replayed.into()));
        }
        if let Some(expected) = expected_revision {
            let current: String = db.query_row(
                "SELECT value FROM meta WHERE key = 'resource_revision'",
                [],
                |row| row.get(0),
            )?;
            let current: u64 = current.parse().context("resource revision is invalid")?;
            if expected != current {
                anyhow::bail!("resource revision conflict: expected {expected}, current {current}");
            }
        }
        Ok(None)
    }

    /// Write registry metadata that is no resource and no state change in one transaction:
    /// it takes no resource revision, writes no journal record and publishes nothing.
    pub(crate) fn write_meta<T>(
        &self,
        write: impl FnOnce(&Transaction<'_>) -> anyhow::Result<T>,
    ) -> anyhow::Result<T> {
        let db = self.connection.get();
        let transaction = db.unchecked_transaction()?;
        let value = write(&transaction)?;
        transaction.commit()?;
        Ok(value)
    }

    /// Run a read against the registry connection.
    pub(crate) fn read_state<T>(
        &self,
        read: impl FnOnce(&Connection) -> anyhow::Result<T>,
    ) -> anyhow::Result<T> {
        read(&self.connection.get())
    }

    /// Run a read against the registry connection with one try for it:
    /// `None` while another thread holds the connection (the journal writer
    /// at a commit), and the read did not run.
    pub(crate) fn try_read_state<T>(
        &self,
        read: impl FnOnce(&Connection) -> anyhow::Result<T>,
    ) -> Option<anyhow::Result<T>> {
        let connection = self.connection.try_get()?;
        Some(read(&connection))
    }
}

/// The state resources for a session snapshot's `extra.state`.
pub(crate) fn state_snapshot(connection: &Connection) -> anyhow::Result<Value> {
    Ok(json!({
        "tab_groups": super::tab_state_store::tab_group_snapshots(connection, None)?,
        "saved_tab_groups": super::tab_state_store::saved_tab_group_snapshots(connection, None)?,
        "workspace_groups": super::personal_state_store::workspace_group_snapshots(connection, None)?,
        "workspace_placements": super::personal_state_store::placement_snapshots(connection)?,
        "rooms": super::personal_state_store::room_snapshots(connection)?,
        "screen_groups": super::screen_state_store::screen_group_snapshots(connection, None)?,
        "closed": super::closed_history_store::closed_items(connection)?,
        "workspace_status": super::workspace_status_store::status_snapshots(connection)?,
        "workspace_checklist": super::workspace_checklist_store::checklist_snapshots(connection)?,
        "window_records": super::window_record_store::record_snapshots(connection)?,
        "sidebar_layout": super::sidebar_layout_store::snapshot(connection)?,
        "sidebar": super::sidebar_doc_store::snapshot(connection)?,
    }))
}

/// Write a workspace's shared identity (title, color, icon).
pub(crate) fn write_workspace_identity(
    transaction: &Transaction<'_>,
    workspace_key: &str,
    update: &crate::workspace_registry::WorkspacePresentationUpdate,
) -> anyhow::Result<()> {
    anyhow::ensure!(update.group.is_none(), "workspace groups are personal state");
    crate::workspace_registry::presentation_store::write_workspace_presentation(
        transaction,
        workspace_key,
        update,
    )
}

/// Mark a workspace ephemeral: the daemon closes it at its next start.
pub(crate) fn mark_workspace_ephemeral(
    transaction: &Transaction<'_>,
    workspace_id: &str,
) -> anyhow::Result<()> {
    transaction.execute(
        "INSERT INTO workspace_state(workspace_id, ephemeral) VALUES(?1, 1)
         ON CONFLICT(workspace_id) DO UPDATE SET ephemeral = 1",
        [workspace_id],
    )?;
    note_ephemeral(workspace_id);
    Ok(())
}

/// Every workspace this process marked or found ephemeral, by public id
/// (never reused). A remote device's event filter judges a closed incognito
/// workspace's late events by it, after the workspace left the registry
/// (server/incognito_remote.rs, #31210). A rolled-back mark leaves an id no
/// workspace has.
static NOTED_EPHEMERAL: std::sync::Mutex<std::collections::BTreeSet<String>> =
    std::sync::Mutex::new(std::collections::BTreeSet::new());

/// Moves each time [`note_ephemeral`] or [`note_incognito_saved`] learns an
/// id. A remote device's open stream reads its hidden set again only when this
/// moved or its tree did (server/incognito_stream.rs). A create marks its
/// workspace inside its transaction, before the commit, so a stream that reads
/// the new rows sees this move and waits on the registry lock for the creator.
static INCOGNITO_GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// The current [`INCOGNITO_GENERATION`]: 0 while nothing was ever noted.
pub(crate) fn incognito_generation() -> u64 {
    INCOGNITO_GENERATION.load(std::sync::atomic::Ordering::SeqCst)
}

fn incognito_noted() {
    INCOGNITO_GENERATION.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
}

/// Remember that workspace `workspace_id` is ephemeral.
pub(crate) fn note_ephemeral(workspace_id: &str) {
    use crate::panic_free::RecoverPoison;
    if NOTED_EPHEMERAL.lock().recover_poison().insert(workspace_id.to_string()) {
        incognito_noted();
    }
}

/// Whether any workspace was ever ephemeral in this process: a remote
/// device's `list-workspaces` revision is then a digest of what it may see
/// (server.rs `list_workspaces_reply_since`).
pub(crate) fn any_ephemeral_noted() -> bool {
    use crate::panic_free::RecoverPoison;
    !NOTED_EPHEMERAL.lock().recover_poison().is_empty()
}

/// Whether workspace `workspace_id` was ever ephemeral in this process.
pub(crate) fn was_ephemeral(workspace_id: &str) -> bool {
    use crate::panic_free::RecoverPoison;
    NOTED_EPHEMERAL.lock().recover_poison().contains(workspace_id)
}

/// Saved tab and screen groups this process saw saved from, or synced with,
/// a group of an ephemeral workspace, by saved id (random, never reused).
/// Their records keep that workspace's titles, directories and URLs, so a
/// remote device never lists or reopens them (#31210), even once the
/// workspace closed.
static NOTED_INCOGNITO_SAVED: std::sync::Mutex<std::collections::BTreeSet<String>> =
    std::sync::Mutex::new(std::collections::BTreeSet::new());

/// Remember that saved group `saved_id` holds an incognito workspace's group.
pub(crate) fn note_incognito_saved(saved_id: &str) {
    use crate::panic_free::RecoverPoison;
    if NOTED_INCOGNITO_SAVED.lock().recover_poison().insert(saved_id.to_string()) {
        incognito_noted();
    }
}

/// Every saved group noted by [`note_incognito_saved`].
pub(crate) fn incognito_saved() -> Vec<String> {
    use crate::panic_free::RecoverPoison;
    NOTED_INCOGNITO_SAVED.lock().recover_poison().iter().cloned().collect()
}

/// Note saved tab group `saved_id` when pane `pane_id` (public id), whose
/// strip holds the group it was written from, is in an ephemeral workspace.
pub(crate) fn note_saved_from_pane(
    connection: &Connection,
    pane_id: &str,
    saved_id: &str,
) -> anyhow::Result<()> {
    let incognito: i64 = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM resource_panes AS p
           JOIN resource_screens AS s ON s.public_id = p.screen_id
           JOIN workspace_state AS w ON w.workspace_id = s.workspace_id
           WHERE p.public_id = ?1 AND w.ephemeral = 1)",
        [pane_id],
        |row| row.get(0),
    )?;
    if incognito != 0 {
        note_incognito_saved(saved_id);
    }
    Ok(())
}

/// Live ephemeral workspaces, which the daemon closes at start.
pub(crate) fn ephemeral_workspaces(connection: &Connection) -> anyhow::Result<Vec<String>> {
    let mut statement = connection.prepare(
        "SELECT s.workspace_id FROM workspace_state AS s
         JOIN resource_workspaces AS rw ON rw.public_id = s.workspace_id
         WHERE s.ephemeral = 1 AND rw.deleted_revision IS NULL",
    )?;
    Ok(statement.query_map([], |row| row.get::<_, String>(0))?.collect::<Result<Vec<_>, _>>()?)
}

/// Whether workspace `workspace_key` is ephemeral (incognito). False before
/// the state tables exist.
pub(crate) fn workspace_key_is_ephemeral(
    connection: &Connection,
    workspace_key: &str,
) -> anyhow::Result<bool> {
    if !state_tables_ready(connection)? {
        return Ok(false);
    }
    Ok(connection
        .query_row(
            "SELECT 1 FROM resource_workspaces AS rw
             JOIN workspace_state AS ws ON ws.workspace_id = rw.public_id
             WHERE rw.workspace_key = ?1 AND ws.ephemeral != 0",
            [workspace_key],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// Whether terminal `terminal_id` (internal id) was created in an ephemeral
/// workspace that still carries the flag. Its flag row goes when that
/// workspace closes, so callers that need the answer after the close keep
/// it (`OutputStore::mark_private`).
fn terminal_is_ephemeral(connection: &Connection, terminal_id: &str) -> anyhow::Result<bool> {
    if !state_tables_ready(connection)? {
        return Ok(false);
    }
    Ok(connection
        .query_row(
            "SELECT 1 FROM terminal_hosts AS th
             JOIN resource_workspaces AS rw ON rw.workspace_key = th.workspace_key
             JOIN workspace_state AS ws ON ws.workspace_id = rw.public_id
             WHERE th.terminal_id = ?1 AND ws.ephemeral != 0",
            [terminal_id],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// The public ids of the terminals created in workspace `workspace_id`
/// (a public id), placed or not.
pub(crate) fn workspace_terminal_public_ids(
    connection: &Connection,
    workspace_id: &str,
) -> anyhow::Result<Vec<String>> {
    let mut statement = connection.prepare(
        "SELECT rt.public_id FROM resource_terminals AS rt
         JOIN terminal_hosts AS th ON th.terminal_id = rt.terminal_id
         JOIN resource_workspaces AS rw ON rw.workspace_key = th.workspace_key
         WHERE rw.public_id = ?1 AND rt.deleted_revision IS NULL",
    )?;
    Ok(statement
        .query_map([workspace_id], |row| row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?)
}

/// [`terminal_is_ephemeral`] by public terminal id; `None` for a terminal
/// the session does not (yet) have.
pub(crate) fn public_terminal_is_ephemeral(
    connection: &Connection,
    public_id: &str,
) -> anyhow::Result<Option<bool>> {
    let terminal = connection
        .query_row(
            "SELECT terminal_id FROM resource_terminals WHERE public_id = ?1",
            [public_id],
            |row| row.get::<_, String>(0),
        )
        .optional()?;
    match terminal {
        Some(terminal) => terminal_is_ephemeral(connection, &terminal).map(Some),
        None => Ok(None),
    }
}
