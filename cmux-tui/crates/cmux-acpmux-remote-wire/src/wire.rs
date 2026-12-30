//! The state machine of one remote chat's wire. See the crate docs for the shape: inputs in,
//! [`Effect`]s out, run in order by the app. Every call the machine asks for carries a `task`
//! number; the app answers it with [`Wire::done`] (the daemon's JSON as text, or a [`Failure`]).

use crate::json_emit;
use crate::json_fast::{self, JsonKind, RawField};
use crate::parse;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::hash::{BuildHasher, Hasher};

/// JSON-RPC `code` of a refused method; `data.code` carries the names below.
pub const UNSUPPORTED_CODE: i64 = -32601;
pub const UNSUPPORTED: &str = "remote.unsupported";
pub const READ_ONLY: &str = "agent_session.read_only";
/// A sign-in step acpmux refused (its reason in `data.reason`).
pub const LOGIN_REFUSED: &str = "agent_login.refused";
/// A side question acpmux refused (its reason in `data.reason`).
pub const BTW_REFUSED: &str = "btw.refused";
/// The relay's mark on a Trust answer for a home folder the person chose there.
pub const HOME_CHOSEN_PARAM: &str = "cmuxHomeChosen";
pub const SIDE_CHAT_METHOD: &str = "_acpmux/side_chat";
/// Fork from here and Fork Conversation (direct.ts `fork`), served where `initialize` listed it.
pub const FORK_METHOD: &str = "acp.session.fork";

const TOLD_PROMPT: u8 = 1 << 0;
const TOLD_FIRST_TOKEN: u8 = 1 << 1;

/// What the app's wire was made with.
#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct Config {
    /// The chat's session (its store record) when the wire starts with a daemon attachment;
    /// `None` for a new chat that has no session until its first `session/new`.
    pub session: Option<String>,
    /// The attachment observes without permission to prompt, cancel or answer.
    pub read_only: bool,
    pub host: Option<String>,
    pub links_alias: Option<String>,
    /// The app can answer the folder trust question (`acp.trust.get`/`set`).
    pub trust: bool,
    /// The app can say whether the machine is the person's own Cloud VM.
    pub owner_cloud: bool,
    /// The app can start a chat there (a new chat's wire).
    pub start: bool,
    /// The app wants the send timeline's milestones.
    pub milestone: bool,
    pub serves_login: bool,
    pub serves_side: bool,
    /// False for a Cloud machine: it holds no provider login, so no on-machine sign-in is offered.
    pub machine_sign_in: bool,
    /// The app can sign a sessionless chat's agent in on its machine.
    pub machine_login: bool,
    /// A new chat's machine forks chats through a turn (`agent-session-fork-v1`, the host's own read).
    pub serves_fork: bool,
    /// The app notes this chat's names on its tab and workspace (`chatNoted`).
    pub notes_chat: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            session: None,
            read_only: false,
            host: None,
            links_alias: None,
            trust: false,
            owner_cloud: false,
            start: false,
            milestone: false,
            serves_login: false,
            serves_side: false,
            machine_sign_in: true,
            machine_login: false,
            serves_fork: false,
            notes_chat: false,
        }
    }
}

/// A refused daemon call: its stable `error_code` (`agent_session.*`) and text.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(default)]
pub struct Failure {
    pub code: String,
    pub message: String,
    /// The folder a refused start named (`agent_session.untrusted_folder`).
    pub folder: Option<String>,
    /// A refused start's typed facts for the page's `data`, never words.
    pub facts: BTreeMap<String, String>,
}

/// One push of the daemon's attachment; `data` is the daemon's own JSON text.
/// Streaming `Deserialize` lives in [`crate::event_serde`].
#[derive(Debug, Clone)]
pub enum Event {
    Record {
        data: String,
    },
    Permission {
        data: String,
    },
    Changed {
        data: String,
    },
    Presence {
        data: String,
    },
    Closed {
        reason: String,
    },
    /// A call an agent in the chat made on its machine (cmux#66086): `{callId, operation, params}`.
    HostCall {
        data: String,
    },
    /// A kind a newer daemon pushes that this wire doesn't know: skipped, never a parse failure.
    Unknown,
}

/// What the app does, in order.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "effect", rename_all = "snake_case")]
pub enum Effect {
    /// Send `frame` to the page.
    Emit { frame: String },
    /// Call a verb of the chat's daemon client; answer with `done(task, json text or failure)`.
    /// `cancel`, `detach`, `typing`, `view` and `permission` answer `{}`.
    Call { task: u64, verb: &'static str, args: Value },
    /// Read what `initialize` names: `owned` (the Cloud owner answer), `login` and `side` (the
    /// client's `servesLogin` and `servesSide`), each only when asked; answer `{owned, login, side}`.
    /// `fork` (the client's `servesFork`) likewise; answer `{owned, login, side, fork}`.
    Probe { task: u64, owner_cloud: bool, login: bool, side: bool, fork: bool },
    /// Start the chat on that machine; answer `{session, surface, read_only?}`.
    Start { task: u64, cwd: Option<String>, harness: Option<String>, model: Option<String> },
    /// The folder trust question or answer; answer with acpmux's reply JSON.
    Trust { task: u64, cwd: String, level: Option<String>, home_chosen: bool },
    /// One sign-in step of a sessionless chat on its machine.
    MachineLogin { task: u64, op: String, fields: BTreeMap<String, String> },
    /// Decode the base64 `data` as an image and answer `{"src": ...}`.
    DecodeImage { task: u64, data: String },
    /// Note the parents of daemon-listed children (under `host`, and `alias` as one daemon).
    NoteLinks { summaries: Vec<Value>, host: Option<String>, alias: Option<String> },
    /// Note a side chat as `parent`'s child under each host; the effects after it wait for it.
    NoteSide { side: String, parent: String, hosts: Vec<Option<String>> },
    /// Hand this chat's names (`summary`, already capped) to the app under each host, and again
    /// as `alias` when the tab names the chat otherwise. `note` orders them: a note older than the
    /// last one the app delivered is dropped. The app adds its wire token.
    NoteChat { note: u64, summary: Value, hosts: Vec<String>, alias: Option<String> },
    /// Tell the app's store this wire detached from each chat it noted (`{host, session}`), once.
    DetachChats { notes: Vec<Value> },
    /// Check one agent call against the app's caller policy, run it there and answer it on the
    /// attachment (`hostReply`). `params` is the call's own object.
    HostCall { call_id: u64, operation: String, params: Value },
    /// Answer an agent call refused here (a read-only view takes none).
    HostReply { call_id: u64, code: &'static str, message: &'static str },
    /// The machine completed a Claude sign-in.
    ClaudeSignedIn,
    /// A milestone of the send timeline, once each.
    Tell { step: &'static str },
    /// End the daemon attachment and its connection.
    CloseClient,
    /// The page's path ended by itself.
    ClosePage { code: i64, reason: String },
}

/// The answer to one page frame: whether the wire took it, and what to do.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct Step {
    pub accepted: bool,
    pub effects: Vec<Effect>,
}

#[derive(Debug)]
pub(crate) enum Id {
    None,
    Int(u64),
    Raw(String),
}

impl Id {
    #[inline]
    fn from_raw_field(field: Option<RawField<'_>>) -> Self {
        let Some(field) = field else {
            return Self::None;
        };
        if field.kind == JsonKind::Number
            && let Some(n) = json_fast::parse_strict_u64_raw(field.raw)
        {
            return Self::Int(n);
        }
        match json_fast::canonical_json_raw(field) {
            Some(s) => Self::Raw(s),
            None => Self::None,
        }
    }

    #[inline]
    pub(crate) fn is_none(&self) -> bool {
        matches!(self, Self::None)
    }

    #[inline]
    pub(crate) fn approx_len(&self) -> usize {
        match self {
            Self::None => 0,
            Self::Int(_) => 20,
            Self::Raw(s) => s.len(),
        }
    }

    #[inline]
    pub(crate) fn push_to(&self, out: &mut String) {
        match self {
            Self::None => {}
            Self::Int(n) => json_emit::push_u64_str(out, *n),
            Self::Raw(s) => out.push_str(s),
        }
    }
}

/// How the answer of a task becomes the page's reply.
#[derive(Debug)]
pub(crate) enum Kind {
    Init {
        id: Id,
        extensions: Vec<&'static str>,
        sessionless: bool,
    },
    /// The daemon's JSON as the result.
    Plain(Id),
    /// An empty `{}` result.
    Unit(Id),
    Prompt {
        id: Id,
        session: String,
        prompt: String,
    },
    Attach {
        id: Id,
        watch: bool,
    },
    Children {
        id: Id,
        summary: Option<Value>,
    },
    Events(Id),
    Image(Id),
    Login {
        id: Id,
        code: &'static str,
        what: &'static str,
        /// A `finish` step: a Claude sign-in it completes is told to the app.
        finish: bool,
    },
    Fork {
        id: Id,
        parent: String,
    },
    Side {
        id: Id,
        parent: String,
        prompted: bool,
    },
    Start {
        id: Id,
        cwd: Option<String>,
    },
}

/// Small-buffer task table: zero hashing for `<= 8` concurrent tasks (the common case is 1),
/// spilling to a `HashMap` only if many tasks are concurrently in flight.
struct TaskTable {
    inline: Vec<(u64, Kind, bool)>,
    overflow: Option<HashMap<u64, (Kind, bool)>>,
}

impl TaskTable {
    const INLINE_LIMIT: usize = 8;

    fn new() -> Self {
        Self { inline: Vec::new(), overflow: None }
    }

    #[inline]
    fn insert(&mut self, task: u64, kind: Kind, serial: bool) {
        if let Some(map) = &mut self.overflow {
            map.insert(task, (kind, serial));
            return;
        }
        if self.inline.len() < Self::INLINE_LIMIT {
            self.inline.push((task, kind, serial));
            return;
        }
        let mut map = HashMap::with_capacity(Self::INLINE_LIMIT.saturating_mul(2));
        for (id, k, s) in self.inline.drain(..) {
            map.insert(id, (k, s));
        }
        map.insert(task, (kind, serial));
        self.overflow = Some(map);
    }

    #[inline]
    fn remove(&mut self, task: u64) -> Option<(Kind, bool)> {
        if let Some(map) = &mut self.overflow {
            return map.remove(&task);
        }
        let idx = self.inline.iter().position(|(id, _, _)| *id == task)?;
        let (_, kind, serial) = self.inline.swap_remove(idx);
        Some((kind, serial))
    }
}

/// One remote chat's wire.
pub struct Wire {
    pub(crate) cfg: Config,
    pub(crate) closed: bool,
    pub(crate) has_client: bool,
    pub(crate) read_only: bool,
    pub(crate) session: Option<String>,
    pub(crate) resolved: Option<String>,
    pub(crate) starting: bool,
    told: u8,
    next_task: u64,
    tasks: TaskTable,
    /// A model, mode or option pick is with the daemon: the next waits, so picks reach it in order.
    pick_busy: bool,
    picks: VecDeque<(u64, &'static str, Value)>,
    rng_state: u64,
    /// The latest chat note's number, and each host and session the notes named (detached on close).
    noted: u64,
    noted_at: Vec<(String, String)>,
}

impl Wire {
    pub fn new(mut cfg: Config) -> Self {
        let has_client = cfg.session.is_some();
        if has_client {
            cfg.start = false;
            cfg.milestone = false;
            cfg.serves_login = false;
            cfg.serves_side = false;
            cfg.machine_login = false;
            cfg.serves_fork = false;
        } else {
            // A Cloud machine holds no provider login, so it never offers the on-machine sign-in.
            cfg.serves_login = cfg.serves_login && cfg.machine_sign_in;
            cfg.machine_login = cfg.machine_login && cfg.machine_sign_in;
        }
        Self {
            closed: false,
            has_client,
            read_only: has_client && cfg.read_only,
            session: cfg.session.clone(),
            resolved: None,
            starting: false,
            told: 0,
            next_task: 1,
            tasks: TaskTable::new(),
            pick_busy: false,
            picks: VecDeque::new(),
            rng_state: 0,
            noted: 0,
            noted_at: Vec::new(),
            cfg,
        }
    }

    // MARK: Inputs

    /// One frame of the page, already checked by the host.
    pub fn frame(&mut self, text: &str) -> Step {
        if self.closed {
            return Step::default();
        }
        let mut method: Option<Cow<'_, str>> = None;
        let mut id_field: Option<RawField<'_>> = None;
        let mut params_raw: Option<&str> = None;
        if json_fast::visit_top_level_object(text, |key, field| match key.as_ref() {
            "method" => method = json_fast::decode_field_string(field),
            "id" => id_field = Some(field),
            "params" => params_raw = (field.kind == JsonKind::Object).then_some(field.raw),
            _ => {}
        })
        .is_none()
        {
            return Step::default();
        }
        let Some(method) = method else {
            return Step::default();
        };
        let id = Id::from_raw_field(id_field);
        let mut fx = Vec::with_capacity(1);
        self.dispatch_raw(&mut fx, id, &method, params_raw);
        Step { accepted: true, effects: fx }
    }

    /// One push of the daemon's attachment.
    pub fn event(&mut self, event: Event) -> Vec<Effect> {
        let mut fx = Vec::with_capacity(1);
        match event {
            Event::Record { data } => self.forward(&mut fx, "_acpmux/event", &data),
            Event::Permission { data } => {
                self.forward(&mut fx, "_acpmux/permission_pending", &data);
            }
            Event::Changed { data } => self.handle_changed(&mut fx, &data),
            Event::Presence { data } => {
                // Only this chat's set (the daemon streams no other's).
                let mut sid: Option<Cow<'_, str>> = None;
                if json_fast::visit_top_level_object(&data, |key, field| {
                    if key == "sessionId" {
                        sid = json_fast::decode_field_string(field);
                    }
                })
                .is_none()
                {
                    return fx;
                }
                if sid.as_deref().is_some_and(|s| self.names_str(s)) {
                    self.notify(&mut fx, "_acpmux/presence", &data);
                }
            }
            Event::HostCall { data } => self.host_called(&mut fx, &data),
            Event::Closed { reason } => {
                // The page reconnects (a fresh wire and daemon connection) and replays from the
                // newest seq it holds; this attachment's connection ends now.
                if self.close(&mut fx) && self.has_client {
                    fx.push(Effect::CloseClient);
                    fx.push(Effect::ClosePage { code: 1012, reason });
                }
            }
            Event::Unknown => {}
        }
        fx
    }

    /// FFI fast path for `cmux_acpmux_remote_wire_event`: encodes hot `Record` / `Permission`
    /// notifications directly into JSON bytes without allocating an intermediate `frame: String`
    /// or `Vec<Effect>`.
    pub(crate) fn event_ffi_json(&mut self, event: Event) -> Option<Vec<u8>> {
        match &event {
            Event::Record { data } | Event::Permission { data } => {
                if !json_fast::is_structured_json(data) {
                    return Some(b"[]".to_vec());
                }
                let awaiting_first_token =
                    self.cfg.milestone && (self.told & TOLD_FIRST_TOKEN) == 0;
                if !self.closed && !awaiting_first_token {
                    let method = match &event {
                        Event::Record { .. } => "_acpmux/event",
                        _ => "_acpmux/permission_pending",
                    };
                    return Some(json_emit::serialize_single_notify_ffi_json(method, data));
                }
            }
            _ => {}
        }
        let fx = self.event(event);
        json_emit::serialize_effects_json(&fx)
    }

    fn handle_changed(&mut self, fx: &mut Vec<Effect>, data: &str) {
        let mut session_raw: Option<&str> = None;
        let mut session_id: Option<Cow<'_, str>> = None;
        let is_obj = json_fast::visit_top_level_object(data, |key, field| match key.as_ref() {
            "session" => session_raw = (field.kind == JsonKind::Object).then_some(field.raw),
            "sessionId" => session_id = json_fast::decode_field_string(field),
            _ => {}
        })
        .is_some();
        if !is_obj {
            if json_fast::is_structured_json(data) {
                self.notify(fx, "_acpmux/session_changed", data);
            }
            return;
        }
        // A child's change (the daemon streams only this session's descendants): a new
        // child joins the chat's Subagents summary and the sidebar's tree.
        if let (Some(sraw), Some(id)) = (session_raw, session_id) {
            if self.names_str(&id) {
                if self.can_note_chat()
                    && let Some((names, _)) = json_fast::chat_names_from_raw(sraw, Some(&id))
                {
                    self.emit_note_chat(fx, names);
                }
            } else if let Ok(session @ Value::Object(_)) = serde_json::from_str::<Value>(sraw) {
                self.note_links(fx, vec![session]);
            }
        }
        self.notify(fx, "_acpmux/session_changed", data);
    }

    /// The page's path ended (the host's decision).
    pub fn cancel(&mut self) -> Vec<Effect> {
        let mut fx = Vec::new();
        if self.close(&mut fx) && self.has_client {
            fx.push(Effect::CloseClient);
        }
        fx
    }

    /// The answer of the call, probe or start `task` asked for.
    pub fn done(&mut self, task: u64, outcome: Result<String, Failure>) -> Vec<Effect> {
        let mut fx = Vec::with_capacity(1);
        let Some((kind, serial)) = self.tasks.remove(task) else { return fx };
        self.finish(&mut fx, kind, outcome);
        if serial {
            self.pick_busy = false;
            if let Some((next, verb, args)) = self.picks.pop_front() {
                self.pick_busy = true;
                fx.push(Effect::Call { task: next, verb, args });
            }
        }
        fx
    }

    // MARK: Output

    pub(crate) fn answer(
        &mut self,
        fx: &mut Vec<Effect>,
        id: &Id,
        outcome: Result<String, Failure>,
    ) {
        match outcome {
            Ok(raw) => self.reply_raw(fx, id, &raw),
            Err(e) => self.fail_simple(fx, id, &e.code, &e.message),
        }
    }

    #[inline]
    pub(crate) fn reply_raw(&mut self, fx: &mut Vec<Effect>, id: &Id, raw_result: &str) {
        if id.is_none() {
            return;
        }
        let mut frame = String::with_capacity(
            32usize.saturating_add(id.approx_len()).saturating_add(raw_result.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame.push_str(r#","result":"#);
        frame.push_str(raw_result);
        frame.push('}');
        self.emit(fx, frame);
    }

    pub(crate) fn reply(&mut self, fx: &mut Vec<Effect>, id: &Id, result: &Value) {
        if id.is_none() {
            return;
        }
        let encoded = result.to_string();
        let mut frame = String::with_capacity(
            32usize.saturating_add(id.approx_len()).saturating_add(encoded.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame.push_str(r#","result":"#);
        frame.push_str(&encoded);
        frame.push('}');
        self.emit(fx, frame);
    }

    pub(crate) fn fail_simple(&mut self, fx: &mut Vec<Effect>, id: &Id, code: &str, message: &str) {
        if id.is_none() {
            return;
        }
        let mut frame = String::with_capacity(
            80usize
                .saturating_add(id.approx_len())
                .saturating_add(code.len())
                .saturating_add(message.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame.push_str(r#","error":{"code":-32601,"data":{"code":"#);
        json_emit::push_json_str(&mut frame, code);
        frame.push_str(r#"},"message":"#);
        json_emit::push_json_str(&mut frame, message);
        frame.push_str("}}");
        self.emit(fx, frame);
    }

    pub(crate) fn fail(
        &mut self,
        fx: &mut Vec<Effect>,
        id: &Id,
        code: &str,
        message: &str,
        mut data: Map<String, Value>,
    ) {
        if data.is_empty() {
            return self.fail_simple(fx, id, code, message);
        }
        if id.is_none() {
            return;
        }
        data.insert("code".to_owned(), Value::String(code.to_owned()));
        let error = json!({"code": UNSUPPORTED_CODE, "message": message, "data": data});
        let encoded = error.to_string();
        let mut frame = String::with_capacity(
            32usize.saturating_add(id.approx_len()).saturating_add(encoded.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame.push_str(r#","error":"#);
        frame.push_str(&encoded);
        frame.push('}');
        self.emit(fx, frame);
    }

    pub(crate) fn refuse(&mut self, fx: &mut Vec<Effect>, id: &Id, method: &str) {
        if id.is_none() {
            return;
        }
        let mut frame = String::with_capacity(
            140usize.saturating_add(id.approx_len()).saturating_add(method.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame
            .push_str(r#","error":{"code":-32601,"data":{"code":"remote.unsupported"},"message":"#);
        let mut msg = String::with_capacity(method.len().saturating_add(48));
        msg.push_str(method);
        msg.push_str(" is not available for a chat on another machine");
        json_emit::push_json_str(&mut frame, &msg);
        frame.push_str("}}");
        self.emit(fx, frame);
    }

    pub(crate) fn refuse_read_only(&mut self, fx: &mut Vec<Effect>, id: &Id, method: &str) {
        if id.is_none() {
            return;
        }
        let mut frame = String::with_capacity(
            148usize.saturating_add(id.approx_len()).saturating_add(method.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","id":"#);
        id.push_to(&mut frame);
        frame.push_str(
            r#","error":{"code":-32601,"data":{"code":"agent_session.read_only"},"message":"#,
        );
        let mut msg = String::with_capacity(method.len().saturating_add(48));
        msg.push_str(method);
        msg.push_str(" is not available on a read-only agent session");
        json_emit::push_json_str(&mut frame, &msg);
        frame.push_str("}}");
        self.emit(fx, frame);
    }

    #[inline]
    fn forward(&mut self, fx: &mut Vec<Effect>, method: &str, params: &str) {
        if json_fast::is_structured_json(params) {
            self.notify(fx, method, params);
        }
    }

    #[inline]
    pub(crate) fn notify(&mut self, fx: &mut Vec<Effect>, method: &str, params: &str) {
        let mut frame = String::with_capacity(
            40usize.saturating_add(method.len()).saturating_add(params.len()),
        );
        frame.push_str(r#"{"jsonrpc":"2.0","method":""#);
        frame.push_str(method);
        frame.push_str(r#"","params":"#);
        frame.push_str(params);
        frame.push('}');
        self.emit(fx, frame);
    }

    #[inline]
    pub(crate) fn emit(&mut self, fx: &mut Vec<Effect>, frame: String) {
        let first_token = self.cfg.milestone
            && (self.told & TOLD_FIRST_TOKEN) == 0
            && parse::is_first_token(&frame);
        if !self.closed {
            fx.push(Effect::Emit { frame });
        }
        if first_token {
            self.tell(fx, "first token");
        }
    }

    pub(crate) fn tell(&mut self, fx: &mut Vec<Effect>, step: &'static str) {
        if !self.cfg.milestone {
            return;
        }
        let bit = match step {
            "prompt" => TOLD_PROMPT,
            "first token" => TOLD_FIRST_TOKEN,
            _ => return,
        };
        if (self.told & bit) == 0 {
            self.told |= bit;
            fx.push(Effect::Tell { step });
        }
    }

    pub(crate) fn note_links(&mut self, fx: &mut Vec<Effect>, summaries: Vec<Value>) {
        if self.cfg.host.is_none() && summaries.is_empty() {
            return;
        }
        let alias = self.cfg.links_alias.clone().filter(|a| Some(a) != self.cfg.host.as_ref());
        fx.push(Effect::NoteLinks { summaries, host: self.cfg.host.clone(), alias });
    }

    // MARK: State

    #[inline]
    pub(crate) fn task(&mut self, kind: Kind, serial: bool) -> u64 {
        let task = self.next_task;
        self.next_task = self.next_task.wrapping_add(1);
        self.tasks.insert(task, kind, serial);
        task
    }

    pub(crate) fn call(
        &mut self,
        fx: &mut Vec<Effect>,
        kind: Kind,
        verb: &'static str,
        args: Value,
        serial: bool,
    ) {
        if !self.has_client {
            let id = match kind {
                Kind::Plain(id) | Kind::Unit(id) | Kind::Events(id) | Kind::Image(id) => id,
                Kind::Fork { id, .. }
                | Kind::Prompt { id, .. }
                | Kind::Attach { id, .. }
                | Kind::Login { id, .. }
                | Kind::Side { id, .. } => id,
                Kind::Init { id, .. } | Kind::Children { id, .. } | Kind::Start { id, .. } => id,
            };
            return self.reply_raw(fx, &id, "{}");
        }
        let task = self.task(kind, serial);
        if serial && self.pick_busy {
            self.picks.push_back((task, verb, args));
            return;
        }
        self.pick_busy = self.pick_busy || serial;
        fx.push(Effect::Call { task, verb, args });
    }

    fn close(&mut self, fx: &mut Vec<Effect>) -> bool {
        if std::mem::replace(&mut self.closed, true) {
            return false;
        }
        self.noted = self.noted.wrapping_add(1);
        let notes: Vec<Value> = std::mem::take(&mut self.noted_at)
            .into_iter()
            .map(|(host, session)| json!({"host": host, "session": session}))
            .collect();
        if !notes.is_empty() {
            fx.push(Effect::DetachChats { notes });
        }
        true
    }

    pub(crate) fn child_hosts(&self) -> Vec<Option<String>> {
        let alias = self.cfg.links_alias.clone().filter(|a| Some(a) != self.cfg.host.as_ref());
        let mut hosts = vec![self.cfg.host.clone()];
        hosts.extend(alias.map(Some));
        hosts
    }

    #[inline]
    pub(crate) fn can_note_chat(&self) -> bool {
        self.cfg.host.is_some() && self.cfg.notes_chat && !self.read_only && !self.closed
    }

    pub(crate) fn note_chat(&mut self, fx: &mut Vec<Effect>, summary: &Map<String, Value>) {
        if !self.can_note_chat() {
            return;
        }
        let names = chat_names(summary);
        self.emit_note_chat(fx, names);
    }

    pub(crate) fn emit_note_chat(&mut self, fx: &mut Vec<Effect>, names: Map<String, Value>) {
        let Some(host) = self.cfg.host.clone() else { return };
        let id = names.get("sessionId").and_then(Value::as_str);
        let alias = self.session.clone().filter(|s| Some(s.as_str()) != id);
        let alias_host = self.cfg.links_alias.clone().filter(|a| a != &host);
        let mut hosts = Vec::with_capacity(if alias_host.is_some() { 2 } else { 1 });
        hosts.push(host);
        if let Some(ah) = alias_host {
            hosts.push(ah);
        }
        for host in &hosts {
            for session in [id, alias.as_deref()].into_iter().flatten() {
                if !self.noted_at.iter().any(|(h, s)| h == host && s == session) {
                    self.noted_at.push((host.clone(), session.to_owned()));
                }
            }
        }
        self.noted = self.noted.wrapping_add(1);
        fx.push(Effect::NoteChat { note: self.noted, summary: Value::Object(names), hosts, alias });
    }

    fn host_called(&mut self, fx: &mut Vec<Effect>, data: &str) {
        if !self.has_client {
            return;
        }
        let mut call_id: Option<u64> = None;
        let mut operation: Option<Cow<'_, str>> = None;
        let mut params_raw: Option<&str> = None;
        if json_fast::visit_top_level_object(data, |key, field| match key.as_ref() {
            "callId" => {
                call_id = (field.kind == JsonKind::Number)
                    .then(|| json_fast::parse_strict_u64_raw(field.raw))
                    .flatten();
            }
            "operation" => operation = json_fast::decode_field_string(field),
            "params" => params_raw = (field.kind == JsonKind::Object).then_some(field.raw),
            _ => {}
        })
        .is_none()
        {
            return;
        }
        let (Some(call_id), Some(operation)) = (call_id, operation) else {
            return;
        };
        if self.read_only {
            let message = "a read-only view of a chat takes no calls from it";
            return fx.push(Effect::HostReply { call_id, code: READ_ONLY, message });
        }
        let params = params_raw
            .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
            .filter(Value::is_object)
            .unwrap_or_else(|| Value::Object(Map::new()));
        fx.push(Effect::HostCall { call_id, operation: operation.into_owned(), params });
    }

    pub(crate) fn names(&self, value: Option<&Value>) -> bool {
        value.and_then(Value::as_str).is_some_and(|name| self.names_str(name))
    }

    #[inline]
    pub(crate) fn names_str(&self, name: &str) -> bool {
        self.session.as_deref().is_some_and(|s| name == s || self.resolved.as_deref() == Some(name))
    }

    pub(crate) fn fresh_id(&mut self) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        if self.rng_state == 0 {
            let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
            hasher.write_u64(self.next_task);
            self.rng_state = hasher.finish() | 1;
        }
        let mut next_u64 = || {
            self.rng_state = self.rng_state.wrapping_add(0x9e37_79b9_7f4a_7c15);
            let mut z = self.rng_state;
            z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
            z ^ (z >> 31)
        };
        let hi = next_u64();
        let lo = next_u64();
        let bits = ((u128::from(hi) << 64) | u128::from(lo)) & !(0xf << 76) & !(0x3 << 62)
            | (4 << 76)
            | (0x2 << 62);
        let bytes = bits.to_be_bytes();
        let mut out = String::with_capacity(36);
        for (idx, &b) in bytes.iter().enumerate() {
            if matches!(idx, 4 | 6 | 8 | 10) {
                out.push('-');
            }
            out.push(char::from(*HEX.get(usize::from(b >> 4)).unwrap_or(&b'0')));
            out.push(char::from(*HEX.get(usize::from(b & 0x0f)).unwrap_or(&b'0')));
        }
        out
    }
}

/// The `initialize` answer: always `origin: "remote"`; `ownerCloud` only on the person's own Cloud
/// VM; the `agent_login` feature where that machine's daemon relays the chat's own sign-in, and
/// `agent_login_machine` where a chat with no session yet signs its agent in on its machine.
pub fn initialized(
    extensions: &[&str],
    owner_cloud: bool,
    login: bool,
    side: bool,
    fork: bool,
    machine_login: bool,
) -> Value {
    let mut acpmux = Map::new();
    acpmux.insert("origin".to_owned(), json!("remote"));
    acpmux.insert("extensions".to_owned(), json!(extensions));
    if owner_cloud {
        acpmux.insert("ownerCloud".to_owned(), json!(true));
    }
    let mut features: Vec<&str> = Vec::with_capacity(4);
    if login {
        features.push("agent_login");
    }
    features.push("btw_inline");
    if side {
        features.push("side_chat");
    }
    if machine_login {
        features.push("agent_login_machine");
    }
    acpmux.insert("features".to_owned(), json!(features));
    if fork {
        acpmux.insert("operations".to_owned(), json!([FORK_METHOD]));
    }
    json!({"protocolVersion": 1, "agentCapabilities": {}, "_meta": {"acpmux": acpmux}})
}

/// The fields of a chat summary its names are read from (`AgentTurnStateStore.remoteFields`):
/// each string capped at 4096 scalars, at most 8 former names, and the turn state (a short word
/// and a flag). Never its icon bytes or any other field.
pub fn chat_names(summary: &Map<String, Value>) -> Map<String, Value> {
    const CAP: usize = 4096;
    let mut names = Map::new();
    for key in [
        "sessionId",
        "title",
        "titleSource",
        "lastPrompt",
        "name",
        "harness",
        "family",
        "displayName",
    ] {
        if let Some(text) = summary.get(key).and_then(Value::as_str) {
            names.insert(key.to_owned(), Value::String(json_fast::cap_chars(text, CAP)));
        }
    }
    if let Some(indicator) =
        summary.get("indicator").and_then(Value::as_str).filter(|i| i.len() <= 16)
    {
        names.insert("indicator".to_owned(), Value::String(indicator.to_owned()));
    }
    if let Some(unread) = summary.get("unread").and_then(Value::as_bool) {
        names.insert("unread".to_owned(), Value::Bool(unread));
    }
    if let Some(former) = summary.get("formerNames").and_then(Value::as_array) {
        let skip = former.len().saturating_sub(8);
        let kept: Vec<Value> = former
            .iter()
            .skip(skip)
            .filter_map(Value::as_str)
            .map(|s| Value::String(json_fast::cap_chars(s, CAP)))
            .collect();
        names.insert("formerNames".to_owned(), Value::Array(kept));
    }
    names
}
