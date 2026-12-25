//! Incognito workspaces stay off remote devices (#31210; design/spaces.md
//! "Incognito": nothing of the window shows outside it).
//!
//! A phone reaches this socket through a splice (the Mac app's daemon lane,
//! cmux-mobile-host), which marks its `set-client-info` `remote: true`
//! (`ClientRecord::remote_device`). It sends any command or `cmux.protocol/2`
//! operation the Mac app sends (T45, Aziz: "remove every single thing that
//! blocks the phone from doing something on the mac"). For such a connection
//! the daemon only keeps the incognito workspaces from it:
//!
//! - refuses a request that names an object of an ephemeral workspace (the
//!   workspace, its key or name, a screen, pane, tab or terminal of it, its
//!   sidebar item), or names a target by `current` or `name:` while one
//!   exists, with the answer an unknown object gets, so its existence is not
//!   revealed;
//! - refuses a command, or an operation that would act on the current
//!   workspace ([`defaults_to_current`]), that names no target at all while
//!   the Mac's current workspace is incognito, unless the command never acts
//!   on the current workspace ([`NO_CURRENT_TARGET`]);
//! - refuses, while a workspace is incognito, every operation the
//!   connection's own handler answers without pruning it, but the reviewed
//!   few that answer nothing of the session's workspaces or whose stream is
//!   filtered item by item ([`held_while_incognito`]);
//! - leaves the rows that name such an object out of a reply, at any depth
//!   (`list-workspaces`, `ids`, `list-terminals`, `list-clients`, ...);
//! - drops the subscription events that name such an object, and leaves out
//!   of every `cmux.protocol/2` stream item the rows that name one, judged
//!   again at each item ([`StreamFilter`]), so a stream opened before a
//!   workspace turned incognito never carries it; a stream that cannot be
//!   pruned (a rendered sidebar) ends instead.
//!
//! The Mac app's own connections are not remote devices and see everything.
//! Nothing here allows a command, operation or field: it only narrows what a
//! remote device is answered.

use std::collections::HashSet;

use serde_json::Value;
use serde_json::json;

use crate::Mux;
use crate::panic_free::RecoverPoison;
use crate::resource::ResourceOperation;
use crate::server::cmd_subscribe::Judged;

/// Commands that never act on the Mac's current workspace when they name no
/// target: reads of the whole session, the connection's own settings, and
/// creating a new workspace or group. Any other command that names no target
/// is refused while the current workspace is incognito (fail closed).
const NO_CURRENT_TARGET: [&str; 40] = [
    "identify",
    "describe-api",
    "api-describe",
    "api-list",
    "api-llms",
    "ping",
    "server-stats",
    "set-client-info",
    "list-clients",
    "list-workspaces",
    "list-workspace-groups",
    "list-tab-groups",
    "list-saved-tab-groups",
    "list-saved-screen-groups",
    "list-notifications",
    "list-personal",
    "list-agents",
    "list-terminals",
    "machine-usage",
    "machine-listening-tcp",
    "ids",
    "subscribe",
    "terminal-events",
    "get-cell-pixels",
    "set-cell-pixels",
    "get-host-size-policy",
    "set-host-size-policy",
    "create-workspace",
    "new-workspace",
    "create-workspace-group",
    "update-workspace-group",
    "delete-workspace-group",
    "move-workspace-group",
    "get-frontend-projection",
    "put-frontend-projection",
    "client-focus",
    "report-focus",
    "set-personal-workspace",
    "set-window-title",
    "clear-window-title",
];

/// The object families a field can name (`workspace`, `destination_pane`,
/// `surfaces`, `tab_resource_id`, `workspace_key`, `group`, `split`, ...).
const FAMILIES: [&str; 11] = [
    "workspace",
    "screen",
    "pane",
    "surface",
    "tab",
    "terminal",
    "target",
    "key",
    "resource",
    "group",
    "split",
];
const SUFFIXES: [&str; 6] = ["", "s", "_id", "_ids", "_key", "_keys"];

/// Fields that name a split by its id, exactly as spelled: `set-row-heights`
/// takes its `column` and each height's `row`, `move-tab` its
/// `after_column`. Never widened by suffix or prefix: `rows` and `cols` are
/// terminal sizes.
const SPLIT_KEYS: [&str; 3] = ["column", "row", "after_column"];

/// Reply lists of bare surface ids under a key no family names
/// (`list-clients`' `attached`): their hidden ids are left out.
const SURFACE_LIST_KEYS: [&str; 1] = ["attached"];

/// The prefix of a workspace's sidebar item id (`itm_w_<session>_<workspace>`).
const ITEM_PREFIX: &str = "itm_w_";

/// The operations of `cmux.protocol/2` a connection's own handler answers
/// (`resource_trust.rs` `handles_resource_connection_operation`) that a
/// remote device is still answered while a live
/// workspace is incognito: each acts on the connection itself, on what it
/// names (which [`refuse_line`] judges first) or on a conversation, and its
/// reply is pruned or names nothing else; or it is a stream whose every item
/// leaves out what names a hidden object ([`StreamFilter`]). Reviewed one by
/// one: every other operation those handlers answer leaves them without
/// `prune_reply`, so [`held_while_incognito`] refuses it.
const ANSWERED_WHILE_INCOGNITO: [ResourceOperation; 26] = [
    // Filtered item by item (`session_event_stream.rs`, `journal_stream.rs`,
    // `conversation_events.rs`).
    ResourceOperation::SessionEvents,
    ResourceOperation::SessionJournalSubscribe,
    ResourceOperation::ConversationEvents,
    ResourceOperation::TerminalAttach,
    ResourceOperation::BrowserAttach,
    // Their replies, a client's snapshot or one terminal's, are pruned
    // (`resource_connection.rs`), as `list-clients`' is.
    ResourceOperation::ClientList,
    ResourceOperation::ClientGet,
    ResourceOperation::ClientMetadataUpdate,
    ResourceOperation::ClientSizingSet,
    ResourceOperation::ClientSizingRelease,
    ResourceOperation::ClientCellPixelsSet,
    ResourceOperation::TerminalRendererGrantCreate,
    ResourceOperation::TerminalViewerResize,
    ResourceOperation::TerminalViewerRelease,
    ResourceOperation::BrowserViewerResize,
    ResourceOperation::BrowserViewerRelease,
    // A client by its id; the reply is empty.
    ResourceOperation::ClientDetach,
    ResourceOperation::RequestCancel,
    ResourceOperation::StreamCancel,
    // A conversation's reads and writes, their replies pruned
    // (`conversation_resource.rs`).
    ResourceOperation::ConversationList,
    ResourceOperation::ConversationGet,
    ResourceOperation::ConversationHistory,
    ResourceOperation::ConversationSearch,
    ResourceOperation::ConversationSend,
    ResourceOperation::ConversationTyping,
    ResourceOperation::ConversationDraft,
];

/// Whether a remote device is refused `operation` while a live workspace is
/// incognito: the connection's own handler answers it from the session's
/// state, its answer or stream leaves that handler without `prune_reply`,
/// and it is none of [`ANSWERED_WHILE_INCOGNITO`]: the journal's reads and
/// writes (but its filtered stream) and the rendered sidebar. None of them
/// was ever answered to a phone before T45 (the old remote allowlist named
/// seven operations, none of them). Everything else is answered through
/// `prune_reply` (the router, `git_lane.rs`, the commands) and named objects
/// are judged by [`Hidden::refusal`].
pub(super) fn held_while_incognito(operation: ResourceOperation) -> bool {
    super::resource_trust::handles_resource_connection_operation(operation)
        && !ANSWERED_WHILE_INCOGNITO.contains(&operation)
        && !reads_no_workspace(operation)
}

/// Whether the connection's own handler answers `operation` from a service
/// that never reads the session's workspaces: the Cloud API (the request's
/// own credential), the Chief's brain and registry, participant avatars,
/// language packs, and the pairing and origin steps (which a remote device
/// may not take: `origin_gate.rs`). Its answer names no workspace.
fn reads_no_workspace(operation: ResourceOperation) -> bool {
    super::cloud_api::handles(operation)
        || super::chief_control::handles(operation)
        || super::chief_registry_resource::handles(operation)
        || super::participant_avatars::handles(operation)
        || matches!(
            operation,
            ResourceOperation::LanguagePacksEnsure
                | ResourceOperation::PairingRequestList
                | ResourceOperation::PairingRequestResolve
                | ResourceOperation::OriginConfirmationIssue
        )
}

/// Whether the `cmux.protocol/2` operation named `operation` acts on the
/// Mac's current workspace when its request names no target: the catalog
/// gives it an optional workspace, screen, pane, tab or terminal selector
/// (`pane.create`, `terminal.list`, `git.status`, ...). Such a request from a
/// remote device is refused while the current workspace is incognito, as a
/// command that names no target is ([`NO_CURRENT_TARGET`]).
fn defaults_to_current(operation: &str) -> bool {
    static OPERATIONS: std::sync::OnceLock<HashSet<String>> = std::sync::OnceLock::new();
    let operations = OPERATIONS.get_or_init(|| {
        let catalog = crate::apps::envelope::catalog();
        let operations = catalog["operations"].as_object().into_iter().flatten();
        operations
            .filter(|(_, descriptor)| {
                let selectors = descriptor["params"]["selectors"].as_object();
                selectors.into_iter().flatten().any(|(selector, need)| {
                    REF_KINDS.contains(&selector.as_str()) && need == "optional"
                })
            })
            .map(|(name, _)| name.clone())
            .collect()
    });
    operations.contains(operation)
}

/// The kinds an object names by its `value` (a sidebar item's `ref`) or,
/// in an `ids` row, its `id` and `short_id`.
const REF_KINDS: [&str; 6] = ["workspace", "screen", "pane", "surface", "tab", "terminal"];

/// The family field `key` names an object of: a family, with an optional
/// suffix and an optional `<anything>_` prefix. `workspace_revision`,
/// `terminal_revision` and other counters name none.
fn key_family(key: &str) -> Option<&'static str> {
    if SPLIT_KEYS.contains(&key) {
        return Some("split");
    }
    FAMILIES.into_iter().find(|family| {
        SUFFIXES.iter().any(|suffix| {
            let tail = format!("{family}{suffix}");
            key == tail
                || key
                    .strip_suffix(tail.as_str())
                    .is_some_and(|prefix| !prefix.is_empty() && prefix.ends_with('_'))
        })
    })
}

fn is_target_key(key: &str) -> bool {
    key_family(key).is_some()
}

/// Split ids (`set-split-ratio`) of a screen's layout.
fn split_ids(node: &crate::model::Node, out: &mut Vec<u64>) {
    if let crate::model::Node::Split { id, a, b, .. } = node {
        out.push(*id);
        split_ids(a, out);
        split_ids(b, out);
    }
}

/// The objects of the live ephemeral workspaces, by every id a client can
/// name them with.
#[derive(Default)]
pub(super) struct Hidden {
    /// Workspace, screen, pane and tab (surface) slot ids: one id space.
    numbers: HashSet<u64>,
    /// Split ids, matched only in `split` fields.
    splits: HashSet<u64>,
    /// Public ids, workspace keys, short ids, terminal ids and tab and
    /// screen group ids.
    names: HashSet<String>,
    /// The hidden workspaces' names: a request naming one is refused (a
    /// bare-name selector), but a reply row is not judged by them.
    labels: HashSet<String>,
    /// Saved tab and screen groups saved from an incognito workspace's
    /// group (`store::incognito_saved`): their records keep its members'
    /// titles, directories and URLs, and reopening one recreates them.
    saved: HashSet<String>,
    /// Notifications of a hidden workspace or terminal, by public id (random,
    /// so matched in any field): a terminal-less one names its workspace
    /// only in state a reply row leaves out.
    notifications: HashSet<String>,
    /// The hidden workspaces' public ids, which their sidebar items' ids end
    /// in ([`Hidden::is_hidden_item`]).
    workspaces: HashSet<String>,
    /// The Mac's current workspace is incognito.
    current_hidden: bool,
    /// The registry could not say which workspaces are ephemeral: hide
    /// every workspace object (fail closed).
    all: bool,
}

/// Whether `client` is a remote device's connection.
pub(super) fn is_remote_device(mux: &Mux, client: u64) -> bool {
    if mux.input_lane.on() {
        // The published facts, never the registry lock (R-DAEMON-STATE S1).
        let facts = mux.control_clients().state.load().recover_poison();
        return facts.clients.get(&client).is_some_and(|connection| connection.remote_device);
    }
    let state = mux.control_clients().state.lock().recover_poison();
    state.clients.get(&client).is_some_and(|record| record.remote_device)
}

/// What `client` must not see, or None when it may see everything (it is
/// not a remote device, or no workspace is incognito).
fn for_client(mux: &Mux, client: u64) -> Option<Hidden> {
    if !is_remote_device(mux, client) {
        return None;
    }
    hidden(mux)
}

/// The sessions whose reads of the ephemeral workspaces fail, as a registry error does, and
/// how many reads failed since: a test's own mux, read on any thread (a subscription's too).
#[cfg(test)]
static FAIL_EPHEMERAL_READ_FOR_TEST: std::sync::Mutex<std::collections::BTreeMap<String, usize>> =
    std::sync::Mutex::new(std::collections::BTreeMap::new());

/// Make `mux`'s reads of the ephemeral workspaces fail (`fail`) or answer again.
#[cfg(test)]
pub(super) fn fail_ephemeral_reads_for_test(mux: &Mux, fail: bool) {
    let mut failing = FAIL_EPHEMERAL_READ_FOR_TEST.lock().recover_poison();
    if fail {
        failing.insert(mux.session.clone(), 0);
    } else {
        failing.remove(&mux.session);
    }
}

/// How many of `mux`'s reads failed since [`fail_ephemeral_reads_for_test`].
#[cfg(test)]
pub(super) fn failed_ephemeral_reads_for_test(mux: &Mux) -> usize {
    FAIL_EPHEMERAL_READ_FOR_TEST.lock().recover_poison().get(&mux.session).copied().unwrap_or(0)
}

/// The objects of the live ephemeral workspaces, or None when there are none.
pub(super) fn hidden(mux: &Mux) -> Option<Hidden> {
    // The registry lock is released before the state lock is taken.
    let read = mux.read_registry_state(crate::state::store::ephemeral_workspaces);
    #[cfg(test)]
    let read = read.and_then(|ephemeral| {
        let mut failing = FAIL_EPHEMERAL_READ_FOR_TEST.lock().recover_poison();
        if let Some(failed) = failing.get_mut(&mux.session) {
            *failed += 1;
            anyhow::bail!("a failed read (test)");
        }
        Ok(ephemeral)
    });
    let ephemeral: HashSet<String> = match read {
        Ok(ephemeral) => ephemeral.into_iter().collect(),
        Err(error) => {
            eprintln!(
                "cmux-tui: could not list incognito workspaces for a remote device: {error:#}"
            );
            return Some(Hidden { all: true, current_hidden: true, ..Hidden::default() });
        }
    };
    let saved = crate::state::store::incognito_saved();
    if ephemeral.is_empty() && saved.is_empty() {
        return None;
    }
    for workspace in &ephemeral {
        crate::state::store::note_ephemeral(workspace);
    }
    // Taken before the state lock, as `tree_decorations` does.
    let presentation = mux.presentation_snapshot();
    let mut hidden = Hidden::default();
    mux.with_state(|state| {
        let indexes = &state.resource_indexes;
        let mut numbers = Vec::new();
        for (index, workspace) in state.workspaces.iter().enumerate() {
            if !ephemeral.contains(workspace.public_id.as_str()) {
                continue;
            }
            hidden.current_hidden |= index == state.active_workspace;
            hidden.names.insert(workspace.public_id.as_str().to_string());
            hidden.workspaces.insert(workspace.public_id.as_str().to_string());
            hidden.names.insert(workspace.key.clone());
            hidden.labels.insert(workspace.name.clone());
            numbers.push(workspace.id);
            for run in crate::mux::workspace_screen_groups(workspace, &presentation.screens) {
                hidden.names.insert(run.group.id);
            }
            for screen in &workspace.screens {
                numbers.push(screen.id);
                let mut splits = Vec::new();
                split_ids(&screen.root, &mut splits);
                for split in splits {
                    if let Some(id) = indexes.split_ids.get(&split) {
                        hidden.names.insert(id.as_str().to_string());
                    }
                    hidden.splits.insert(split);
                }
                if let Some(id) = indexes.screen_ids.get(&screen.id) {
                    hidden.names.insert(id.as_str().to_string());
                }
                for pane in screen.root.pane_ids_vec() {
                    numbers.push(pane);
                    if let Some(id) = indexes.pane_ids.get(&pane) {
                        hidden.names.insert(id.as_str().to_string());
                    }
                    for run in crate::mux::pane_tab_groups(state, &presentation, pane) {
                        hidden.names.insert(run.group.id);
                    }
                    for surface in state.panes.get(&pane).into_iter().flat_map(|pane| &pane.tabs) {
                        numbers.push(*surface);
                        if let Some(id) = indexes.tab_ids.get(surface) {
                            hidden.names.insert(id.as_str().to_string());
                        }
                        if let Some(id) = indexes.content_ids.get(surface) {
                            hidden.names.insert(id.as_str().to_string());
                        }
                        let identity = state
                            .surfaces
                            .get(surface)
                            .and_then(|surface| surface.terminal_host_identity());
                        if let Some(identity) = identity {
                            hidden.names.insert(identity.terminal_id);
                        }
                    }
                }
            }
        }
        let short_ids = super::tree_json::tree_short_ids(state);
        for number in numbers {
            if let Some(short) = short_ids.get(&number) {
                hidden.names.insert(short.clone());
            }
            hidden.numbers.insert(number);
        }
    });
    // A live group of a hidden workspace: its saved record too (noted, so it
    // stays hidden once the workspace closes).
    let tab_groups = presentation.tab_groups.groups.values().map(|g| (&g.pane_id, &g.saved_id));
    let screen_groups =
        presentation.screens.groups.values().map(|g| (&g.workspace_key, &g.saved_id));
    for (owner, saved_id) in tab_groups.chain(screen_groups) {
        if let Some(saved_id) = saved_id.as_ref().filter(|_| hidden.names.contains(owner)) {
            crate::state::store::note_incognito_saved(saved_id);
            hidden.saved.insert(saved_id.clone());
        }
    }
    hidden.saved.extend(saved);
    for notification in mux.resource_notifications(256) {
        let workspace = notification.workspace_id.as_ref().map(|id| id.as_str());
        let terminal = notification.terminal_id.as_ref().map(|id| id.as_str());
        if workspace.into_iter().chain(terminal).any(|id| hidden.names.contains(id)) {
            hidden.notifications.insert(notification.id.as_str().to_string());
        }
    }
    Some(hidden)
}

impl Hidden {
    /// Whether `value`, the value of field `key`, names a hidden object.
    fn names(&self, key: &str, value: &Value) -> bool {
        match value {
            Value::Number(number) => number.as_u64().is_some_and(|number| {
                let numbers =
                    if key_family(key) == Some("split") { &self.splits } else { &self.numbers };
                self.all || numbers.contains(&number)
            }),
            Value::String(text) => self.all || self.names.contains(text) || self.is_saved(text),
            Value::Array(values) => values.iter().any(|value| self.names(key, value)),
            _ => false,
        }
    }

    /// Whether `text` is the id of a hidden saved group, notification or
    /// workspace sidebar item ([`Hidden::is_hidden_item`]). Failing closed,
    /// any saved group's id (`saved_...`, `ssaved_...`) is.
    fn is_saved(&self, text: &str) -> bool {
        self.saved.contains(text)
            || self.notifications.contains(text)
            || self.is_hidden_item(text)
            || (self.all && (text.starts_with("saved_") || text.starts_with("ssaved_")))
    }

    /// Whether `text` is the sidebar item of a hidden workspace:
    /// `itm_w_<session>_<workspace public id>` (cmux-layout-reducer
    /// `sidebar_doc/model.rs`), which `sidebar.move` and other item operations
    /// name in a field no family names. Its prefix names nothing else, so it
    /// is matched in any field; failing closed, any workspace item is.
    fn is_hidden_item(&self, text: &str) -> bool {
        text.strip_prefix(ITEM_PREFIX).is_some_and(|rest| {
            self.all
                || self.workspaces.iter().any(|workspace| {
                    rest.strip_suffix(workspace.as_str()).is_some_and(|at| at.ends_with('_'))
                })
        })
    }

    /// Whether `value` holds, at any depth and in any field, a hidden saved
    /// group's id (a saved-group row's `id`, a request's `saved`, a live
    /// group's `saved_id`). Saved ids are random, so no other value matches.
    fn mentions_saved(&self, value: &Value) -> bool {
        self.saved_in(value).is_some()
    }

    /// The hidden saved group's id `value` holds, at any depth.
    fn saved_in<'a>(&self, value: &'a Value) -> Option<&'a str> {
        match value {
            Value::String(text) => self.is_saved(text).then_some(text.as_str()),
            Value::Array(values) => values.iter().find_map(|value| self.saved_in(value)),
            Value::Object(object) => object.values().find_map(|value| self.saved_in(value)),
            _ => None,
        }
    }

    /// Whether `value`, in a request's field `key`, names a hidden object or
    /// picks one the daemon resolves (`current`, a `name:` or bare-name
    /// selector).
    fn names_in_request(&self, key: &str, value: &Value) -> bool {
        match value {
            // A `key`/`keys` field is a workspace key (matched exactly) or
            // keyboard input (`send-key`), never a name selector: an
            // incognito workspace named `enter` must not stop typing.
            Value::String(_) if key_family(key) == Some("key") => self.names(key, value),
            Value::String(text) => {
                self.names(key, value)
                    || text == "current"
                    || text.starts_with("name:")
                    || self.labels.contains(text)
            }
            Value::Array(values) => values.iter().any(|value| self.names_in_request(key, value)),
            other => self.names(key, other),
        }
    }

    /// Whether row or event `object` names a hidden object in one of its
    /// own fields or in an object it holds (not in its lists, which are
    /// pruned row by row). An `ids` row names its object by `kind`, `id` and
    /// `short_id`; a sidebar item's `ref` by `kind` and `value`.
    fn row_named(&self, object: &serde_json::Map<String, Value>) -> bool {
        // An `ids` row or sidebar ref names its kind in `kind`; a
        // `session.events` change in `resource`.
        let kinds = ["kind", "resource"].map(|key| object.get(key).and_then(Value::as_str));
        let id_row = kinds.iter().flatten().any(|kind| REF_KINDS.contains(kind));
        // A closed incognito workspace's late row (a delta's delete) names it
        // by an id only this process's note of it knows.
        let closed = kinds.contains(&Some("workspace"))
            && object
                .get("id")
                .and_then(Value::as_str)
                .is_some_and(crate::state::store::was_ephemeral);
        closed
            || object.iter().any(|(key, value)| {
                ((is_target_key(key) && self.names(key, value))
                    || (id_row
                        && matches!(key.as_str(), "id" | "short_id" | "value")
                        && (self.names(key, value) || self.names(key, &unqualified(value)))))
                    || self.mentions_saved(value)
                    || value.as_object().is_some_and(|inner| self.row_named(inner))
            })
    }

    /// The target field and value anywhere in a request (a v2 line's
    /// `params` included) that name a hidden object.
    fn named_in_request<'a>(&self, request: &'a Value) -> Option<(&'a str, &'a Value)> {
        match request {
            Value::Object(object) => {
                // A sidebar item's `ref` (`sidebar_layout.update`'s op).
                let kind = object.get("kind").and_then(Value::as_str);
                if let (Some(kind), Some(value)) = (kind, object.get("value"))
                    && REF_KINDS.contains(&kind)
                    && (self.names_in_request(kind, value) || self.names(kind, &unqualified(value)))
                {
                    return Some((kind, value));
                }
                self.named_in_object(object)
            }
            Value::Array(values) => values.iter().find_map(|value| self.named_in_request(value)),
            _ => None,
        }
    }

    fn named_in_object<'a>(
        &self,
        object: &'a serde_json::Map<String, Value>,
    ) -> Option<(&'a str, &'a Value)> {
        object.iter().find_map(|(key, value)| {
            if is_target_key(key) && self.names_in_request(key, value) {
                return Some((key.as_str(), value));
            }
            self.named_in_request(value)
        })
    }

    /// Whether a command names any target (an id or a selector in a target
    /// field; never the request's own `id`).
    fn names_a_target(request: &Value) -> bool {
        fn selector(value: &Value) -> bool {
            match value {
                Value::Number(_) => true,
                Value::String(text) => !text.is_empty(),
                Value::Array(values) => values.iter().any(selector),
                _ => false,
            }
        }
        fn walk(value: &Value) -> bool {
            match value {
                Value::Object(object) => object
                    .iter()
                    .any(|(key, value)| (is_target_key(key) && selector(value)) || walk(value)),
                Value::Array(values) => values.iter().any(walk),
                _ => false,
            }
        }
        request.as_object().is_some_and(|object| {
            object
                .iter()
                .filter(|(key, _)| key.as_str() != "id")
                .any(|(key, value)| (is_target_key(key) && selector(value)) || walk(value))
        })
    }

    /// Whether a subscription event names a hidden object.
    pub(super) fn hides_event(&self, event: &Value) -> bool {
        event.as_object().is_some_and(|object| self.row_named(object))
    }

    /// Leave out of `reply` every row (an object in a list, at any depth)
    /// and every listed id that names a hidden object.
    pub(super) fn prune_reply(&self, reply: &mut Value) {
        match reply {
            Value::Object(object) => {
                for (key, value) in object.iter_mut() {
                    let key = key.as_str();
                    if let Value::Array(rows) = value {
                        let ids = is_target_key(key) || SURFACE_LIST_KEYS.contains(&key);
                        rows.retain(|row| match row {
                            Value::Object(row) => !self.row_named(row),
                            // A hidden workspace's sidebar item id, in any list.
                            Value::String(id) if self.is_hidden_item(id) => false,
                            scalar => !(ids && self.names(key, scalar)),
                        });
                    }
                    self.prune_reply(value);
                }
            }
            Value::Array(values) => values.iter_mut().for_each(|value| self.prune_reply(value)),
            _ => {}
        }
    }

    /// The ids of `other` join these: a closed incognito workspace's late
    /// events stay hidden on a subscription that saw it.
    pub(super) fn absorb(&mut self, other: Option<Hidden>) {
        let Some(other) = other else {
            self.all = false;
            self.current_hidden = false;
            return;
        };
        self.numbers.extend(other.numbers);
        self.splits.extend(other.splits);
        self.names.extend(other.names);
        self.saved.extend(other.saved);
        self.workspaces.extend(other.workspaces);
        self.labels = other.labels;
        self.current_hidden = other.current_hidden;
        self.all = other.all;
    }
}

/// A sidebar ref's value without its session (`<session>:ws_...`).
fn unqualified(value: &Value) -> Value {
    match value.as_str().and_then(|text| text.rsplit_once(':')) {
        Some((_, id)) => Value::String(id.to_string()),
        None => value.clone(),
    }
}

/// The kind word an unknown-object answer uses for field `key`.
fn kind_of(key: &str) -> &'static str {
    match key_family(key) {
        Some("screen") => "screen",
        Some("pane" | "target") => "pane",
        Some("terminal") => "terminal",
        Some("surface" | "tab") => "surface",
        Some("group") => "group",
        Some("split") => "split",
        _ => "workspace",
    }
}

/// Answer a remote device's line before it is parsed or dispatched when it
/// is a request about an incognito workspace (answered as an unknown
/// object), or, while one is incognito, an operation whose answer is not
/// pruned ([`held_while_incognito`]). Some(keep_open) when answered, None to
/// go on.
pub(super) fn refuse_line(
    mux: &Mux,
    client: u64,
    message: &str,
    writer: &super::MessageWriter,
) -> Option<bool> {
    if !is_remote_device(mux, client) {
        return None;
    }
    let request = serde_json::from_str::<Value>(message).ok()?;
    let resource = request.get("protocol").is_some();
    let hidden = hidden(mux)?;
    let operation = request.get("operation").and_then(Value::as_str).unwrap_or_default();
    let held = serde_json::from_value(Value::from(operation)).is_ok_and(held_while_incognito);
    if resource && held && hidden.hides_a_workspace() {
        let error = crate::resource::ResourceError::new(
            "origin.forbidden",
            format!(
                "{operation} is not available to a remote device while a workspace is incognito"
            ),
            json!({
                "derived": super::origin_gate::derived_origin(mux, client).wire_name(),
                "reason": "incognito_unpruned",
            }),
            false,
        );
        let response = crate::resource_router::malformed_resource_response(message, error);
        return Some(writer.send_control(&response).is_ok());
    }
    let (kind, selector) = hidden.refusal(&request, resource)?;
    if resource {
        let scope = match kind {
            "surface" => "tab",
            "group" | "saved group" => "tab_group",
            kind => kind,
        };
        let error = crate::resource::ResourceError::not_found(scope, &selector);
        let response = crate::resource_router::malformed_resource_response(message, error);
        return Some(writer.send_control(&response).is_ok());
    }
    let id = request.get("id").cloned();
    Some(super::responses::send_request_error(writer, id, &format!("unknown {kind} {selector}")))
}

impl Hidden {
    /// Whether the workspace with public id `public_id` is kept from the
    /// device (`list-workspaces` `limit` leaves it out before it counts).
    pub(super) fn hides_workspace(&self, public_id: &str) -> bool {
        self.all || self.names.contains(public_id)
    }

    /// Whether a live workspace is kept from the device (or, failing closed,
    /// every one is): what the [`held_while_incognito`] operations would
    /// carry. A saved group alone is not; those reads list no saved group.
    fn hides_a_workspace(&self) -> bool {
        self.all || !self.workspaces.is_empty()
    }

    /// Whether this view keeps from the device everything `later` keeps
    /// from it: a reply read with it leaves out all that `later` would.
    fn covers(&self, later: &Hidden) -> bool {
        self.all || (!later.all && later.names.is_subset(&self.names))
    }

    /// Why a remote device's `request` is refused: the kind and selector of
    /// the hidden object it names, or the current workspace when it names
    /// none and acts on an incognito current workspace.
    fn refusal(&self, request: &Value, resource: bool) -> Option<(&'static str, String)> {
        let saved = self.saved_in(request).map(str::to_string);
        let refused = match self.named_in_request(request) {
            Some((key, value)) => (
                kind_of(key),
                match value {
                    Value::String(text) => text.clone(),
                    other => other.to_string(),
                },
            ),
            // `reopen-saved-tab-group`, `delete-saved-screen-group`, ... by a
            // saved group of an incognito workspace; `sidebar.move` by its item.
            None if saved.is_some() => {
                let saved = saved.unwrap_or_default();
                let item = saved.starts_with(ITEM_PREFIX);
                (if item { "workspace" } else { "saved group" }, saved)
            }
            None => {
                let acts_on_current = if resource {
                    // A request's `idempotency_key` names no object: only its params are read.
                    let operation =
                        request.get("operation").and_then(Value::as_str).unwrap_or_default();
                    defaults_to_current(operation)
                        && !request.get("params").is_some_and(Hidden::names_a_target)
                } else {
                    let command = request.get("cmd").and_then(Value::as_str).unwrap_or_default();
                    !NO_CURRENT_TARGET.contains(&command) && !Hidden::names_a_target(request)
                };
                if !self.current_hidden || !acts_on_current {
                    return None;
                }
                ("workspace", "current".to_string())
            }
        };
        Some(refused)
    }
}

/// A remote device's command line, kept to be judged again when it is
/// dispatched: a command the connection's scheduler queued runs after the
/// Mac may have switched to, or opened, an incognito workspace.
pub(super) fn line_to_recheck(mux: &Mux, client: u64, message: &str) -> Option<String> {
    is_remote_device(mux, client).then(|| message.to_string())
}

/// The refusal of a remote device's command line at dispatch, judged against
/// the incognito workspaces of that moment, as [`refuse_line`] judged it on
/// arrival.
pub(super) fn recheck(mux: &Mux, line: &str) -> Option<String> {
    let request = serde_json::from_str::<Value>(line).ok()?;
    let (kind, selector) = hidden(mux)?.refusal(&request, false)?;
    Some(format!("unknown {kind} {selector}"))
}

/// What a remote device's `list-workspaces` with `known` is judged against
/// (hq#8813): None when `client` may see every change (it is not a remote
/// device, or no workspace of this process was ever incognito), else what
/// it must not see. The daemon's tree revision counts every change, an
/// incognito tab's title too, so such a client gets a digest of the rows it
/// is answered instead, and a change it cannot see never moves it.
pub(super) fn list_view(mux: &Mux, client: u64) -> Option<Hidden> {
    if !is_remote_device(mux, client) {
        return None;
    }
    let hidden = hidden(mux);
    (hidden.is_some() || crate::state::store::any_ephemeral_noted())
        .then(|| hidden.unwrap_or_default())
}

/// A remote device's `list-workspaces` with `known` or `limit`, read by
/// `read` with one view of what the device may see, for its rows, `total`
/// and revision alike. The view is read again after the reply: a workspace
/// that turned incognito meanwhile was read as visible, so the reply is read
/// again with the new view rather than pruned afterwards, which would leave
/// it counted in `total` or the digest. The reply is pruned here with the
/// view it was read with, so the dispatcher's later prune is skipped for it
/// (`handle_command_with_cancellation`). A view that keeps changing fails.
pub(super) fn list_with_one_view(
    mux: &Mux,
    client: u64,
    mut read: impl FnMut(Option<&Hidden>) -> anyhow::Result<Value>,
) -> anyhow::Result<Value> {
    let mut view = list_view(mux, client);
    for _ in 0..4 {
        let mut reply = read(view.as_ref())?;
        let later = list_view(mux, client);
        let empty = Hidden::default();
        let held = view.as_ref().unwrap_or(&empty);
        if later.as_ref().is_none_or(|later| held.covers(later)) {
            if let Some(view) = &view {
                view.prune_reply(&mut reply);
            }
            return Ok(reply);
        }
        view = later;
    }
    anyhow::bail!("the incognito workspaces changed while the list was read; list again")
}

/// Leave hidden rows out of a remote device's command reply.
pub(super) fn prune_reply(mux: &Mux, client: u64, reply: &mut Value) {
    if let Some(hidden) = for_client(mux, client) {
        hidden.prune_reply(reply);
    }
}

/// A subscription's view of what its connection must not hear. It reads the
/// hidden objects when the subscription starts and again on each tree event
/// (a workspace, screen, pane or tab came or went). Ids once hidden stay
/// hidden, and a tree event about a workspace this process ever marked
/// ephemeral (`store::was_ephemeral`) is hidden and teaches the filter that
/// workspace's ids, so a queued event of an incognito workspace closed since
/// never leaks.
#[derive(Default)]
pub(super) struct EventFilter {
    hidden: Hidden,
}

impl EventFilter {
    /// The filter of a subscription `client` starts now.
    pub(super) fn start(mux: &Mux, client: u64) -> Self {
        let mut filter = Self::default();
        if is_remote_device(mux, client) {
            filter.hidden.absorb(hidden(mux));
        }
        filter
    }

    /// Whether `value`, the wire form of `event`, is kept from `client`;
    /// when it is not, the rows of it that name a hidden object are left out.
    pub(super) fn hides(
        &mut self,
        mux: &Mux,
        client: u64,
        event: &crate::MuxEvent,
        value: &mut Value,
    ) -> bool {
        if !is_remote_device(mux, client) {
            return false;
        }
        let tree = matches!(
            event,
            crate::MuxEvent::TreeDelta(_)
                | crate::MuxEvent::TreeChanged
                | crate::MuxEvent::TreeSelectionChanged(_)
                | crate::MuxEvent::WorkspacePresentationChanged(_)
                | crate::MuxEvent::LayoutChanged(..)
        );
        if tree {
            self.hidden.absorb(hidden(mux));
        }
        if self.hidden.hides_event(value) || names_an_ephemeral_workspace(value) {
            // A fail-closed view (`all`) hides every event: learning from it would keep a normal
            // workspace's objects hidden once the registry answers again. An event of a
            // workspace noted incognito is learned either way.
            if !self.hidden.all || names_an_ephemeral_workspace(value) {
                self.hidden.learn(value, false);
            }
            return true;
        }
        // An event about shared state (a sidebar layout, a group) keeps only
        // its rows that name nothing hidden.
        self.hidden.prune_reply(value);
        false
    }

    /// Which of the sidebar document's changed rows (`batch`, server/sidebar_doc_follow.rs) go to
    /// `client`: the ones that name a hidden object are left out. While the hidden workspaces
    /// cannot be read no row is judged, so none is sent and none is lost. One batch holds the rows of every workspace that
    /// changed since the last, so it is judged row by row, and nothing is learned from it: a row
    /// says its type in `resource`, which would hide each later row of that type.
    pub(super) fn judge_rows(&mut self, mux: &Mux, client: u64, batch: &mut Value) -> Judged {
        if !is_remote_device(mux, client) {
            return Judged::Send;
        }
        self.hidden.absorb(hidden(mux));
        if self.hidden.all {
            return Judged::Unread;
        }
        if let Some(rows) = batch.get_mut("changes").and_then(Value::as_array_mut)
            && !rows.is_empty()
        {
            rows.retain(|row| !self.hidden.hides_event(row) && !holds_an_ephemeral_id(row));
            if rows.is_empty() {
                return Judged::Nothing;
            }
        }
        self.hidden.prune_reply(batch);
        Judged::Send
    }
}

/// Whether an event names, anywhere, the public id of a workspace that was
/// ever ephemeral (a delta's `entity` carries it).
fn names_an_ephemeral_workspace(value: &Value) -> bool {
    match value {
        Value::Object(object) => object.iter().any(|(key, value)| {
            (key == "resource_id" && value.as_str().is_some_and(crate::state::store::was_ephemeral))
                || names_an_ephemeral_workspace(value)
        }),
        Value::Array(values) => values.iter().any(names_an_ephemeral_workspace),
        _ => false,
    }
}

/// Whether a sidebar row holds, in any field, the public id of a workspace that was ever
/// ephemeral or its item's id: one closed since the row was read is in no [`Hidden`] any more.
fn holds_an_ephemeral_id(value: &Value) -> bool {
    match value {
        Value::String(text) => {
            let workspace = text
                .strip_prefix(ITEM_PREFIX)
                .and_then(|rest| rest.rsplit_once("_ws_"))
                .map(|(_, id)| format!("ws_{id}"));
            crate::state::store::was_ephemeral(workspace.as_deref().unwrap_or(text))
        }
        Value::Array(values) => values.iter().any(holds_an_ephemeral_id),
        Value::Object(object) => object.values().any(holds_an_ephemeral_id),
        _ => false,
    }
}

impl Hidden {
    /// Learn every id a hidden event names: its target fields, and inside
    /// its `entity` every `id` too (the workspace's, its screens', panes'
    /// and groups').
    fn learn(&mut self, value: &Value, entity: bool) {
        let Value::Object(object) = value else {
            if let Value::Array(values) = value {
                values.iter().for_each(|value| self.learn(value, entity));
            }
            return;
        };
        for (key, value) in object {
            // A workspace's `group` is its sidebar group, shared with
            // normal workspaces: never learned (tab and screen groups are,
            // by their `id`).
            let family = key_family(key);
            let target =
                (family.is_some() && family != Some("group")) || (entity && key.as_str() == "id");
            if target {
                self.learn_ids(key, value);
            }
            // A hidden live group's saved record stays hidden.
            if matches!(key.as_str(), "saved_id" | "saved")
                && let Value::String(saved) = value
            {
                crate::state::store::note_incognito_saved(saved);
                self.saved.insert(saved.clone());
            }
            if matches!(value, Value::Object(_) | Value::Array(_)) {
                self.learn(value, entity || key == "entity");
            }
        }
    }

    fn learn_ids(&mut self, key: &str, value: &Value) {
        match value {
            Value::Number(number) => {
                if let Some(number) = number.as_u64() {
                    if key_family(key) == Some("split") {
                        self.splits.insert(number);
                    } else {
                        self.numbers.insert(number);
                    }
                }
            }
            Value::String(text) => {
                self.names.insert(text.clone());
            }
            Value::Array(values) => values.iter().for_each(|value| self.learn_ids(key, value)),
            _ => {}
        }
    }
}

#[path = "incognito_stream.rs"]
mod stream;
pub(super) use stream::StreamFilter;

#[cfg(test)]
#[path = "incognito_remote_tests.rs"]
mod tests;
