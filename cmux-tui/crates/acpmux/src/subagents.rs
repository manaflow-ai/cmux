//! Subagent attribution for session updates.
//!
//! Harnesses report subagents four ways: native ACP subagent sessions
//! (draft agentclientprotocol/agent-client-protocol#1992: `subagent_spawned`,
//! `subagent_state_update`, and the child's updates under its own session
//! id), Codex's legacy `spawnAgent` collaboration calls, Codex's legacy
//! subagent activity items, and OpenCode's `task` tool calls
//! (`subagents_opencode.rs`). The hub forwards every update under its own
//! session id, so the child's id would be lost; this module writes one model
//! into each update's `_meta.acpmux` instead:
//!
//! - `subagent`: the subagent whose session the update belongs to.
//! - `subagents`: subagents this update starts or changes, each
//!   `{id, parent, name?, task?, prompt?, kind?, state, toolCallId?, startedAt?}`, with `parent`
//!   null for the session's own subagents and `state` one of `running`,
//!   `completed`, `failed`, `cancelled` or `disconnected`. `startedAt` (epoch ms) is when the
//!   tree first read the subagent's spawn, on every event of it, so a client that read none of
//!   its spawn (a page after it, a lag re-read) still knows it began earlier and draws no
//!   "started working" line for it; one met first through progress gets its `elapsedMs` back
//!   from that progress's time, and one with neither has none. A running one's
//!   progress adds `tokens`, `toolUses`, `elapsedMs`, `action` and, for a
//!   Claude workflow (`kind: "workflow"`), `agents: {done, started, failed?,
//!   queued?}`, its `runId` and `scriptPath` (what a resume names again)
//!   and `argsDigest` (a digest of its args, never the args) and, from Claude's progress snapshots, its
//!   `phases` (`{index, title}`, whole, when they change) and
//!   `workflowAgents`: each agent that changed, as its `index` and only the
//!   fields that changed (a removed one null), which a client merges by the
//!   subagent's id and `index`; at the run's end, every agent whole with
//!   `workflowAgentsFull: true`, which replaces them. An agent's fields are `label`, `state` (`queued`, `running`,
//!   `completed`, `failed`, `skipped` or `blocked`), `phase`, `phaseIndex`,
//!   `agentId`, `kind`, `model`, `effort`, `fallbackModel`, `tokens`, `toolUses`,
//!   `elapsedMs`, `queuedAt`, `startedAt`, `lastProgressAt`, `attempt`,
//!   `retryReason`, `cached`, `isolation`, `remoteSessionId`, `action`,
//!   `prompt`, `result` and `error` (`claude_stdio/workflows.rs`). A
//!   subagent's end may say why (`reason`: `paused` for a Claude workflow a
//!   resume can pick up by its `runId`). A failed one may say its `error`, and a Claude
//!   agent its `agentId` (what SendMessage resumes it by; a resume reports it `running`
//!   again).
//!   `background: true` marks one that outlives its parent's turn (every
//!   Codex child, which runs in its own thread), on every event of it, and on
//!   every subagent below it: a client never waits on one for the turn's end.

use crate::protocol::merge_mux_meta;
use expiry::Expiry;
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};

#[path = "subagents_recent.rs"]
mod recent;
pub use recent::{RECENT_SUBAGENTS, RecentSubagent};
#[path = "subagents_listed.rs"]
pub(crate) mod listed;
pub use listed::{ListedSubagent, SubagentListing};

/// Whether a `session/update` params object is a subagent's (the hub tags it
/// `_meta.acpmux.subagent`, ``SubagentTree::annotate``). A subagent's text and
/// thinking reach its own view; a reader of the chat's own words (a reply, a
/// transcript, a handoff) skips them, or a subagent's report would join the
/// chat's answer.
pub fn is_subagents(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/subagent").is_some()
}

/// The subagents seen in one session, each mapped to its parent subagent
/// (`None` for the session's own).
#[derive(Debug, Default, Clone, serde::Serialize, serde::Deserialize)]
pub struct SubagentTree {
    parents: HashMap<String, Option<String>>,
    /// Children whose sender was not in the replay window yet. Once that sender
    /// appears, they can be restored as genuine grandchildren.
    pending: HashMap<String, HashSet<String>>,
    /// Bounded per-child text; projected only on existing lifecycle/progress events.
    previews: HashMap<String, ChildPreview>,
    /// The session's own agent session id (its harness thread), once known:
    /// never one of its subagents.
    own: Option<String>,
    /// The background subagents still running: they outlive the turn that
    /// started them, so the session works on past it (`hub/work_below.rs`).
    background: HashSet<String>,
    /// Every subagent ever marked background, ended ones included: one that ended (a failed
    /// Claude agent) and runs again (SendMessage resumed it, its retry went on) says `running`
    /// without the mark, and is background work again. Its ids are among `parents`' keys and
    /// leave with them (a root learned late), so it holds no more than the tree already does; the
    /// tree goes with its hub session.
    was_background: HashSet<String>,
    /// Every subagent that runs now (live updates only), foreground or background, at any
    /// depth, oldest first, each with the label a list names it by (its name, else its task):
    /// the summary's `subagentsRunning` and `subagentNames` (`hub/views.rs`).
    running: Vec<(String, Option<String>)>,
    /// Each subagent's name, from the newest event that named it (its spawn, a workflow's launch). An
    /// event that names it not (a progress or state update) is given it, so a client that read the chat's log from a
    /// page after the spawn still names the subagent and not its raw id (Leo, 2026-11-02, on
    /// Session Info rows named "01a18fcd-c1c7-7c…": "but what's going on with these?").
    names: HashMap<String, String>,
    /// Codex's native ids for this session. Legacy activity can echo a root id
    /// while a child is running; it is the root, never a subagent. The tree
    /// lives as long as the hub session, and a harness restart or a new Codex
    /// conversation names a new root, so every root learned is kept: replayed
    /// history still names the earlier ones.
    root_threads: HashSet<String>,
    /// What ends a subagent its harness never said ended (`expiry.rs`).
    expiry: Expiry,
    /// The latest subagents, live and finished, each with its state: the summary's
    /// `recentSubagents`, which the sidebar nests under the chat (`subagents_recent.rs`).
    #[serde(default)]
    recent: std::collections::VecDeque<recent::RecentEntry>,
    /// Moves once on each live change to `recent`, so the hub tells watchers the list moved
    /// even when the running count did not (`hub/tap.rs`).
    #[serde(default)]
    recent_revision: u64,
    /// Every subagent the chat started with its last state, for the Background tasks panel's
    /// whole list (`_acpmux/subagents`, `subagents_listed.rs`): one small entry per id `parents`
    /// already holds, so it grows no faster than the tree.
    #[serde(default)]
    listed: HashMap<String, listed::Listed>,
    /// Moves on each state change `listed` takes: the order the ended ones list in, latest first.
    #[serde(default)]
    listed_seq: u64,
    /// The stamp of the logged update a fold of the chat's log reads now (`set_log_clock`), so
    /// `listed` takes the log's times, not the fold's: an adoption resumed from its checkpoint
    /// lists what a whole read does. None for a live update (`set_clock`).
    #[serde(skip)]
    logged_at: Option<u64>,
}

#[derive(Debug, Default, Clone, serde::Serialize, serde::Deserialize)]
struct ChildPreview {
    text: String,
    message_id: Option<String>,
    streaming: bool,
    tokens: Option<u64>,
    /// The `task` its spawn (or a later progress) gave it (Claude's Agent `description`). A state
    /// or progress update that says none carries it, as `names` carries its name, so a reader
    /// whose page starts after the spawn still names it by its description (Leo, 2026-11-03: a
    /// background agent's end read "Subagent finished: Subagent").
    task: Option<String>,
    /// The `agentId` an event of it gave (a Claude agent's task id, the id SendMessage names it
    /// by), carried onto a later event that says none: its completed or cancelled end, so a page
    /// holding only that end still says which agent it was (cmux#33292, cmux#33336).
    agent_id: Option<String>,
    /// When the tree first read its spawn (epoch ms), stamped as `startedAt` on every event of
    /// it; or, for one first met through progress, that progress's time less its `elapsedMs`.
    started_at: Option<u64>,
    /// `started_at` came from a spawn the tree read, not from a progress's `elapsedMs`: a spawn
    /// read later (a log's) replaces an estimate, never a spawn's own time.
    #[serde(default)]
    started_exact: bool,
    /// The current message's whole text, for the `result` its `completed` end carries (the chat's
    /// "Subagent finished" card shows the whole reply; `text` is the tray's capped one-liner). Leo,
    /// 2026-11-09: "this isn't rendering the full message". Bounded by `RESULT_CHARS`, freed at
    /// the child's end, so only live children hold one.
    result: String,
    /// `result`'s char count, so a chunk appends in O(chunk), not a recount per token.
    result_chars: usize,
    /// The message outgrew `RESULT_CHARS` (or came in capped): its end carries no `result`, and
    /// the client falls back to `lastMessage`.
    result_cut: bool,
}

impl ChildPreview {
    /// Starts a new message's whole text.
    fn reset_result(&mut self) {
        self.result.clear();
        self.result_chars = 0;
        self.result_cut = false;
    }

    /// Appends a chunk; past `RESULT_CHARS` the text is dropped, never cut mid-markdown.
    fn push_result(&mut self, text: &str) {
        if self.result_cut {
            return;
        }
        let chars = text.chars().count();
        if self.result_chars + chars > RESULT_CHARS {
            self.result = String::new();
            self.result_chars = 0;
            self.result_cut = true;
        } else {
            self.result.push_str(text);
            self.result_chars += chars;
        }
    }

    /// Frees the whole text once the child ended.
    fn free_result(&mut self) {
        self.result = String::new();
        self.result_chars = 0;
        self.result_cut = false;
    }
}

impl SubagentTree {
    /// Seed the native harness session id before the first update. The hub's
    /// ACP wrapper id is different from Codex's native thread id. A new id (a
    /// harness restart, a new conversation) joins the roots already known.
    pub fn set_root(&mut self, id: &str) {
        self.remember_root(id);
    }

    /// Seeds every native root the chat had: its current id and its earlier ones
    /// (`SessionMeta::retired_agent_session_ids`), which replayed or persisted records still name.
    pub fn set_roots<'a>(&mut self, roots: impl IntoIterator<Item = &'a str>) {
        for root in roots {
            self.remember_root(root);
        }
    }

    /// Whether a `SendMessage` to `to` names one of this session's subagents: its name, its id, or
    /// the agent id an event of it gave (`hub/native_messaging.rs`).
    pub fn answers_to(&self, to: &str) -> bool {
        self.names.values().any(|name| name == to)
            || self.parents.contains_key(to)
            || self.previews.values().any(|p| p.agent_id.as_deref() == Some(to))
    }

    /// The name a `SendMessage` to `to` reads by: the subagent whose agent id (what Claude Code
    /// names it by), session id or name `to` is, as its list names it (its name, else its task).
    /// None when no subagent of this session is `to`, or nothing names it.
    pub fn recipient(&self, to: &str) -> Option<String> {
        let to = to.trim();
        if to.is_empty() {
            return None;
        }
        let child = if self.parents.contains_key(to) {
            Some(to)
        } else {
            self.previews
                .iter()
                .find(|(_, p)| p.agent_id.as_deref() == Some(to))
                .map(|(id, _)| id.as_str())
        }?;
        self.names
            .get(child)
            .cloned()
            .or_else(|| {
                self.previews.get(child).and_then(|p| p.task.as_deref()).map(truncate_label)
            })
            .filter(|name| !name.trim().is_empty() && name != to)
    }

    /// The recipient a Claude Code `SendMessage` call of the chat's own agent names, for its
    /// `_meta.acpmux.recipient` (``recipient``). The row that draws it ("Sent to <name>") reads
    /// this, and so names the subagent even when the chat's page holds no row of its Agent call:
    /// a reload's window starts after it (Leo, 2026-11-22, on "Sent to a6c31b7e": "some bullshit
    /// line about like... cmux... did something", paraphrased).
    fn send_recipient(&self, update: &Value) -> Option<String> {
        if !matches!(
            update.get("sessionUpdate").and_then(Value::as_str),
            Some("tool_call" | "tool_call_update")
        ) || update.pointer("/_meta/claude/tool").and_then(Value::as_str) != Some("SendMessage")
        {
            return None;
        }
        self.recipient(update.pointer("/rawInput/to").and_then(Value::as_str)?)
    }

    /// Whether `session_id` is one this session knows: one of its subagents, or a root thread.
    pub fn knows(&self, session_id: &str) -> bool {
        self.parents.contains_key(session_id) || self.is_root(session_id)
    }

    /// Whether `session_id` is one of this session's subagents.
    pub fn owns(&self, session_id: &str) -> bool {
        self.own.as_deref() != Some(session_id) && self.parents.contains_key(session_id)
    }

    /// Names the session's own agent session id. A subagent may report its
    /// parent thread's state (Codex's app server sends a child's
    /// `subagent_state_update` for the root thread when the child talks to
    /// it); that is not a spawn, and recording it made the chat its own
    /// subagent: every later update of the chat read as that subagent's, and
    /// every later spawn nested under it.
    pub fn set_own(&mut self, own: Option<&str>) {
        if self.own.as_deref() != own {
            self.own = own.map(str::to_owned);
        }
    }

    /// Writes the subagent model into one `session/update`'s params. Returns
    /// the subagent the update belongs to, or `None` for the session's own.
    pub fn annotate(&mut self, params: &mut Value) -> Option<String> {
        self.annotate_live(params, true)
    }

    /// `annotate_live` of a logged record written at `at`, its time the one a start or end takes.
    pub fn annotate_at(&mut self, params: &mut Value, live: bool, at: u64) -> Option<String> {
        let was = self.logged_at.replace(at);
        let owner = self.annotate_live(params, live);
        self.logged_at = was;
        owner
    }

    /// ``annotate``; a replayed update (`live` false: a `session/load` replays history) never
    /// changes which background subagents run, since the replay may hold a start without its end.
    pub fn annotate_live(&mut self, params: &mut Value, live: bool) -> Option<String> {
        let owner = params
            .get("sessionId")
            .and_then(Value::as_str)
            .filter(|sid| self.owns(sid))
            .map(str::to_owned);
        if let (Some(child), Some(update)) = (owner.as_deref(), params.get("update")) {
            let preview = self.previews.entry(child.to_owned()).or_default();
            match update.get("sessionUpdate").and_then(Value::as_str) {
                Some("agent_message_chunk") => {
                    let id = update.get("messageId").and_then(Value::as_str).map(str::to_owned);
                    if !preview.streaming || id != preview.message_id {
                        preview.text.clear();
                        preview.reset_result();
                    }
                    preview.streaming = true;
                    preview.message_id = id;
                    if let Some(text) = update.pointer("/content/text").and_then(Value::as_str) {
                        // One child, bounded bytes, no sibling walk and no new event per token.
                        let left = LAST_MESSAGE_CHARS + 1 - preview.text.chars().count();
                        preview.text.extend(text.chars().take(left));
                        preview.push_result(text);
                    }
                }
                Some("usage_update") => {
                    // Claude's `used` is context-window occupancy, not token usage.
                    // Only a supplied `totalTokens` is a cumulative token total; an update
                    // without it must not erase a previously reported real total.
                    if let Some(total) = update.get("totalTokens").and_then(Value::as_u64) {
                        preview.tokens = Some(total);
                    }
                }
                Some("agent_thought_chunk" | "config_option_update" | "session_info_update") => {}
                _ => preview.streaming = false,
            }
        }
        let mut events =
            params.get("update").map(|u| self.events(u, owner.as_deref())).unwrap_or_default();
        let status_update = params.pointer("/update/sessionUpdate").and_then(Value::as_str)
            == Some("subagent_state_update");
        for event in &mut events {
            let Some(id) = event.get("id").and_then(Value::as_str) else { continue };
            self.mark_background_work(id.to_owned(), event);
            let Some(id) = event.get("id").and_then(Value::as_str) else { continue };
            self.name_event(id.to_owned(), event);
            let Some(id) = event.get("id").and_then(Value::as_str) else { continue };
            let now = self.now_ms();
            // A live record that first names a running subagent with no time of its own (a Codex
            // agent first met through its status, never a spawn) is its start: the tree reads every
            // record from the chat's first, so nothing of it came before. A replay is history,
            // whose clock is the replay's (cmux#65887: such rows read "0s" after a resume).
            let first_running = live
                && status_update
                && !self.listed.contains_key(id)
                && event.get("state").and_then(Value::as_str) == Some("running");
            let preview = self.previews.entry(id.to_owned()).or_default();
            if first_running && preview.started_at.is_none() && event.get("elapsedMs").is_none() {
                preview.started_at = Some(now);
            }
            stamp_started(preview, event, now);
            // A progress/state event is authoritative over an earlier usage_update;
            // retain its total for a later lifecycle event that omits tokens.
            if let Some(tokens) = event.get("tokens").and_then(Value::as_u64) {
                preview.tokens = Some(tokens);
            }
            if let Some(message) = event.get("lastMessage").and_then(Value::as_str) {
                // Explicit lifecycle text supersedes streamed text for later events.
                preview.text = message.to_owned();
                preview.streaming = false;
                // `events` already capped it: a capped one is not the whole reply.
                preview.reset_result();
                if message.chars().count() == LAST_MESSAGE_CHARS && message.ends_with('…') {
                    preview.result_cut = true;
                } else {
                    preview.push_result(message);
                }
            }
            if event.get("tokens").is_none()
                && let Some(tokens) = preview.tokens
                && let Some(object) = event.as_object_mut()
            {
                object.insert("tokens".into(), json!(tokens));
            }
            if event.get("lastMessage").is_none()
                && !preview.text.is_empty()
                && let Some(object) = event.as_object_mut()
            {
                object.insert("lastMessage".into(), json!(truncate_last_message(&preview.text)));
            }
            let state = event.get("state").and_then(Value::as_str);
            let ended = matches!(state, Some("completed" | "failed" | "cancelled"));
            // A replayed `running` is history, not news of it.
            let running = state == Some("running");
            if state == Some("completed")
                && event.get("result").is_none()
                && !preview.result_cut
                && !preview.result.is_empty()
                && let Some(object) = event.as_object_mut()
            {
                object.insert("result".into(), json!(preview.result));
            }
            if ended {
                preview.free_result();
            }
            if (live || !running)
                && let Some(id) = event.get("id").and_then(Value::as_str).map(str::to_owned)
            {
                self.expiry_event(&id, running);
            }
        }
        let mut fields = Map::new();
        if let Some(owner) = &owner {
            fields.insert("subagent".into(), json!(owner));
        }
        if live {
            self.note_background(&events);
            self.note_running(&events);
        }
        self.note_recent(&events, live);
        self.note_listed(&events, live);
        if !events.is_empty() {
            fields.insert("subagents".into(), Value::Array(events));
        }
        if let Some(recipient) = params.get("update").and_then(|u| self.send_recipient(u)) {
            fields.insert("recipient".into(), json!(recipient));
        }
        if !fields.is_empty() {
            merge_mux_meta(params, Value::Object(fields));
        }
        owner
    }

    /// Takes in what `log` (a tree rebuilt from the chat's log) knows: every subagent it started,
    /// and which of them still run. A subagent this tree already knows keeps its own state, since
    /// a live update may have ended it after the log was read.
    pub fn adopt(&mut self, log: SubagentTree) {
        let known: HashSet<String> = self.parents.keys().cloned().collect();
        for (id, parent) in log.parents {
            self.parents.entry(id).or_insert(parent);
        }
        for (sender, children) in log.pending {
            self.pending.entry(sender).or_default().extend(children);
        }
        for (id, preview) in log.previews {
            match self.previews.entry(id) {
                std::collections::hash_map::Entry::Occupied(mut known) => {
                    let known = known.get_mut();
                    if known.task.is_none() {
                        known.task = preview.task;
                    }
                    if known.agent_id.is_none() {
                        known.agent_id = preview.agent_id;
                    }
                    // A log's spawn time replaces a progress's estimate; an estimate fills a gap.
                    let exact = preview.started_exact && !known.started_exact;
                    if preview.started_at.is_some() && (known.started_at.is_none() || exact) {
                        known.started_at = preview.started_at;
                        known.started_exact = preview.started_exact;
                    }
                }
                std::collections::hash_map::Entry::Vacant(slot) => {
                    slot.insert(preview);
                }
            }
        }
        for (id, name) in log.names {
            self.names.entry(id).or_insert(name);
        }
        self.background.extend(log.background.into_iter().filter(|id| !known.contains(id)));
        self.was_background.extend(log.was_background);
        for (id, label) in log.running {
            if !known.contains(&id) && !self.running.iter().any(|(r, _)| *r == id) {
                self.running.push((id, label));
            }
        }
        self.root_threads.extend(log.root_threads);
        self.adopt_expiry(log.expiry, &known);
        self.adopt_recent(log.recent);
        self.adopt_listed(log.listed, &known);
    }

    /// Learns `id`'s name from `event` when it names it, or gives `event` the name learned before
    /// when it carries neither a name nor a task.
    fn name_event(&mut self, id: String, event: &mut Value) {
        let text =
            |key: &str| event.get(key).and_then(Value::as_str).filter(|v| !v.trim().is_empty());
        // Secrets are masked before the cut, as `note_running`'s labels are: a token across the cut
        // would no longer match the scanner.
        let label = |t: &str| {
            truncate_label(
                &crate::secret_scan::mask(t).split_whitespace().collect::<Vec<_>>().join(" "),
            )
        };
        if let Some(name) = text("name") {
            // The newest name wins: a workflow's launch renames the run it started as "Workflow".
            self.names.insert(id, label(name));
            return;
        }
        // A task names one that has no name (a Codex legacy spawn says only its prompt). An event
        // with a task but no name, for one already named, still gets that name (a progress whose
        // task the tree repeated, ``label``).
        if let Some(task) = text("task")
            && !self.names.contains_key(&id)
        {
            self.names.insert(id, label(task));
            return;
        }
        if let (Some(name), Some(object)) = (self.names.get(&id), event.as_object_mut()) {
            object.insert("name".into(), json!(name));
        }
    }

    /// How many background subagents still run.
    pub fn background_running(&self) -> usize {
        self.background.len()
    }

    /// The harness is gone, and its background subagents with it.
    pub fn end_background(&mut self) {
        self.expiry_harness_exit();
        self.background.clear();
        self.running.clear();
    }

    /// The subagents that run now and their labels, oldest first. A foreground subagent ends
    /// with its turn even when the harness never said so (a cancelled turn), so without a
    /// running turn (`turn_runs` false) only the background ones count.
    pub fn running_now(&self, turn_runs: bool) -> Vec<(&str, Option<&str>)> {
        self.running
            .iter()
            .filter(|(id, _)| turn_runs || self.background.contains(id))
            .map(|(id, label)| (id.as_str(), label.as_deref()))
            .collect()
    }

    /// A turn ended or a new one began: the foreground subagents of the one before are over
    /// even when the harness never said so (a cancelled turn), so only the background ones
    /// still run. Without it, the next turn's `running_now(true)` showed them again.
    pub fn end_foreground(&mut self) {
        let background = &self.background;
        self.running.retain(|(id, _)| background.contains(id));
    }

    /// How many subagents run now, whatever their turn (`running_now` with a running turn):
    /// the tap compares it around each update to tell watchers of a change.
    pub fn running_count(&self) -> usize {
        self.running.len()
    }

    /// Follows every running subagent through one live update's events: one that runs joins
    /// (keeping the first label any event gives it), any that ends leaves.
    fn note_running(&mut self, events: &[Value]) {
        for event in events {
            let Some(id) = event.get("id").and_then(Value::as_str) else { continue };
            let at = self.running.iter().position(|(known, _)| known == id);
            if event.get("state").and_then(Value::as_str) != Some("running") {
                if let Some(at) = at {
                    self.running.remove(at);
                }
                continue;
            }
            let label = ["name", "task"]
                .iter()
                .filter_map(|k| event.get(*k).and_then(Value::as_str))
                // A task can be the subagent's whole prompt: its secrets are masked before it is
                // cut, as a turn's preview is (`session::masked_preview`), so none leaves on the
                // summary's `subagentNames` or half a one survives the cut.
                .map(|t| {
                    crate::secret_scan::mask(t).split_whitespace().collect::<Vec<_>>().join(" ")
                })
                .find(|t| !t.is_empty())
                .map(|t| truncate_label(&t));
            match at {
                Some(at) => {
                    if let Some(slot) = self.running.get_mut(at)
                        && slot.1.is_none()
                    {
                        slot.1 = label;
                    }
                }
                None => self.running.push((id.to_owned(), label)),
            }
        }
    }

    /// Follows the background subagents through one update's events: one
    /// marked `background` that runs is added (a later event of it need not
    /// repeat the mark), any that ends leaves, and one that ended runs again as
    /// background work (`was_background`).
    /// Whether `id` is work that outlives the chat's turn: a subagent marked background, or one
    /// below such a subagent at any depth (a background helper's own Agent calls run in the
    /// helper's turn, never the chat's).
    fn is_background_work(&self, id: &str) -> bool {
        let mut at = Some(id);
        // The tree has no loops (``spawn``), but a bound costs nothing.
        for _ in 0..=self.parents.len() {
            match at {
                Some(node) if self.was_background.contains(node) => return true,
                Some(node) => at = self.parents.get(node).and_then(Option::as_deref),
                None => return false,
            }
        }
        false
    }

    /// Every event of background work says so (`background: true`), not only the spawn that
    /// marked it: a progress or state update, and a subagent spawned below a background one. A
    /// client that never read the spawn (a page after it), or that sees a background helper's
    /// own subagent, then never counts it as one the chat's turn waits on (Leo, 2026-11-12, on
    /// "Waiting on 16 subagents 14m 24s" while every helper ran in the background: "this is
    /// taking a REALLY long time? shouldn't this have backgrounded?"). Replayed events are
    /// marked too: being background is what the subagent is, not whether it runs now.
    fn mark_background_work(&mut self, id: String, event: &mut Value) {
        if event.get("background") == Some(&Value::Bool(true)) {
            self.was_background.insert(id);
        } else if self.is_background_work(&id)
            && let Some(object) = event.as_object_mut()
        {
            object.insert("background".into(), json!(true));
        }
    }

    fn note_background(&mut self, events: &[Value]) {
        for event in events {
            let Some(id) = event.get("id").and_then(Value::as_str) else { continue };
            if event.get("state").and_then(Value::as_str) != Some("running") {
                self.background.remove(id);
            } else if event.get("background") == Some(&Value::Bool(true)) {
                self.was_background.insert(id.to_owned());
                self.background.insert(id.to_owned());
            } else if self.was_background.contains(id) {
                self.background.insert(id.to_owned());
            }
        }
    }

    fn events(&mut self, update: &Value, owner: Option<&str>) -> Vec<Value> {
        let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(str::to_owned);
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("subagent_spawned") => {
                let Some(id) = s(update, "subagentSessionId") else { return vec![] };
                let Some(mut event) = self.spawn(&id, owner) else { return vec![] };
                for key in ["name", "task", "prompt"] {
                    if let Some(v) = s(update, key) {
                        event.insert(key.into(), json!(v));
                    }
                }
                for key in [
                    "model",
                    "effort",
                    "reasoningEffort",
                    "permissionMode",
                    "lastMessage",
                    "last_message",
                ] {
                    if let Some(v) = s(update, key) {
                        let key = if key == "reasoningEffort" {
                            "effort"
                        } else if key == "last_message" {
                            "lastMessage"
                        } else {
                            key
                        };
                        event.insert(
                            key.into(),
                            json!(if key == "lastMessage" { truncate_last_message(&v) } else { v }),
                        );
                    }
                }
                // The tool call that started it (Claude's Agent call), which a
                // client drawing the subagent can leave out.
                if let Some(call) = update.pointer("/_meta/claude/toolUseId") {
                    event.insert("toolCallId".into(), call.clone());
                }
                // The kind of agent it is (Claude's subagent_type: Explore,
                // general-purpose, a user agent), drawn beside its name.
                if let Some(kind) =
                    update.pointer("/_meta/claude/subagentType").and_then(Value::as_str)
                {
                    event.insert("kind".into(), json!(kind));
                }
                if update.get("background") == Some(&Value::Bool(true)) {
                    event.insert("background".into(), json!(true));
                }
                event.insert("state".into(), json!("running"));
                self.remember_label(&id, &event);
                self.note_spawned(&id);
                vec![Value::Object(event)]
            }
            Some("subagent_state_update") => {
                let Some(id) = s(update, "subagentSessionId") else { return vec![] };
                let state = s(update, "state").unwrap_or_else(|| "completed".into());
                let Some(mut event) = self.spawn(&id, owner) else { return vec![] };
                event.insert("state".into(), json!(state));
                // Why it ended, when the harness says (`paused`: a Claude workflow
                // whose run a resume can pick up again by its `runId`).
                if let Some(reason) = s(update, "reason") {
                    event.insert("reason".into(), json!(reason));
                }
                // A failed Claude agent's error, and the agent id SendMessage resumes it by.
                for key in ["agentId", "error", "model", "effort", "lastMessage"] {
                    if let Some(v) = s(update, key) {
                        event.insert(
                            key.into(),
                            json!(if key == "lastMessage" { truncate_last_message(&v) } else { v }),
                        );
                    }
                }
                if let Some(tokens) = update.get("tokens").and_then(Value::as_u64) {
                    event.insert("tokens".into(), json!(tokens));
                }
                // An end acpmux wrote after the fact (`expiry.rs`): when it really ended and
                // started, and that it was recovered, so a client draws it where it ended.
                for key in ["endedAt", "startedAt"] {
                    if let Some(at) = update.get(key).and_then(Value::as_u64) {
                        event.insert(key.into(), json!(at));
                    }
                }
                if update.get("recovered") == Some(&Value::Bool(true)) {
                    event.insert("recovered".into(), json!(true));
                }
                self.remember_label(&id, &event);
                self.label(&id, &mut event);
                vec![Value::Object(event)]
            }
            // A running subagent's or workflow's live numbers (claude_stdio/workflows.rs).
            Some("subagent_progress") => {
                let Some(id) = s(update, "subagentSessionId") else { return vec![] };
                let Some(mut event) = self.spawn(&id, owner) else { return vec![] };
                event.insert("state".into(), json!("running"));
                for key in [
                    "name",
                    "task",
                    "tokens",
                    "toolUses",
                    "elapsedMs",
                    "action",
                    "agents",
                    "runId",
                    "scriptPath",
                    "argsDigest",
                    "phases",
                    "workflowAgents",
                    "workflowAgentsFull",
                    "background",
                    "model",
                    "effort",
                    "reasoningEffort",
                    "lastMessage",
                    "last_message",
                    "agentId",
                ] {
                    if let Some(v) = update.get(key).filter(|v| !v.is_null()) {
                        let key = if key == "reasoningEffort" {
                            "effort"
                        } else if key == "last_message" {
                            "lastMessage"
                        } else {
                            key
                        };
                        let value = if key == "lastMessage" {
                            v.as_str()
                                .map(truncate_last_message)
                                .map(Value::String)
                                .unwrap_or_else(|| v.clone())
                        } else {
                            v.clone()
                        };
                        event.insert(key.into(), value);
                    }
                }
                self.remember_label(&id, &event);
                self.label(&id, &mut event);
                vec![Value::Object(event)]
            }
            Some("tool_call" | "tool_call_update") => match self.opencode_task(update, owner) {
                Some(events) => events,
                None => self.codex_legacy(update, owner),
            },
            _ => vec![],
        }
    }

    /// Codex without native subagent sessions: `spawnAgent` collaboration
    /// calls list their children and states; activity items name one child.
    /// Each child runs in its own thread and outlives the turn that spawned it
    /// (the model may end its turn without a `wait`), so every one is
    /// `background`: a client never ends it at its turn's end.
    fn codex_legacy(&mut self, update: &Value, owner: Option<&str>) -> Vec<Value> {
        let codex = update.pointer("/_meta/codex");
        if let Some(collab) = codex.and_then(|c| c.get("collaboration"))
            && collab.get("tool").and_then(Value::as_str) == Some("spawnAgent")
        {
            let sender = collab.get("senderThreadId").and_then(Value::as_str);
            let input = update.get("rawInput");
            let states = input.and_then(|i| i.get("agentsStates"));
            let task = input.and_then(|i| i.get("prompt")).and_then(Value::as_str);
            let ids = collab
                .get("receiverThreadIds")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            return ids
                .iter()
                .filter_map(Value::as_str)
                .filter_map(|id| {
                    let status = states
                        .and_then(|s| s.get(id))
                        .and_then(|s| s.get("status"))
                        .and_then(Value::as_str);
                    // A sender this tree knows (the root or a child) decides the parent. An unseen
                    // one decides nothing yet: the child keeps any parent it has, and moves under the
                    // sender once that sender's own spawn arrives (`resolve_pending`).
                    let resolved = sender.is_some_and(|sender| {
                        self.is_root(sender) || self.parents.contains_key(sender)
                    });
                    let (parent, authoritative) = match sender {
                        Some(sender) if resolved => (self.authoritative_parent(sender), true),
                        Some(_) => (None, false),
                        None => (owner.map(str::to_owned), false),
                    };
                    if let Some(sender) = sender {
                        self.remember_pending(sender, id);
                    }
                    let mut event = if authoritative {
                        self.spawn_authoritative(id, parent.as_deref())?
                    } else {
                        self.spawn_with_parent(id, parent.as_deref())?
                    };
                    self.note_spawned(id);
                    if let Some(task) = task {
                        event.insert("task".into(), json!(task));
                    }
                    for key in ["model", "effort", "reasoningEffort", "lastMessage", "last_message"]
                    {
                        if let Some(v) = update
                            .get(key)
                            .or_else(|| input.and_then(|i| i.get(key)))
                            .and_then(Value::as_str)
                        {
                            let key = if key == "reasoningEffort" {
                                "effort"
                            } else if key == "last_message" {
                                "lastMessage"
                            } else {
                                key
                            };
                            event.insert(
                                key.into(),
                                json!(if key == "lastMessage" {
                                    truncate_last_message(v)
                                } else {
                                    v.to_owned()
                                }),
                            );
                        }
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/model").and_then(Value::as_str)
                    {
                        event.insert("model".into(), json!(v));
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/effort").and_then(Value::as_str)
                    {
                        event.insert("effort".into(), json!(v));
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/lastMessage").and_then(Value::as_str)
                    {
                        event.insert("lastMessage".into(), json!(truncate_last_message(v)));
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/tokens").and_then(Value::as_u64)
                    {
                        event.insert("tokens".into(), json!(v));
                    }
                    event.insert("state".into(), json!(codex_state(status)));
                    event.insert("background".into(), json!(true));
                    if let Some(call) = update.get("toolCallId") {
                        event.insert("toolCallId".into(), call.clone());
                    }
                    Some(Value::Object(event))
                })
                .collect();
        }
        let Some(activity) = codex.and_then(|c| c.get("subagent")) else { return vec![] };
        let Some(id) = activity.get("threadId").and_then(Value::as_str) else { return vec![] };
        // The root's own id is occasionally echoed as a legacy activity item
        // while a direct child is active. Do not manufacture a root child.
        if self.is_root(id) {
            return vec![];
        }
        let name = activity
            .get("path")
            .and_then(Value::as_str)
            .and_then(|p| p.split('/').rfind(|part| !part.is_empty()))
            .map(str::to_owned);
        let state = match activity.get("activity").and_then(Value::as_str) {
            Some("completed") => "completed",
            Some("interrupted") => "cancelled",
            _ => "running",
        };
        let Some(mut event) = self.spawn(id, owner) else { return vec![] };
        if let Some(name) = name {
            event.insert("name".into(), json!(name));
        }
        for (from, to) in [
            ("model", "model"),
            ("effort", "effort"),
            ("reasoningEffort", "effort"),
            ("lastMessage", "lastMessage"),
            ("last_message", "lastMessage"),
        ] {
            if let Some(value) = activity.get(from).and_then(Value::as_str) {
                event.insert(
                    to.into(),
                    json!(if to == "lastMessage" {
                        truncate_last_message(value)
                    } else {
                        value.to_owned()
                    }),
                );
            }
        }
        if let Some(tokens) = activity.get("tokens").and_then(Value::as_u64) {
            event.insert("tokens".into(), json!(tokens));
        }
        event.insert("state".into(), json!(state));
        event.insert("background".into(), json!(true));
        vec![Value::Object(event)]
    }

    /// The time of the update being read: the clock `set_clock` gave it (a live update's arrival,
    /// a logged one's stamp), else the wall clock.
    fn now_ms(&self) -> u64 {
        if let Some(at) = self.logged_at {
            return at;
        }
        match self.expiry_clock() {
            0 => crate::store::now_ms(),
            at => at,
        }
    }

    /// The tree read `id`'s spawn now: its start, unless a spawn read before gave one (a progress's
    /// estimate gives way to it).
    fn note_spawned(&mut self, id: &str) {
        let now = self.now_ms();
        let preview = self.previews.entry(id.to_owned()).or_default();
        if !preview.started_exact {
            preview.started_at = Some(now);
            preview.started_exact = true;
        }
    }

    /// Keeps the task an event of `id` gives (at most a last message's length, so a task that is
    /// a whole prompt is never repeated on every later event), and its agentId.
    fn remember_label(&mut self, id: &str, event: &Map<String, Value>) {
        let text = |key: &str| event.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
        if let Some(v) = text("task") {
            let preview = self.previews.entry(id.to_owned()).or_default();
            preview.task = (v.chars().count() <= LAST_MESSAGE_CHARS).then(|| v.to_owned());
        }
        if let Some(v) = text("agentId") {
            self.previews.entry(id.to_owned()).or_default().agent_id = Some(v.to_owned());
            self.expiry_agent(id, v);
        }
    }

    /// Writes the task and agentId `id` was given into an event that says none.
    fn label(&self, id: &str, event: &mut Map<String, Value>) {
        let Some(preview) = self.previews.get(id) else { return };
        for (key, value) in [("task", &preview.task), ("agentId", &preview.agent_id)] {
            if let Some(value) = value
                && !event.contains_key(key)
            {
                event.insert(key.into(), json!(value));
            }
        }
    }

    /// Records `id` under `owner` the first time it appears and starts its
    /// event with its id and parent. None when `id` is not a subagent of
    /// `owner`'s: the session itself, the known native root, or an ancestor.
    fn spawn(&mut self, id: &str, owner: Option<&str>) -> Option<Map<String, Value>> {
        self.spawn_with_parent(id, owner)
    }

    fn spawn_authoritative(
        &mut self,
        id: &str,
        parent: Option<&str>,
    ) -> Option<Map<String, Value>> {
        if self.own.as_deref() == Some(id) || self.is_root(id) || self.is_ancestor(id, parent) {
            return None;
        }
        self.forget_pending(id);
        let parent = parent.map(str::to_owned);
        let stored = self.parents.entry(id.to_owned()).or_insert_with(|| parent.clone());
        if *stored != parent {
            *stored = parent;
        }
        let current = stored.clone();
        self.resolve_pending(id);
        let mut event = Map::new();
        event.insert("id".into(), json!(id));
        event.insert("parent".into(), json!(current));
        Some(event)
    }

    fn spawn_with_parent(&mut self, id: &str, parent: Option<&str>) -> Option<Map<String, Value>> {
        if self.own.as_deref() == Some(id) || self.is_root(id) || self.is_ancestor(id, parent) {
            return None;
        }
        let parent =
            self.parents.entry(id.to_owned()).or_insert_with(|| parent.map(str::to_owned)).clone();
        self.resolve_pending(id);
        let mut event = Map::new();
        event.insert("id".into(), json!(id));
        event.insert("parent".into(), json!(parent));
        Some(event)
    }

    /// Whether `id` is `of` or above it in the tree.
    fn is_ancestor(&self, id: &str, of: Option<&str>) -> bool {
        let mut at = of;
        // The tree has no loops (``spawn``), but a bound costs nothing.
        for _ in 0..=self.parents.len() {
            match at {
                Some(node) if node == id => return true,
                Some(node) => at = self.parents.get(node).and_then(Option::as_deref),
                None => return false,
            }
        }
        false
    }

    /// Codex's sender id is authoritative when it names a known child or the
    /// native root. An unseen sender is deliberately left parentless: it may
    /// be a child whose spawn record has not arrived yet, so treating it as the
    /// root would create the hierarchy shown by the reported bug.
    fn authoritative_parent(&self, sender: &str) -> Option<String> {
        if self.is_root(sender) {
            None
        } else if self.parents.contains_key(sender) {
            Some(sender.to_owned())
        } else {
            None
        }
    }

    fn remember_pending(&mut self, sender: &str, child: &str) {
        if !self.is_root(sender) && !self.parents.contains_key(sender) {
            self.pending.entry(sender.to_owned()).or_default().insert(child.to_owned());
        }
    }

    fn forget_pending(&mut self, child: &str) {
        self.pending.retain(|_, children| {
            children.remove(child);
            !children.is_empty()
        });
    }

    fn resolve_pending(&mut self, sender: &str) {
        let Some(children) = self.pending.remove(sender) else { return };
        for child in children {
            if self.is_ancestor(&child, Some(sender)) {
                continue;
            }
            if let Some(parent) = self.parents.get_mut(&child) {
                *parent = Some(sender.to_owned());
            }
        }
    }

    fn is_root(&self, id: &str) -> bool {
        self.root_threads.contains(id)
    }

    /// Record a native root id (a restart's new root joins the earlier ones),
    /// and repair an out-of-order echo that arrived before session metadata
    /// identified it.
    fn remember_root(&mut self, id: &str) {
        // The hub seeds the roots on every update: a known one allocates nothing.
        if self.is_root(id) {
            return;
        }
        self.root_threads.insert(id.to_owned());
        self.previews.remove(id);
        self.parents.remove(id);
        let root_children = self.pending.remove(id).unwrap_or_default();
        for child in root_children {
            self.forget_pending(&child);
            if let Some(parent) = self.parents.get_mut(&child) {
                *parent = None;
            }
        }
        // An echo that arrived before the root was known counted it as background work.
        self.background.remove(id);
        self.was_background.remove(id);
        self.running.retain(|(known, _)| known != id);
        let children = self
            .parents
            .iter()
            .filter_map(|(child, parent)| (parent.as_deref() == Some(id)).then_some(child.clone()))
            .collect::<Vec<_>>();
        for child in children {
            self.forget_pending(&child);
            if let Some(parent) = self.parents.get_mut(&child) {
                *parent = None;
            }
        }
    }
}

/// The most characters of a running subagent's label (`SubagentTree::running_now`).
const LABEL_CHARS: usize = 60;

fn truncate_label(text: &str) -> String {
    if text.chars().count() <= LABEL_CHARS {
        return text.to_owned();
    }
    let cut: String = text.chars().take(LABEL_CHARS - 1).collect();
    format!("{}…", cut.trim_end())
}

/// Writes `startedAt` into an event that has none: the start the tree knows, else, for a subagent
/// first met through progress that says how long it ran (`elapsedMs`), `now` less that, which is
/// kept for its later events. Neither: none, so a client never takes the event for its start.
fn stamp_started(preview: &mut ChildPreview, event: &mut Value, now: u64) {
    let Some(object) = event.as_object_mut() else { return };
    if object.contains_key("startedAt") {
        return;
    }
    if preview.started_at.is_none()
        && let Some(elapsed) = object.get("elapsedMs").and_then(Value::as_u64)
    {
        preview.started_at = Some(now.saturating_sub(elapsed));
    }
    if let Some(at) = preview.started_at {
        object.insert("startedAt".into(), json!(at));
    }
}

/// A Codex agent status as a subagent state (codex-acp's `terminalStateOf`).
fn codex_state(status: Option<&str>) -> &'static str {
    match status {
        Some("completed") => "completed",
        Some("interrupted") => "cancelled",
        Some("errored" | "shutdown" | "notFound") => "failed",
        _ => "running",
    }
}

/// Keep the latest agent text bounded while respecting UTF-8 character
/// boundaries. This is intentionally done only when a subagent event is
/// already being emitted, never for every streamed token.
const LAST_MESSAGE_CHARS: usize = 240;

/// The most characters of a subagent's whole final reply (`ChildPreview::result`); a longer one
/// sends no `result`.
const RESULT_CHARS: usize = 32_000;

fn truncate_last_message(text: &str) -> String {
    let mut chars = text.chars();
    let value: String = chars.by_ref().take(LAST_MESSAGE_CHARS).collect();
    if chars.next().is_some() {
        format!("{}…", value.chars().take(LAST_MESSAGE_CHARS - 1).collect::<String>())
    } else {
        value
    }
}

#[path = "subagent_expiry.rs"]
pub mod expiry;

#[cfg(test)]
mod codex_tests {
    use super::*;

    fn subagents(tree: &mut SubagentTree, update: Value) -> Vec<Value> {
        subagents_for(tree, "s1", update)
    }

    fn subagents_for(tree: &mut SubagentTree, session_id: &str, update: Value) -> Vec<Value> {
        let mut params = json!({"sessionId": session_id, "update": update});
        tree.annotate(&mut params);
        params
            .pointer("/_meta/acpmux/subagents")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    }

    /// Leo's Codex chat (2026-10-22): its child `needs_you_review` reported
    /// the chat's own thread as running, under the child's session. That is
    /// not a spawn: the chat stays the root, its own updates stay its own, and
    /// its next child sits beside the first rather than under the chat.
    #[test]
    fn a_child_reporting_its_parent_thread_never_makes_the_chat_a_subagent() {
        let chat = "01a1658b-c32f-72b1-ab04-d5444235a91c";
        let review = "01a16655-c696-7982-9c38-9ededd986f9b";
        let prior_art = "01a16656-bb2d-7513-b459-4a893451d37a";
        let mut tree = SubagentTree::default();
        tree.set_own(Some(chat));
        let mut annotate = |sid: &str, update: Value| {
            let mut params = json!({"sessionId": sid, "update": update});
            let owner = tree.annotate(&mut params);
            (owner, params.pointer("/_meta/acpmux").cloned())
        };
        annotate(
            chat,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": review,
                   "name": "needs_you_review", "task": "needs_you_review"}),
        );
        // The child names its parent thread.
        let (owner, mux) = annotate(
            review,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": chat, "state": "running"}),
        );
        assert_eq!(owner.as_deref(), Some(review));
        assert_eq!(mux, Some(json!({"subagent": review})), "the chat is not one of its subagents");
        // The chat's own words stay the chat's.
        let (owner, mux) = annotate(
            chat,
            json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hi"}}),
        );
        assert_eq!((owner, mux), (None, None));
        // Its next child is a top-level subagent, not a grandchild under the chat.
        let (_, mux) = annotate(
            chat,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": prior_art,
                   "name": "needs_you_prior_art"}),
        );
        assert_eq!(mux.unwrap()["subagents"][0]["parent"], Value::Null);
        // A grandchild reporting on the subagent above it makes no loop either.
        let grandchild = "01a16657-46e1-79a0-a61e-d1a99a36d095";
        annotate(
            prior_art,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": grandchild, "name": "g"}),
        );
        let (_, mux) = annotate(
            grandchild,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": prior_art, "state": "running"}),
        );
        assert_eq!(mux, Some(json!({"subagent": grandchild})));
        assert!(!tree.owns(chat));
    }

    /// A spawn says the model and the permission mode its subagent was started under (Leo,
    /// 2026-11-22: "are their permissions/model locked right then and there?").
    #[test]
    fn a_spawn_carries_its_model_and_permission_mode() {
        let mut tree = SubagentTree::default();
        let spawned = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t1", "name": "Scout",
                   "model": "claude-haiku-4-5", "permissionMode": "acceptEdits"}),
        );
        assert_eq!(spawned[0]["model"], "claude-haiku-4-5");
        assert_eq!(spawned[0]["permissionMode"], "acceptEdits");
    }

    /// A failed Claude agent's entry says why and which agent a resume names.
    #[test]
    fn a_failed_subagent_carries_its_error_and_agent_id() {
        let mut tree = SubagentTree::default();
        tree.set_clock(7);
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t1", "name": "Push relay"}),
        );
        let end = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/t1", "state": "failed",
                   "agentId": "a8e1", "error": "API Error: 503"}),
        );
        assert_eq!(
            end,
            [
                json!({"id": "s1/t1", "parent": null, "state": "failed", "agentId": "a8e1", "error": "API Error: 503",
                    "name": "Push relay", "startedAt": 7})
            ]
        );
    }

    /// A `SendMessage` to a subagent's agent id carries the name its list gives it, so the
    /// "Sent to" row names it even when the chat's page holds no row of its Agent call (Leo,
    /// 2026-11-22, on "Sent to a6c31b7e" after a reload). One to an id nothing names, or any other
    /// tool, carries none.
    #[test]
    fn a_send_message_names_its_recipient() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t1",
                   "name": "Watch the cmux-ci run"}),
        );
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/t1",
                   "state": "running", "agentId": "a6c31b7ee45d67550"}),
        );
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t2",
                   "task": "Find why the agent chat pane blanked out"}),
        );
        let recipient = |tree: &mut SubagentTree, update: Value| {
            let mut params = json!({"sessionId": "s1", "update": update});
            tree.annotate(&mut params);
            params.pointer("/_meta/acpmux/recipient").cloned()
        };
        let send = |to: &str| {
            json!({"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "SendMessage",
                   "_meta": {"claude": {"tool": "SendMessage"}}, "rawInput": {"to": to, "message": "Queued"}})
        };
        assert_eq!(
            recipient(&mut tree, send("a6c31b7ee45d67550")),
            Some(json!("Watch the cmux-ci run"))
        );
        assert_eq!(
            recipient(&mut tree, send("s1/t2")),
            Some(json!("Find why the agent chat pane blanked out"))
        );
        assert_eq!(recipient(&mut tree, send("a0000000000000000")), None);
        let read = json!({"sessionUpdate": "tool_call", "toolCallId": "c2", "title": "Read",
                          "_meta": {"claude": {"tool": "Read"}}, "rawInput": {"to": "a6c31b7ee45d67550"}});
        assert_eq!(recipient(&mut tree, read), None);
    }

    /// A subagent's later progress and end repeat the name and task its spawn gave, so a reader
    /// whose page starts after the spawn names it by its description, never "Subagent" (Leo,
    /// 2026-11-03, on "Subagent finished: Subagent" for a background agent an hour old).
    #[test]
    fn later_events_repeat_the_spawns_name_and_task() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t1",
                   "name": "Watch CI", "task": "Watch CI", "prompt": "Wait for the run"}),
        );
        let progress = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/t1", "agentId": "a6ab"}),
        );
        assert_eq!(progress[0]["name"], "Watch CI");
        assert_eq!(progress[0]["task"], "Watch CI");
        assert_eq!(progress[0]["agentId"], "a6ab");
        assert!(progress[0].get("prompt").is_none());
        let end = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/t1", "state": "completed"}),
        );
        assert_eq!(end[0]["name"], "Watch CI");
        assert_eq!(end[0]["task"], "Watch CI");
    }

    /// A subagent's completed or cancelled end, which its harness sends with no agent id, still
    /// says the agentId an earlier event gave it, beside its name and task: a page holding only
    /// that end names the agent (cmux#33292, cmux#33336).
    #[test]
    fn an_end_repeats_the_agent_id_an_earlier_event_gave() {
        for state in ["completed", "cancelled"] {
            let mut tree = SubagentTree::default();
            subagents(
                &mut tree,
                json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t1",
                       "name": "Watch CI", "task": "Watch CI"}),
            );
            subagents(
                &mut tree,
                json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/t1", "agentId": "a6ab"}),
            );
            let end = subagents(
                &mut tree,
                json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/t1", "state": state}),
            );
            assert_eq!(end[0]["state"], state);
            assert_eq!(end[0]["name"], "Watch CI");
            assert_eq!(end[0]["task"], "Watch CI");
            assert_eq!(end[0]["agentId"], "a6ab", "{state}: {end:?}");
        }
        // One whose resume named it (a SendMessage) keeps that id for its later end too.
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/t2", "task": "Fix it"}),
        );
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/t2", "state": "running", "agentId": "a8e1"}),
        );
        let end = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/t2", "state": "completed"}),
        );
        assert_eq!(end[0]["agentId"], "a8e1", "{end:?}");
        assert_eq!(end[0]["task"], "Fix it");
    }

    /// Codex runs a `spawnAgent` child in its own thread: it outlives the turn
    /// that spawned it (the model may end its turn without a `wait`), so it is
    /// background work, and a client never ends it at the turn's end.
    #[test]
    fn codex_spawned_agents_are_background() {
        let mut tree = SubagentTree::default();
        let spawn = subagents(
            &mut tree,
            json!({"sessionUpdate": "tool_call", "toolCallId": "c1",
                   "rawInput": {"prompt": "Audit", "agentsStates": {"t1": {"status": "running"}}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent", "receiverThreadIds": ["t1"]}}}}),
        );
        assert_eq!(spawn.len(), 1);
        assert_eq!(spawn[0]["background"], json!(true));
        let activity = subagents(
            &mut tree,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "c2",
                   "_meta": {"codex": {"subagent": {"threadId": "t1", "path": "/root/auditor", "activity": "working"}}}}),
        );
        assert_eq!(activity[0]["state"], json!("running"));
        assert_eq!(activity[0]["background"], json!(true));
    }

    #[test]
    fn claude_context_occupancy_is_not_reported_as_tokens() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "claude-child"}),
        );
        let mut usage = json!({
            "sessionId": "claude-child",
            "update": {"sessionUpdate": "usage_update", "used": 100, "size": 200000}
        });
        tree.annotate(&mut usage);
        let completed = subagents(
            &mut tree,
            json!({
                "sessionUpdate": "subagent_state_update",
                "subagentSessionId": "claude-child",
                "state": "completed"
            }),
        );
        assert!(
            completed[0].get("tokens").is_none(),
            "context occupancy leaked as tokens: {completed:?}"
        );
    }

    #[test]
    fn claude_context_updates_do_not_erase_a_real_token_total() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "claude-child"}),
        );
        let mut total = json!({
            "sessionId": "claude-child",
            "update": {"sessionUpdate": "usage_update", "totalTokens": 42}
        });
        tree.annotate(&mut total);
        let mut context = json!({
            "sessionId": "claude-child",
            "update": {"sessionUpdate": "usage_update", "used": 100, "size": 200000}
        });
        tree.annotate(&mut context);
        let completed = subagents(
            &mut tree,
            json!({
                "sessionUpdate": "subagent_state_update",
                "subagentSessionId": "claude-child",
                "state": "completed"
            }),
        );
        assert_eq!(completed[0]["tokens"], 42);
    }

    #[test]
    fn subagent_progress_tokens_take_precedence_over_cached_usage() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "child"}),
        );
        let mut usage =
            json!({"sessionId": "child", "update": {"sessionUpdate": "usage_update", "used": 100}});
        tree.annotate(&mut usage);
        let events = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "child", "tokens": 200}),
        );
        assert_eq!(events[0]["tokens"], 200);
        let completed = subagents(
            &mut tree,
            json!({
                "sessionUpdate": "subagent_state_update",
                "subagentSessionId": "child",
                "state": "completed"
            }),
        );
        assert_eq!(completed[0]["tokens"], 200);
        let explicit = subagents(
            &mut tree,
            json!({
                "sessionUpdate": "subagent_state_update",
                "subagentSessionId": "child",
                "state": "completed",
                "tokens": 300,
                "lastMessage": "final answer"
            }),
        );
        assert_eq!(explicit[0]["tokens"], 300);
        assert_eq!(explicit[0]["lastMessage"], "final answer");
    }

    fn stream(tree: &mut SubagentTree, child: &str, message: &str, chunks: &[&str]) {
        for chunk in chunks {
            let mut params = json!({"sessionId": child, "update": {
                "sessionUpdate": "agent_message_chunk", "messageId": message,
                "content": {"type": "text", "text": chunk}}});
            tree.annotate(&mut params);
        }
    }

    fn end(tree: &mut SubagentTree, child: &str, state: &str) -> Value {
        subagents(
            tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": child, "state": state}),
        )
        .remove(0)
    }

    /// Leo, 2026-11-09: the "Subagent finished" card cut the reply inside a bold span. Its
    /// completed end carries the whole reply as `result`; `lastMessage` stays the tray's capped one.
    #[test]
    fn a_completed_end_carries_the_whole_reply_as_result() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "c"}),
        );
        let head = "a".repeat(230);
        let chunks = [head.as_str(), "\n\nSee **the bold", " span here** and", " more after it."];
        stream(&mut tree, "c", "m1", &chunks);
        let whole = chunks.concat();
        assert!(whole.chars().count() > LAST_MESSAGE_CHARS);
        let done = end(&mut tree, "c", "completed");
        assert_eq!(done["lastMessage"].as_str().unwrap().chars().count(), LAST_MESSAGE_CHARS);
        assert!(done["lastMessage"].as_str().unwrap().ends_with('…'));
        assert_eq!(done["result"], json!(whole));
        let preview = &tree.previews["c"];
        assert!(preview.result.is_empty() && preview.result.capacity() == 0, "buffer not freed");
    }

    #[test]
    fn a_short_reply_gets_result_and_only_the_last_message_counts() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "c"}),
        );
        stream(&mut tree, "c", "m1", &["Looking", " around"]);
        stream(&mut tree, "c", "m2", &["Done: ", "**3** files."]);
        let done = end(&mut tree, "c", "completed");
        assert_eq!(done["lastMessage"], "Done: **3** files.");
        assert_eq!(done["result"], "Done: **3** files.");
    }

    #[test]
    fn a_failed_or_cancelled_end_carries_no_result() {
        for state in ["failed", "cancelled"] {
            let mut tree = SubagentTree::default();
            subagents(
                &mut tree,
                json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "c"}),
            );
            stream(&mut tree, "c", "m1", &["partial ", "work"]);
            let done = end(&mut tree, "c", state);
            assert_eq!(done["lastMessage"], "partial work");
            assert!(done.get("result").is_none(), "{state}: {done}");
            assert!(tree.previews["c"].result.is_empty());
        }
    }

    #[test]
    fn an_overlong_reply_omits_result() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "c"}),
        );
        let big = "x".repeat(RESULT_CHARS);
        stream(&mut tree, "c", "m1", &[big.as_str(), "y"]);
        let done = end(&mut tree, "c", "completed");
        assert!(done.get("result").is_none());
        assert_eq!(done["lastMessage"].as_str().unwrap().chars().count(), LAST_MESSAGE_CHARS);
    }

    #[test]
    fn an_explicit_last_message_is_the_result_unless_capped() {
        let mut tree = SubagentTree::default();
        stream(&mut tree, "c", "m1", &["streamed"]);
        let explicit = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "c",
                   "state": "completed", "lastMessage": "final answer"}),
        );
        assert_eq!(explicit[0]["result"], "final answer");
        let capped = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "c",
                   "state": "completed", "lastMessage": "z".repeat(300)}),
        );
        assert!(capped[0].get("result").is_none());
    }

    #[test]
    fn native_and_codex_subagents_carry_orchestration_fields() {
        let mut tree = SubagentTree::default();
        let native = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "claude/task",
                "model": "claude-opus", "effort": "high", "lastMessage": "é".repeat(300)}),
        );
        assert_eq!(native[0]["model"], "claude-opus");
        assert_eq!(native[0]["effort"], "high");
        assert_eq!(native[0]["lastMessage"].as_str().unwrap().chars().count(), 240);

        let codex = subagents(
            &mut tree,
            json!({"sessionUpdate": "tool_call_update",
                "_meta": {"codex": {"subagent": {"threadId": "codex/task",
                    "activity": "working", "model": "gpt-6", "effort": "xhigh",
                    "lastMessage": "Reviewing", "tokens": 1234}}}}),
        );
        assert_eq!(
            codex[0],
            json!({"id": "codex/task", "parent": null,
                "model": "gpt-6", "effort": "xhigh", "lastMessage": "Reviewing", "tokens": 1234,
                "state": "running", "background": true})
        );
    }
    /// A Codex root's native thread id may be echoed by a direct child as a legacy
    /// activity item. It is the root that issued the call, never a child of that
    /// direct child; later root spawns must remain siblings in the model.
    #[test]
    fn codex_root_thread_is_never_inserted_as_a_nested_subagent() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        let review = "review-thread";
        let prior_art = "prior-art-thread";
        tree.set_root(root);

        let first = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-review",
                   "rawInput": {"prompt": "Review", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [review]}}}}),
        );
        assert_eq!(first[0]["id"], review);
        assert_eq!(first[0]["parent"], Value::Null);

        // The child reports an activity item carrying the root's own native id.
        let echoed = subagents_for(
            &mut tree,
            review,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "echo-root",
                   "_meta": {"codex": {"subagent": {"threadId": root,
                     "path": "/root", "activity": "working"}}}}),
        );
        assert!(echoed.is_empty(), "root echo became a child: {echoed:?}");

        let second = subagents_for(
            &mut tree,
            root,
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-prior-art",
                   "rawInput": {"prompt": "Prior art", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [prior_art]}}}}),
        );
        assert_eq!(second[0]["id"], prior_art);
        assert_eq!(second[0]["parent"], Value::Null);
    }

    #[test]
    fn codex_child_sender_remains_the_parent_of_a_grandchild() {
        let mut tree = SubagentTree::default();
        let child = "review-thread";
        let grandchild = "review-helper-thread";
        let first = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-review",
                   "rawInput": {"prompt": "Review", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": "root-native-thread", "receiverThreadIds": [child]}}}}),
        );
        assert_eq!(first[0]["parent"], Value::Null);
        let nested = subagents_for(
            &mut tree,
            child,
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-helper",
                   "rawInput": {"prompt": "Helper", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": child, "receiverThreadIds": [grandchild]}}}}),
        );
        assert_eq!(nested[0]["id"], grandchild);
        assert_eq!(nested[0]["parent"], child);
    }

    #[test]
    fn a_known_child_sender_wins_over_the_wrapper_session_id() {
        let mut tree = SubagentTree::default();
        let child = "review-thread";
        let helper = "review-helper-thread";
        let first = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-review",
                   "rawInput": {"prompt": "Review", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": "root-native-thread", "receiverThreadIds": [child]}}}}),
        );
        assert_eq!(first[0]["parent"], Value::Null);
        let nested = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-helper",
                   "rawInput": {"prompt": "Helper", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": child, "receiverThreadIds": [helper]}}}}),
        );
        assert_eq!(nested[0]["id"], helper);
        assert_eq!(nested[0]["parent"], child);
    }

    #[test]
    fn a_known_root_sender_clears_a_wrong_parent_even_on_a_child_session_update() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        let child = "review-thread";
        let prior_art = "prior-art-thread";
        tree.set_root(root);
        let _ = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-review",
                   "rawInput": {"prompt": "Review", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [child]}}}}),
        );
        // Simulate a malformed persisted first record; the next authoritative
        // root call must normalize it to a direct child.
        let malformed = subagents_for(
            &mut tree,
            child,
            json!({"sessionUpdate": "tool_call", "toolCallId": "old-spawn",
                   "rawInput": {"prompt": "Prior art", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "receiverThreadIds": [prior_art]}}}}),
        );
        assert_eq!(malformed[0]["parent"], child);
        let repaired = subagents_for(
            &mut tree,
            child,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "root-replay",
                   "rawInput": {"prompt": "Prior art", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [prior_art]}}}}),
        );
        assert_eq!(repaired[0]["parent"], Value::Null);
    }

    #[test]
    fn an_unseen_sender_does_not_fall_back_to_the_update_owner() {
        let mut tree = SubagentTree::default();
        let owner = "known-child";
        let _ = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": owner}),
        );
        let child = subagents_for(
            &mut tree,
            owner,
            json!({"sessionUpdate": "tool_call", "toolCallId": "unknown-sender",
                   "rawInput": {"prompt": "Unknown", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": "unseen-child", "receiverThreadIds": ["grandchild"]}}}}),
        );
        assert_eq!(child[0]["parent"], Value::Null);
    }

    #[test]
    fn an_unseen_sender_keeps_the_childs_parent() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        tree.set_root(root);
        let spawn = |tree: &mut SubagentTree, sender: &str, child: &str| {
            subagents_for(
                tree,
                "acp-root",
                json!({"sessionUpdate": "tool_call", "toolCallId": format!("spawn-{child}"),
                       "rawInput": {"prompt": "Work", "agentsStates": {}},
                       "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                         "senderThreadId": sender, "receiverThreadIds": [child]}}}}),
            )
        };
        spawn(&mut tree, root, "child");
        spawn(&mut tree, "child", "grandchild");
        assert_eq!(tree.parents.get("grandchild"), Some(&Some("child".to_owned())));
        // A later update names a sender whose spawn is outside the retained history.
        let again = spawn(&mut tree, "outside-history", "grandchild");
        assert_eq!(again[0]["parent"], "child");
        assert_eq!(tree.parents.get("grandchild"), Some(&Some("child".to_owned())));
    }

    #[test]
    fn a_grandchild_replayed_before_its_parent_is_reparented() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        let child = "child-thread";
        let grandchild = "grandchild-thread";
        tree.set_root(root);

        let early = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-grandchild",
                   "rawInput": {"prompt": "Grandchild", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": child, "receiverThreadIds": [grandchild]}}}}),
        );
        assert_eq!(early[0]["parent"], Value::Null);

        let _ = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-child",
                   "rawInput": {"prompt": "Child", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [child]}}}}),
        );
        assert_eq!(tree.parents.get(grandchild), Some(&Some(child.to_owned())));
    }

    #[test]
    fn an_authoritative_parent_clears_a_stale_pending_sender() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        let parent = "parent-thread";
        let child = "child-thread";
        let unseen = "unseen-sender";
        tree.set_root(root);
        let spawn = |tree: &mut SubagentTree, sender: &str, id: &str| {
            subagents_for(
                tree,
                "acp-root",
                json!({"sessionUpdate": "tool_call", "toolCallId": format!("spawn-{id}"),
                       "rawInput": {"prompt": "Work", "agentsStates": {}},
                       "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                         "senderThreadId": sender, "receiverThreadIds": [id]}}}}),
            )
        };
        let _ = spawn(&mut tree, root, parent);
        let _ = spawn(&mut tree, unseen, child);
        let _ = spawn(&mut tree, root, child);
        let _ = spawn(&mut tree, root, unseen);

        assert_eq!(tree.parents.get(parent), Some(&None));
        assert_eq!(tree.parents.get(child), Some(&None));
        assert_eq!(tree.parents.get(unseen), Some(&None));
    }

    #[test]
    fn learning_the_root_promotes_its_pending_children() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        let child = "child-thread";
        tree.parents.insert(child.to_owned(), Some("stale-parent".to_owned()));
        tree.pending.entry(root.to_owned()).or_default().insert(child.to_owned());

        tree.set_root(root);

        assert_eq!(tree.parents.get(child), Some(&None));
        assert!(!tree.pending.contains_key(root));
    }

    /// A root echo that arrives before the root is known reads as a running
    /// background child. Learning the root later must drop it from the
    /// background set too: no end event ever comes for it, so it would keep the
    /// session busy after the real child finishes.
    #[test]
    fn a_late_known_root_stops_counting_as_a_background_subagent() {
        let mut tree = SubagentTree::default();
        let root = "root-native-thread";
        let review = "review-thread";
        let echoed = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "echo-root",
                   "_meta": {"codex": {"subagent": {"threadId": root,
                     "path": "/root", "activity": "working"}}}}),
        );
        assert_eq!(echoed[0]["background"], json!(true));
        let _ = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-review",
                   "rawInput": {"prompt": "Review", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [review]}}}}),
        );
        assert_eq!(tree.background_running(), 2);
        tree.set_root(root);
        let _ = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "review-done",
                   "_meta": {"codex": {"subagent": {"threadId": review,
                     "activity": "completed"}}}}),
        );
        assert_eq!(tree.background_running(), 0, "the root is not background work");
    }

    /// The tree lives as long as the hub session, but a harness restart or a new
    /// Codex conversation gives the session a new native root id. The new root
    /// must be treated as a root too, not as an ordinary subagent; an echo of it
    /// recorded before the restart was known stops counting as background work.
    #[test]
    fn a_root_learned_after_a_restart_is_also_a_root() {
        let mut tree = SubagentTree::default();
        let first_root = "root-before-restart";
        let root = "root-after-restart";
        let review = "review-thread";
        let prior_art = "prior-art-thread";
        tree.set_root(first_root);

        // After the restart, the new root is echoed before the session metadata
        // names it, so it reads as running background work.
        let early = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "echo-early",
                   "_meta": {"codex": {"subagent": {"threadId": root,
                     "path": "/root", "activity": "working"}}}}),
        );
        assert_eq!(early[0]["background"], json!(true));
        tree.set_root(root);
        assert_eq!(tree.background_running(), 0, "the new root is not background work");

        let first = subagents_for(
            &mut tree,
            "acp-root",
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-review",
                   "rawInput": {"prompt": "Review", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [review]}}}}),
        );
        assert_eq!(first[0]["id"], review);
        assert_eq!(first[0]["parent"], Value::Null);

        let echoed = subagents_for(
            &mut tree,
            review,
            json!({"sessionUpdate": "tool_call_update", "toolCallId": "echo-root",
                   "_meta": {"codex": {"subagent": {"threadId": root,
                     "path": "/root", "activity": "working"}}}}),
        );
        assert!(echoed.is_empty(), "the new root's echo became a child: {echoed:?}");

        let second = subagents_for(
            &mut tree,
            root,
            json!({"sessionUpdate": "tool_call", "toolCallId": "spawn-prior-art",
                   "rawInput": {"prompt": "Prior art", "agentsStates": {}},
                   "_meta": {"codex": {"collaboration": {"tool": "spawnAgent",
                     "senderThreadId": root, "receiverThreadIds": [prior_art]}}}}),
        );
        assert_eq!(second[0]["id"], prior_art);
        assert_eq!(second[0]["parent"], Value::Null);
        assert!(!tree.owns(root), "the new root is not a subagent");
    }

    /// Leo's Session Info (2026-11-02) named most running subagents by their raw ids: a client
    /// that read the chat from a page after a spawn met them through progress, which names none.
    /// Every event carries the name the spawn gave, and a later name replaces it.
    #[test]
    fn a_progress_update_carries_the_name_its_spawn_gave() {
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_a",
                   "name": "Drop server login", "task": "Drop server login"}),
        );
        let progress = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a", "tokens": 10}),
        );
        assert_eq!(progress[0]["name"], json!("Drop server login"));
        let ended = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/toolu_a", "state": "completed"}),
        );
        assert_eq!(ended[0]["name"], json!("Drop server login"));
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a", "name": "Renamed"}),
        );
        let next = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a", "tokens": 11}),
        );
        assert_eq!(next[0]["name"], json!("Renamed"));
        // A task-only spawn names it too.
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_t", "task": "Check the rail"}),
        );
        let later = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_t", "tokens": 1}),
        );
        assert_eq!(later[0]["name"], json!("Check the rail"));
    }

    /// A name holding a secret across the label's cut is masked before the cut, so the cached name a
    /// later nameless event carries holds none of it.
    #[test]
    fn a_cached_name_is_masked_before_its_cut() {
        let body: String = "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS".chars().cycle().take(36).collect();
        let token = format!("gh{}_{body}", "p");
        assert_eq!(crate::secret_scan::mask(&token), "[GitHub Personal Access Token]");
        let name = format!("{} {token}", "x".repeat(50));
        let mut tree = SubagentTree::default();
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_s", "name": name}),
        );
        let later = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_s", "tokens": 1}),
        );
        let cached = later[0]["name"].as_str().unwrap();
        assert!(!cached.contains("aZ3kQ9"), "{cached}");
    }

    /// Leo's chat pane drew a "started working" row of 10+ helpers on every lag re-read that met
    /// them through progress, then dropped it once their spawns were read: flicker. Every event
    /// of a subagent says when the tree read its spawn, so the pane draws a start only for one it
    /// saw start.
    #[test]
    fn a_spawn_and_its_progress_carry_the_same_started_at() {
        let mut tree = SubagentTree::default();
        tree.set_clock(1_000_000);
        let spawned = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_a",
                   "name": "Helper"}),
        );
        assert_eq!(spawned[0]["startedAt"], json!(1_000_000u64));
        tree.set_clock(1_060_000);
        let progress = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a",
                   "tokens": 10, "elapsedMs": 59_000}),
        );
        assert_eq!(progress[0]["startedAt"], json!(1_000_000u64));
        tree.set_clock(1_090_000);
        let ended = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "s1/toolu_a",
                   "state": "completed"}),
        );
        assert_eq!(ended[0]["startedAt"], json!(1_000_000u64));
    }

    /// A Codex agent first met live through its status (no spawn) starts there, and keeps that
    /// start on its later records; a replayed one says no start (cmux#65887).
    #[test]
    fn a_live_status_first_subagent_starts_there_and_a_replayed_one_does_not() {
        let mut tree = SubagentTree::default();
        tree.set_clock(3_000_000);
        let first = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "codex-a",
                   "state": "running"}),
        );
        assert_eq!(first[0]["startedAt"], json!(3_000_000u64), "{first:?}");
        tree.set_clock(3_090_000);
        let ended = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_state_update", "subagentSessionId": "codex-a",
                   "state": "completed"}),
        );
        assert_eq!(ended[0]["startedAt"], json!(3_000_000u64), "{ended:?}");

        let mut params = json!({"sessionId": "s1", "update": {"sessionUpdate": "subagent_state_update",
            "subagentSessionId": "codex-b", "state": "running"}});
        tree.annotate_live(&mut params, false);
        let replayed = &params["_meta"]["acpmux"]["subagents"][0];
        assert!(replayed.get("startedAt").is_none(), "{replayed:?}");
    }

    /// A subagent first met through progress (its spawn was before the page read) starts its
    /// `elapsedMs` before that progress, and keeps that start; one with no `elapsedMs` has none.
    #[test]
    fn a_progress_first_subagent_starts_its_elapsed_before() {
        let mut tree = SubagentTree::default();
        tree.set_clock(2_000_000);
        let first = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_p",
                   "tokens": 5, "elapsedMs": 45_000}),
        );
        assert_eq!(first[0]["startedAt"], json!(1_955_000u64));
        tree.set_clock(2_010_000);
        let next = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_p",
                   "tokens": 6, "elapsedMs": 55_200}),
        );
        assert_eq!(next[0]["startedAt"], json!(1_955_000u64), "an estimate is kept, not redrawn");

        let bare = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_q",
                   "tokens": 1}),
        );
        assert!(bare[0].get("startedAt").is_none(), "{bare:?}");
    }

    #[test]
    fn a_logged_spawn_keeps_its_recorded_started_at() {
        let mut tree = SubagentTree::default();
        tree.set_clock(90_000);
        let mut spawn = json!({"sessionId": "s1", "update": {
            "sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_a"
        }});
        tree.annotate_at(&mut spawn, false, 500);
        assert_eq!(spawn["_meta"]["acpmux"]["subagents"][0]["startedAt"], json!(500));
        let mut tree: SubagentTree =
            serde_json::from_value(serde_json::to_value(tree).unwrap()).unwrap();
        let progress = subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a",
                   "elapsedMs": 1_000}),
        );
        assert_eq!(progress[0]["startedAt"], json!(500));
    }

    #[test]
    fn a_checkpoint_without_started_at_still_loads() {
        let mut tree = SubagentTree::default();
        tree.set_clock(500);
        subagents(
            &mut tree,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_a"}),
        );
        let mut checkpoint = serde_json::to_value(tree).unwrap();
        let preview = checkpoint["previews"]["s1/toolu_a"].as_object_mut().unwrap();
        preview.remove("started_at");
        preview.remove("started_exact");
        let mut restored: SubagentTree = serde_json::from_value(checkpoint).unwrap();
        restored.set_clock(2_000);
        let progress = subagents(
            &mut restored,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a",
                   "elapsedMs": 1_500}),
        );
        assert_eq!(progress[0]["startedAt"], json!(500));
    }

    /// A tree rebuilt from the log gives the live one the spawn time it read, over an estimate.
    #[test]
    fn adopt_carries_the_logs_started_at() {
        let mut log = SubagentTree::default();
        log.set_clock(500);
        subagents(
            &mut log,
            json!({"sessionUpdate": "subagent_spawned", "subagentSessionId": "s1/toolu_a"}),
        );
        let mut live = SubagentTree::default();
        live.set_clock(10_000);
        subagents(
            &mut live,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a",
                   "elapsedMs": 9_000}),
        );
        live.adopt(log);
        let next = subagents(
            &mut live,
            json!({"sessionUpdate": "subagent_progress", "subagentSessionId": "s1/toolu_a",
                   "tokens": 2}),
        );
        assert_eq!(next[0]["startedAt"], json!(500u64));
    }
}

#[cfg(test)]
#[path = "subagents_background_tests.rs"]
mod background_tests;

#[path = "subagents_opencode.rs"]
mod opencode;
