//! Creation of a conversation tab (`conversation-tabs-v1`, raw
//! `new-conversation-tab`). The frontend browser row and the
//! `conversation_tabs` row commit together; the tab then commits through the
//! frontend browser creation path, under the browser id that commit chose.
//!
//! With an idempotency key (`origin` + `mutation_id`) a retry returns the tab
//! the first request created, and a retry after a crash between the two
//! commits creates the tab under the recorded browser id. A retry after that
//! tab was closed is refused (`frontend_browser_key_closed`) and creates
//! nothing, like `new-frontend-browser-tab` (state/frontend_browser_keys.rs).
//! The key names the request's record and target; the same key with another
//! one is refused. Keyed creations are serialized with the frontend browser ones.
//!
//! `bind-conversation-tab-session` is a compare-and-swap of the agent tab's
//! session, checked and applied in one state commit: one resource revision,
//! a replay record and a `session.events` upsert of the tab. A bind that
//! changes nothing commits nothing.

use crate::Actor;
use serde_json::Map;

use crate::Surface;
use crate::mux::*;
use crate::resource::BrowserPublicId;
use crate::state::commit::StateEffects;
use crate::state::conversation_tabs_store::{
    AgentSessionUnchanged, CONVERSATION_TAB_ENGINE, CONVERSATION_TAB_URL, ConversationTabKey,
    ConversationTabRecord, browser_for_mutation, mark_conversation_tabs_present,
    swap_agent_session, write_conversation_tab,
};
use crate::state::frontend_browser_keys::{
    FrontendBrowserReuse, KEYED_CREATION, browser_committed,
};
use crate::state::prelude::*;
use crate::state::store::StateChanges;
use crate::state::values::fresh_upserts;
use crate::workspace_registry::FrontendBrowserRecord;
use cmux_json::JsonSet as _;

/// Where a new conversation tab goes: a pane (or the focused pane), a
/// workspace, which gets its first screen and pane when it has none (the
/// home workspace starts empty), or a new pane split from a pane
/// (`conversation-tab-split-v1`).
#[derive(Debug, Clone)]
pub(crate) enum ConversationTabTarget {
    Pane(Option<PaneId>),
    Workspace(WorkspaceId),
    /// A new pane split from a pane that holds only the tab ([`TabSplit`]).
    Split(TabSplit),
}

/// A created or replayed conversation tab.
pub(crate) struct ConversationTabOutcome {
    pub(crate) surface: Arc<Surface>,
    pub(crate) replayed: bool,
}

impl Mux {
    pub(crate) fn new_conversation_tab_as(
        self: &Arc<Self>,
        actor: &Actor,
        target: ConversationTabTarget,
        record: ConversationTabRecord,
        mutation: Option<&WorkspaceMutation>,
        size: Option<(u16, u16)>,
        transaction: Option<&str>,
    ) -> anyhow::Result<ConversationTabOutcome> {
        record.validate()?;
        // A new chat tab a person (or `cmux agent open`) waits on: its
        // registry locks go next after the current holder, not behind every
        // busy agent's write.
        let _interactive = interactive_scope();
        let key = mutation.map(|mutation| (mutation.origin.as_str(), mutation.id.as_str()));
        // Held for the whole keyed creation, before every other lock.
        let _serial = key
            .is_some()
            .then(|| KEYED_CREATION.lock().unwrap_or_else(std::sync::PoisonError::into_inner));
        let target_ids = self.conversation_tab_target_ids(&target)?;
        let recorded = match key {
            Some((origin, id)) => {
                self.read_registry_state(|connection| browser_for_mutation(connection, origin, id))?
            }
            None => None,
        };
        let (browser_id, fresh) = match recorded {
            Some(recorded) => {
                anyhow::ensure!(
                    recorded.record.as_ref() == Some(&record)
                        && recorded.target.as_ref().is_none_or(|stored| *stored == target_ids),
                    "idempotency.conflict: the key named another conversation tab request"
                );
                let browser_id = BrowserPublicId::parse(recorded.browser_id)?;
                let content = ContentPublicId::Browser(browser_id.clone());
                if let Some(surface) = self.with_state(|state| {
                    let surface = state.single_placement_of_content(&content)?;
                    state.surfaces.get(&surface).cloned()
                }) {
                    return Ok(ConversationTabOutcome { surface, replayed: true });
                }
                // The key's tab committed and was closed: its browser id is a
                // tombstone, never the content of a second tab.
                if self.read_registry_state(|c| browser_committed(c, browser_id.as_str()))? {
                    return Err(
                        FrontendBrowserReuse::KeyClosed(browser_id.as_str().to_string()).into()
                    );
                }
                (browser_id, false)
            }
            None => (BrowserPublicId::random()?, true),
        };
        if fresh {
            let frontend = FrontendBrowserRecord {
                engine: CONVERSATION_TAB_ENGINE.to_string(),
                url: CONVERSATION_TAB_URL.to_string(),
                title: None,
                favicon_url: None,
                profile_id: None,
                owner: None,
            };
            let id = browser_id.as_str().to_string();
            let key = key.map(|(origin, mutation_id)| ConversationTabKey {
                origin,
                mutation_id,
                target: &target_ids,
            });
            let write =
                |tx: &rusqlite::Transaction<'_>| write_conversation_tab(tx, &id, &record, key);
            let mut registry = self.workspace_registry.lock().unwrap();
            registry.put_frontend_browser(browser_id.as_str(), &frontend, Some(&write))?;
            // The two rows this commit wrote, not a read of every presentation row
            // (mux/tests/new_tab_presentation_cost.rs).
            self.patch_frontend_browser_registered(browser_id.as_str(), &frontend, Some(&record));
        }
        mark_conversation_tabs_present();
        let mut fields = Map::from_iter([(
            "frontend_browser_id".to_string(),
            Value::String(browser_id.as_str().to_string()),
        )]);
        // The created tab's one `tab-added` carries the client's transaction
        // (`conversation-tab-transaction-v1`); a replay above emits nothing.
        if let Some(transaction) = transaction {
            fields.insert(
                FRONTEND_BROWSER_TRANSACTION_FIELD.to_string(),
                Value::String(transaction.to_string()),
            );
        }
        let created = match target {
            ConversationTabTarget::Pane(pane) => self.new_browser_tab_with_fields_as(
                actor,
                CONVERSATION_TAB_URL.to_string(),
                pane,
                size,
                fields,
            ),
            ConversationTabTarget::Workspace(workspace) => {
                self.new_conversation_tab_in(actor, workspace, fields)
            }
            ConversationTabTarget::Split(split) => self.split_tab_pane_with_fields_as(
                actor,
                split,
                CONVERSATION_TAB_URL.to_string(),
                fields,
                size,
            ),
        };
        match created {
            Ok(surface) => {
                self.publish_journal_event();
                Ok(ConversationTabOutcome { surface, replayed: false })
            }
            Err(error) => {
                // A keyed creation keeps its record, so a retry resumes it.
                if key.is_none() {
                    let mut registry = self.workspace_registry.lock().unwrap();
                    if registry.delete_frontend_browser(browser_id.as_str()).is_ok() {
                        self.patch_frontend_browser_deleted(browser_id.as_str());
                    }
                }
                Err(error)
            }
        }
    }

    /// A conversation tab in `workspace`'s active pane, or in a new first
    /// pane of an empty workspace.
    fn new_conversation_tab_in(
        self: &Arc<Self>,
        actor: &Actor,
        workspace: WorkspaceId,
        mut fields: Map<String, Value>,
    ) -> anyhow::Result<Arc<Surface>> {
        let selectors = self
            .ordinary_workspace_selectors(workspace)
            .with_context(|| format!("unknown workspace {workspace}"))?;
        fields.insert("url".into(), Value::String(CONVERSATION_TAB_URL.to_string()));
        let operation = crate::resource::ResourceOperation::TabCreateBrowser;
        let commit =
            self.commit_ordinary_topology_operation_by(actor, operation, selectors, fields)?;
        self.emit_resource_topology_legacy_events(operation, &commit);
        self.ordinary_created_surface(&commit)
    }

    /// The public ids a creation's target names (a key's fingerprint):
    /// numeric ids do not survive a daemon restart.
    fn conversation_tab_target_ids(&self, target: &ConversationTabTarget) -> anyhow::Result<Value> {
        self.with_state(|state| match target {
            ConversationTabTarget::Pane(None) => Ok(serde_json::json!({"pane": null})),
            ConversationTabTarget::Pane(Some(pane)) => {
                let id = state.resource_indexes.pane_ids.get(pane).context("unknown pane")?;
                Ok(serde_json::json!({"pane": id.as_str()}))
            }
            ConversationTabTarget::Split(TabSplit {
                pane, direction, pane_id, split_id, around, sizing, ..
            }) => {
                let id = state.resource_indexes.pane_ids.get(pane).context("unknown pane")?;
                let mut ids =
                    serde_json::json!({"pane": id.as_str(), "split": direction, "pane_id": pane_id});
                if let Some(split_id) = split_id {
                    ids.set("split_id", Value::String(split_id.clone()));
                }
                // `split-around-v1`: by its public id, which survives a restart.
                if let Some(around) = around {
                    let around =
                        state.resource_indexes.split_ids.get(around).context("unknown split")?;
                    ids.set("around_split", Value::String(around.to_string()));
                }
                if let Some(sizing) = sizing {
                    ids.set("sizing", Value::String(sizing.as_str().to_string()));
                }
                Ok(ids)
            }
            ConversationTabTarget::Workspace(workspace) => {
                let id = state
                    .workspace_by_id(*workspace)
                    .map(|item| item.public_id.to_string())
                    .with_context(|| format!("unknown workspace {workspace}"))?;
                Ok(serde_json::json!({"workspace": id}))
            }
        })
    }

    /// `bind-conversation-tab-session`: set an agent tab's acpmux session
    /// to `session` when its current session is `expected` (None: unbound),
    /// and its harness to `harness` when given ([`swap_agent_session`]).
    /// Returns the record and whether the call was a replay (the tab already
    /// had `session` and that harness).
    pub(crate) fn bind_conversation_tab_session_as(
        &self,
        actor: &Actor,
        surface: SurfaceId,
        session: &str,
        expected: Option<&str>,
        harness: Option<&str>,
    ) -> anyhow::Result<(ConversationTabRecord, bool)> {
        let runtime =
            self.surface(surface).ok_or_else(|| anyhow::anyhow!("unknown surface {surface}"))?;
        let identity = runtime.resource_identity();
        let (browser_id, tab_id) = match identity
            .map(|identity| (&identity.content_id, &identity.tab_id))
        {
            Some((ContentPublicId::Browser(id), tab)) => (id.as_str().to_string(), tab.to_string()),
            _ => anyhow::bail!("bad request: surface {surface} is not a conversation tab"),
        };
        let operation = "tab.conversation.bind_session";
        let fingerprint = serde_json::json!({
            "operation": operation, "browser": browser_id, "session": session, "expected": expected,
            "harness": harness,
        });
        let committed = self.commit_state(
            &WorkspaceMutation::local("cmux-tui-conversation-tab", actor.clone()),
            operation,
            &fingerprint,
            None,
            StateEffects { presentation: true, tree: false },
            |transaction, _| {
                swap_agent_session(transaction, &browser_id, session, expected, harness)?;
                let changes = fresh_upserts(transaction, &[], &[], std::slice::from_ref(&tab_id))?;
                Ok(StateChanges::new(serde_json::json!({}), changes))
            },
        );
        let changed = match committed {
            Ok(_) => true,
            Err(error) if error.downcast_ref::<AgentSessionUnchanged>().is_some() => false,
            Err(error) => return Err(error),
        };
        let record = self
            .conversation_tab_of(&runtime)
            .ok_or_else(|| anyhow::anyhow!("surface {surface} lost its conversation record"))?;
        if changed {
            self.emit_tab_changed(surface);
        }
        Ok((record, !changed))
    }

    /// The conversation record of a tab surface, if it is a conversation tab.
    pub(crate) fn conversation_tab_of(&self, surface: &Surface) -> Option<ConversationTabRecord> {
        let identity = surface.resource_identity()?;
        let ContentPublicId::Browser(id) = &identity.content_id else { return None };
        self.presentation_snapshot().conversation_tabs.get(id.as_str()).cloned()
    }

    /// Whether `surface` holds a live chat (bound agent session or conversation tab).
    pub(crate) fn is_live_chat_tab(&self, surface: &Surface) -> bool {
        matches!(
            self.conversation_tab_of(surface),
            Some(
                ConversationTabRecord::AgentSession { session: Some(_), .. }
                    | ConversationTabRecord::Conversation { .. }
            )
        )
    }

    /// Only the person's UI (verified local app, paired iPhone via
    /// `cmux-mobile-host`, paired remote Mac / Cloud VM owner bridge) or the
    /// daemon itself may close a live chat tab.
    pub(crate) fn ensure_live_chat_tabs_not_closed_by(
        &self,
        actor: &Actor,
        surfaces: &[Arc<Surface>],
    ) -> anyhow::Result<()> {
        let allowed = matches!(actor, Actor::Frontend { .. } | Actor::Daemon)
            || matches!(actor, Actor::Peer { id } if id.starts_with("link:") || id == "remote")
            || HUMAN_BRIDGE_CLOSE.with(std::cell::Cell::get);
        if allowed || !surfaces.iter().any(|surface| self.is_live_chat_tab(surface)) {
            return Ok(());
        }
        let derived = match actor {
            Actor::App { .. } => crate::request_origin::RequestOrigin::App,
            _ => crate::request_origin::RequestOrigin::Agent,
        };
        Err(crate::request_origin::forbidden(
            "a live chat tab can only be closed by the user in the cmux app",
            serde_json::json!({
                "derived": derived.wire_name(),
                "required": crate::request_origin::RequestOrigin::User.wire_name(),
                "reason": "live_chat_tab_needs_user",
            }),
        )
        .into())
    }

    /// Drop conversation contents from a `browser.list` result.
    pub(crate) fn retain_browser_pages(&self, browsers: &mut Value) {
        let presentation = self.presentation_snapshot();
        if let Some(items) = browsers.as_array_mut() {
            items.retain(|item| {
                item["id"]
                    .as_str()
                    .is_none_or(|id| !presentation.conversation_tabs.contains_key(id))
            });
        }
    }

    /// `browser.get` of a conversation content is refused (`validation.invalid`).
    pub(crate) fn refuse_conversation_content(&self, browser: &Value) -> Result<(), ResourceError> {
        let conversation = browser["id"]
            .as_str()
            .is_some_and(|id| self.presentation_snapshot().conversation_tabs.contains_key(id));
        if conversation {
            return Err(ResourceError::validation_invalid(
                Some("browser"),
                "a conversation tab is not a browser page",
            ));
        }
        Ok(())
    }

    /// v2 browser operations refuse a conversation tab (`validation.invalid`).
    pub(crate) fn refuse_conversation_browser(
        &self,
        surface: &Surface,
    ) -> Result<(), ResourceError> {
        if self.remote_terminal_id(surface).is_some() {
            return Err(ResourceError::validation_invalid(
                Some("browser"),
                "a remote-terminal tab is not a browser page",
            ));
        }
        match self.conversation_tab_of(surface) {
            Some(_) => Err(ResourceError::validation_invalid(
                Some("browser"),
                "a conversation tab is not a browser page",
            )),
            None => Ok(()),
        }
    }

    /// Raw browser commands refuse a conversation tab (`validation.invalid`).
    pub(crate) fn refuse_conversation_tab(&self, surface: &Surface) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.conversation_tab_of(surface).is_none(),
            "bad request: a conversation tab is not a browser page"
        );
        anyhow::ensure!(
            self.remote_terminal_id(surface).is_none(),
            "bad request: a remote-terminal tab is not a browser page"
        );
        Ok(())
    }
}

thread_local! {
    static HUMAN_BRIDGE_CLOSE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Runs `f` with live-chat-tab close permission for trusted human-UI Unix
/// bridges (`cmux-mobile-host`, owner `cmux-remote` carrier streams) without
/// widening their durable journal [`Actor`].
pub(crate) fn with_human_bridge_close<R>(allowed: bool, f: impl FnOnce() -> R) -> R {
    struct Reset(bool);
    impl Drop for Reset {
        fn drop(&mut self) {
            HUMAN_BRIDGE_CLOSE.with(|cell| cell.set(self.0));
        }
    }
    let previous = HUMAN_BRIDGE_CLOSE.with(|cell| cell.replace(allowed));
    let _reset = Reset(previous);
    f()
}

/// Key-less test form: acts as the daemon (P8 landing 3a).
#[cfg(test)]
#[allow(dead_code, reason = "test convenience")]
impl Mux {
    pub(crate) fn new_conversation_tab(
        self: &Arc<Self>,
        target: ConversationTabTarget,
        record: ConversationTabRecord,
        mutation: Option<&WorkspaceMutation>,
        size: Option<(u16, u16)>,
    ) -> anyhow::Result<ConversationTabOutcome> {
        self.new_conversation_tab_as(&Actor::Daemon, target, record, mutation, size, None)
    }
}
