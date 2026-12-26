//! `workspace-kind-v1`: the home workspace record (plans/cmux-next/home.md
//! section 7). A workspace is `normal` unless a row here marks it `home`, or
//! `app` with its `app_id` (`app-screens-v1`, state/app_workspaces.rs: one
//! live app workspace per app), or `dock` (`workspace-kind-dock-v1`: the
//! workspace behind a window's Dock panel, Toggle Right Dock; every list of
//! workspaces leaves it out, see `dock_kind.rs`).
//!
//! Owner rules, all enforced in the store:
//! - At most one home per store: a unique index on `kind`, and
//!   `workspace.ensure_home` replays the existing home.
//! - `kind` is written only in the commit that creates the workspace, and
//!   never changes after. The one exception is `dock`: a normal workspace
//!   that a window record names as its Dock panel (`docks[].sidebar_panel`)
//!   is marked once (`dock_kind.rs`), for Docks made before the kind.
//! - The home workspace is never closed: every close path refuses it with
//!   `home.not_closable` before it ends a terminal, and the tombstone of
//!   the durable row refuses it too.
//! - It stays first in the top (ungrouped) section of the personal order:
//!   a placement that moves it into a group or behind another ungrouped
//!   workspace is refused with `home.pinned_first`. Grouped workspaces may
//!   take any index. The rule judges the change: an order that already has
//!   home elsewhere (a synced order) takes other moves.
//! - The creation commit writes the workspace row, the kind row and the
//!   personal placement in one transaction.
//!
//! The store never reads conversation content.

use std::fmt;

use rusqlite::{Connection, OptionalExtension, Transaction};

use crate::workspace_registry::personal_store::read_workspaces;
use crate::workspace_registry::{PersonalWorkspaceUpdate, WorkspaceRegistry};

pub(crate) const WORKSPACE_KIND_CAPABILITY: &str = "workspace-kind-v1";
/// The raw tree marks the recovery workspace (`Workspace.recovered`, `server/home.rs`): every tab
/// in it is a terminal the daemon recovered from an orphaned host (`mux/orphan_hosts.rs`), so it is
/// not a workspace the person made.
pub(crate) const WORKSPACE_RECOVERED_CAPABILITY: &str = "workspace-recovered-v1";
pub(crate) const HOME_KIND: &str = "home";
/// `workspace-kind-dock-v1`: the kind of a Dock panel's workspace.
pub(crate) const DOCK_KIND: &str = "dock";
/// The fixed idempotency key and correlation key of the home creation.
pub(crate) const HOME_CREATION_KEY: &str = "home";

pub(crate) fn create_home_schema(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS workspace_kind (
           workspace_id TEXT PRIMARY KEY NOT NULL,
           kind TEXT NOT NULL CHECK(kind IN ('home', 'app', 'dock')),
           app_id TEXT,
           workspace_key TEXT,
           CHECK((kind = 'app') = (app_id IS NOT NULL))
         );",
    )?;
    rebuild_kind_table(transaction)?;
    transaction.execute_batch(
        "CREATE UNIQUE INDEX IF NOT EXISTS workspace_kind_one_home
           ON workspace_kind(kind) WHERE kind = 'home';
         CREATE UNIQUE INDEX IF NOT EXISTS workspace_kind_one_app
           ON workspace_kind(app_id) WHERE kind = 'app';",
    )?;
    Ok(())
}

/// The kind table of older builds allows fewer kinds: only `home` before
/// `app-screens-v1` (`CHECK(kind = 'home')`, no `app_id` or `workspace_key`),
/// `home` and `app` before `workspace-kind-dock-v1`. SQLite cannot change a
/// CHECK, so the table is rebuilt once with every kind; each row keeps its
/// workspace id and fields. Older builds read the new table unchanged: their
/// queries name `kind = 'home'` and `kind = 'app'` only, so a `dock` row reads
/// as a normal workspace there.
fn rebuild_kind_table(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    let sql: Option<String> = transaction
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'workspace_kind'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    let Some(sql) = sql else { return Ok(()) };
    if sql.contains("'dock'") {
        return Ok(());
    }
    let copied = if sql.contains("app_id") {
        "workspace_id, kind, app_id, workspace_key"
    } else {
        "workspace_id, kind"
    };
    transaction.execute_batch(&format!(
        "DROP INDEX IF EXISTS workspace_kind_one_home;
         DROP INDEX IF EXISTS workspace_kind_one_app;
         CREATE TABLE workspace_kind_rebuilt (
           workspace_id TEXT PRIMARY KEY NOT NULL,
           kind TEXT NOT NULL CHECK(kind IN ('home', 'app', 'dock')),
           app_id TEXT,
           workspace_key TEXT,
           CHECK((kind = 'app') = (app_id IS NOT NULL))
         );
         INSERT INTO workspace_kind_rebuilt({copied})
           SELECT {copied} FROM workspace_kind;
         DROP TABLE workspace_kind;
         ALTER TABLE workspace_kind_rebuilt RENAME TO workspace_kind;"
    ))?;
    Ok(())
}

/// The state row an empty workspace creation writes in its own commit.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) enum EmptyWorkspaceMark {
    #[default]
    None,
    Ephemeral,
    Home,
    /// The app workspace of this app (`app-screens-v1`).
    App(String),
    /// A window's Dock panel (`workspace-kind-dock-v1`).
    Dock,
}

impl EmptyWorkspaceMark {
    pub(crate) fn ephemeral(ephemeral: bool) -> Self {
        if ephemeral { Self::Ephemeral } else { Self::None }
    }

    /// The mark a `workspace.create` asks for: `ephemeral: true`, or
    /// `kind: "dock"` (`workspace-kind-dock-v1`), never both (a Dock outlives
    /// a restart). `kind: "normal"` and no field are no mark. The router
    /// refuses a request this refuses before it commits anything, so the
    /// stored intent of a terminal creation always reads back.
    pub(crate) fn of_create(
        fields: &serde_json::Map<String, serde_json::Value>,
    ) -> Result<Self, &'static str> {
        let ephemeral =
            fields.get("ephemeral").and_then(serde_json::Value::as_bool).unwrap_or(false);
        match fields.get("kind").and_then(serde_json::Value::as_str) {
            None | Some("normal") => Ok(Self::ephemeral(ephemeral)),
            Some(DOCK_KIND) if ephemeral => Err("a dock workspace cannot be ephemeral"),
            Some(DOCK_KIND) => Ok(Self::Dock),
            Some(_) => Err("kind must be normal or dock"),
        }
    }

    pub(crate) fn writes(&self) -> bool {
        *self != Self::None
    }

    /// Whether the raw tree reads this mark (`kind`, `app`) from the presentation snapshot. Then
    /// the creation reloads that snapshot after its commit and before it builds its
    /// `workspace-added` entity, so the event names the kind every later tree read names
    /// (`workspace-kind-v1`, `app-screens-v1`): a home announced as `normal` showed as an
    /// ordinary workspace row until the next tree read.
    pub(crate) fn shows_in_tree(&self) -> bool {
        matches!(self, Self::Home | Self::App(_) | Self::Dock)
    }

    /// The field the creation fingerprint carries for this mark.
    pub(crate) fn fingerprint_field(&self) -> Option<(&'static str, serde_json::Value)> {
        match self {
            Self::None => None,
            Self::Ephemeral => Some(("ephemeral", serde_json::Value::Bool(true))),
            Self::Home => Some(("kind", serde_json::Value::String(HOME_KIND.to_string()))),
            Self::App(app) => Some(("app", serde_json::Value::String(app.clone()))),
            Self::Dock => Some(("kind", serde_json::Value::String(DOCK_KIND.to_string()))),
        }
    }

    /// The rows this mark writes in the transaction that creates the
    /// workspace.
    pub(crate) fn write(
        &self,
        transaction: &Transaction<'_>,
        workspace_id: &str,
        workspace_key: &str,
    ) -> anyhow::Result<()> {
        match self {
            Self::None => Ok(()),
            Self::Ephemeral => {
                crate::state::store::mark_workspace_ephemeral(transaction, workspace_id)
            }
            Self::Home => {
                mark_workspace_home(transaction, workspace_id)?;
                place_home_first(transaction, workspace_key)
            }
            Self::App(app) => mark_workspace_app(transaction, workspace_id, workspace_key, app),
            Self::Dock => mark_workspace_dock(transaction, workspace_id, workspace_key).map(|_| ()),
        }
    }
}

/// The kind row of a new app workspace. The row of an earlier workspace of
/// the same app whose workspace closed is replaced (a reopened copy of it
/// comes back as an ordinary workspace); a live one refuses.
fn mark_workspace_app(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    workspace_key: &str,
    app: &str,
) -> anyhow::Result<()> {
    anyhow::ensure!(
        live_app_workspace(transaction, app)?.is_none(),
        "bad request: app {app} already has a workspace"
    );
    transaction.execute("DELETE FROM workspace_kind WHERE kind = 'app' AND app_id = ?1", [app])?;
    transaction.execute(
        "INSERT INTO workspace_kind(workspace_id, kind, app_id, workspace_key)
         VALUES(?1, 'app', ?2, ?3)",
        [workspace_id, app, workspace_key],
    )?;
    Ok(())
}

/// The live app workspace of `app`: its public id and key.
pub(crate) fn live_app_workspace(
    connection: &Connection,
    app: &str,
) -> anyhow::Result<Option<(String, String)>> {
    Ok(connection
        .query_row(
            "SELECT k.workspace_id, rw.workspace_key
             FROM workspace_kind AS k
             JOIN resource_workspaces AS rw ON rw.public_id = k.workspace_id
             WHERE k.kind = 'app' AND k.app_id = ?1 AND rw.deleted_revision IS NULL",
            [app],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
        )
        .optional()?)
}

/// The app of every live app workspace, by workspace key (the raw tree's
/// presentation snapshot). Liveness comes from the workspace registry row,
/// which the staging commit of a new app workspace writes with its kind row,
/// so the workspace's first tree delta already shows its kind (its resource
/// row comes later, with the projection).
pub(crate) fn live_app_workspaces(
    connection: &Connection,
) -> anyhow::Result<std::collections::HashMap<String, String>> {
    let mut statement = connection.prepare(
        "SELECT k.workspace_key, k.app_id
         FROM workspace_kind AS k
         JOIN workspaces AS w ON w.workspace_key = k.workspace_key
         WHERE k.kind = 'app' AND w.tombstoned = 0",
    )?;
    let rows = statement
        .query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?
        .collect::<Result<_, _>>()?;
    Ok(rows)
}

/// The kind row of a Dock panel's workspace. A workspace that has a kind
/// already keeps it (a home or an app workspace is never a Dock). Answers
/// whether it wrote the row.
pub(crate) fn mark_workspace_dock(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    workspace_key: &str,
) -> anyhow::Result<bool> {
    Ok(transaction.execute(
        "INSERT OR IGNORE INTO workspace_kind(workspace_id, kind, workspace_key)
         VALUES(?1, 'dock', ?2)",
        [workspace_id, workspace_key],
    )? > 0)
}

/// The key of every live Dock panel workspace (the raw tree's presentation
/// snapshot), read as [`live_app_workspaces`] reads apps.
pub(crate) fn live_dock_workspaces(
    connection: &Connection,
) -> anyhow::Result<std::collections::HashSet<String>> {
    let mut statement = connection.prepare(
        "SELECT k.workspace_key
         FROM workspace_kind AS k
         JOIN workspaces AS w ON w.workspace_key = k.workspace_key
         WHERE k.kind = 'dock' AND w.tombstoned = 0",
    )?;
    let rows = statement.query_map([], |row| row.get::<_, String>(0))?.collect::<Result<_, _>>()?;
    Ok(rows)
}

fn mark_workspace_home(transaction: &Transaction<'_>, workspace_id: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        live_home(transaction)?.is_none(),
        "bad request: this store already has a home workspace"
    );
    transaction.execute(
        "INSERT INTO workspace_kind(workspace_id, kind) VALUES(?1, 'home')",
        [workspace_id],
    )?;
    Ok(())
}

/// The personal placement of the new home workspace: first and ungrouped,
/// with its `workspace_placement` changes queued into the creation's
/// `session.events` batch. The personal store shares the registry
/// transaction, so `personal_revision` and its journal fact move with it.
fn place_home_first(transaction: &Transaction<'_>, workspace_key: &str) -> anyhow::Result<()> {
    // The creation patch already gave home a last-place row and queued its
    // placement (personal_order::place_created_workspaces). That first
    // upsert is redundant: the upserts queued here follow it in the same
    // batch, so clients end with home at index 0.
    let local = crate::state::values::local_registry_id(transaction)?;
    let groups = crate::state::personal_state_store::workspace_group_snapshots(transaction, None)?;
    WorkspaceRegistry::set_personal_workspace_in(
        transaction,
        &local,
        workspace_key,
        PersonalWorkspaceUpdate { index: Some(0), group: Some(None), ..Default::default() },
    )?;
    // Home moves to the front, across any group with a place: publish the
    // groups whose top_index changed (personal-mixed-order-v1).
    let after = crate::state::personal_state_store::workspace_group_snapshots(transaction, None)?;
    for group in after {
        if !groups.contains(&group) {
            let id = group["id"].as_str().unwrap_or_default().to_string();
            let change = crate::state::store::state_upsert("workspace_group", &id, group);
            crate::state::closed_history_store::queue_change(transaction, &change)?;
        }
    }
    for placement in crate::state::personal_state_store::placement_snapshots(transaction)? {
        let id = crate::state::personal_state_store::placement_id(
            placement["workspace"]["session_id"].as_str().unwrap_or_default(),
            placement["workspace"]["workspace_ref"].as_str().unwrap_or_default(),
        );
        let change = crate::state::store::state_upsert("workspace_placement", &id, placement);
        crate::state::closed_history_store::queue_change(transaction, &change)?;
    }
    Ok(())
}

/// The live home workspace of this store: its public id and key.
pub(crate) fn live_home(connection: &Connection) -> anyhow::Result<Option<(String, String)>> {
    Ok(connection
        .query_row(
            "SELECT k.workspace_id, rw.workspace_key
             FROM workspace_kind AS k
             JOIN resource_workspaces AS rw ON rw.public_id = k.workspace_id
             WHERE k.kind = 'home' AND rw.deleted_revision IS NULL",
            [],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
        )
        .optional()?)
}

/// A refused change to the home workspace.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HomeRuleKind {
    NotClosable,
    PinnedFirst,
}

/// A refused change to the home workspace: the standard resource failure
/// (`home.not_closable`, `home.pinned_first`) and the raw `error_code`
/// (`home_not_closable`, `home_pinned_first`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct HomeRule {
    kind: HomeRuleKind,
    workspace: String,
}

impl HomeRule {
    fn new(kind: HomeRuleKind, workspace: String) -> Self {
        Self { kind, workspace }
    }

    /// The `cmux.protocol/2` catalog error code.
    pub(crate) fn code(&self) -> &'static str {
        match self.kind {
            HomeRuleKind::NotClosable => "home.not_closable",
            HomeRuleKind::PinnedFirst => "home.pinned_first",
        }
    }

    /// The raw protocol `error_code`.
    pub(crate) fn raw_code(&self) -> &'static str {
        match self.kind {
            HomeRuleKind::NotClosable => "home_not_closable",
            HomeRuleKind::PinnedFirst => "home_pinned_first",
        }
    }

    pub(crate) fn workspace(&self) -> &str {
        &self.workspace
    }
}

impl fmt::Display for HomeRule {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (code, workspace) = (self.raw_code(), &self.workspace);
        match self.kind {
            HomeRuleKind::NotClosable => {
                write!(formatter, "{code}: the home workspace {workspace} cannot close")
            }
            HomeRuleKind::PinnedFirst => write!(
                formatter,
                "{code}: the home workspace {workspace} stays first in the top section"
            ),
        }
    }
}

impl std::error::Error for HomeRule {}

/// The standard resource failure of a refused home change.
pub(crate) fn resource_error(error: &anyhow::Error) -> Option<crate::resource::ResourceError> {
    let rule = error.downcast_ref::<HomeRule>()?;
    let details = serde_json::json!({"workspace_id": rule.workspace()});
    Some(crate::resource::ResourceError::new(rule.code(), rule.to_string(), details, false))
}

/// The raw `error_code` of a refused home change.
pub(crate) fn error_code(error: &anyhow::Error) -> Option<String> {
    error.downcast_ref::<HomeRule>().map(|rule| rule.raw_code().to_string())
}

/// Refuse to close the workspace with this key when it is the home.
pub(crate) fn refuse_close_key(connection: &Connection, workspace_key: &str) -> anyhow::Result<()> {
    match live_home(connection)? {
        Some((workspace, key)) if key == workspace_key => {
            Err(HomeRule::new(HomeRuleKind::NotClosable, workspace).into())
        }
        _ => Ok(()),
    }
}

/// Refuse to tombstone the workspace with this public id when it is the
/// home. Every durable workspace close passes here.
pub(crate) fn refuse_close_id(connection: &Connection, workspace_id: &str) -> anyhow::Result<()> {
    match live_home(connection)? {
        Some((workspace, _)) if workspace == workspace_id => {
            Err(HomeRule::new(HomeRuleKind::NotClosable, workspace).into())
        }
        _ => Ok(()),
    }
}

/// Whether the home row of the local session is ungrouped and the first
/// ungrouped row (the top section). Grouped rows may precede it. None for a
/// store without a home, or a home without a row.
pub(crate) fn home_first(connection: &Connection) -> anyhow::Result<Option<(bool, String)>> {
    let Some((workspace, key)) = live_home(connection)? else { return Ok(None) };
    let local = crate::state::values::local_registry_id(connection)?;
    let rows = read_workspaces(connection)?;
    let Some(home) =
        rows.iter().position(|row| row.session_id == local && row.workspace_key == key)
    else {
        return Ok(None);
    };
    let first_ungrouped = rows.iter().position(|row| row.group.is_none());
    // Mixed order: no group slot before Home either.
    let group_before = crate::workspace_registry::personal_store::read_groups(connection)?
        .iter()
        .any(|group| group.top_index.is_some_and(|top| top <= home));
    let first = rows[home].group.is_none() && first_ungrouped == Some(home) && !group_before;
    Ok(Some((first, workspace)))
}

/// After a personal order change: refuse it when it took the home row out
/// of the top section's first slot. `before` is [`home_first`] before the
/// change. The rule judges the change, not the order: an order that already
/// had home elsewhere (a synced order, an older store) does not block every
/// other move (2026-10-20, home at index 13 refused every `workspace.place`).
pub(crate) fn require_home_first(
    connection: &Connection,
    before: Option<(bool, String)>,
) -> anyhow::Result<()> {
    let was_first = before.is_none_or(|(first, _)| first);
    match home_first(connection)? {
        Some((false, workspace)) if was_first => {
            Err(HomeRule::new(HomeRuleKind::PinnedFirst, workspace).into())
        }
        _ => Ok(()),
    }
}
