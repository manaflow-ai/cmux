//! Part of `Hub`; see `hub/mod.rs`. Cursor paging and kind filters over a
//! session's event log, shared by `_acpmux/events` and `_acpmux/attach`.

use super::*;

/// `session/update` kinds that carry no renderable transcript content.
const NON_TRANSCRIPT_UPDATES: &[&str] = &[
    "usage_update",
    "available_commands_update",
    "current_mode_update",
    "config_option_update",
    // A compaction's summary is context a handoff carries, not a chat row.
    "compaction_summary",
    // A suggested next prompt is composer state, not a chat row (`claude_stdio/prompt_suggestions.rs`).
    "prompt_suggestion",
];

/// Updates a `transcript` stream hears live but a page leaves out (`matches_live`): a
/// suggested next prompt is valid only until the next turn (`claude_stdio/prompt_suggestions.rs`).
const LIVE_TRANSCRIPT_UPDATES: &[&str] = &["prompt_suggestion"];

/// Mux records a chat client renders. `turn_end` and `turn_error` are left
/// out because every turn also records `turn_result`.
pub const TRANSCRIPT_MUX_KINDS: &[&str] = &[
    "_acpmux/message",
    // A fork whose agent did not start says so in its transcript (`fork.rs` `start_later`).
    "fork_start_failed",
    "user_message",
    "queued",
    "dequeued",
    "queue_removed",
    "prompt_retracted",
    // A steer taken back before the agent read it (`queue_edit.rs` `withdraw`).
    "steer_withdrawn",
    // A steer the agent read (`steer_end.rs`): its row offers no take-back from then on.
    "steer_read",
    // Another agent's steer a Stop ended the turn of before its agent read it: it starts the
    // next turn (`steer_end.rs`).
    "steer_returned",
    // A Stop began ending the turn (`cancel.rs`): a message logged after it draws after the
    // stop line, not above it (#33754).
    "stopping",
    // Edit queued prompt, Move up / Move down, and a queue a failed turn holds:
    // the queue a chat client shows changes with them.
    "queue_updated",
    "queue_order",
    "queue_paused",
    "queue_resumed",
    // The owner approved or declined a prompt that waited for them (`queue_approve.rs`).
    "queue_approved",
    "queue_declined",
    "turn_started",
    // Where a send says it came from, beside its prompt (`sender_harness.rs`): its row's chip.
    "sender_claim",
    // Where a chat seeded from a Claude Code transcript's newest page has older turns
    // (`hub/native_history.rs`): the pane that pages back to it reads on from the transcript.
    "native_history",
    // The turn's agent has said nothing since its prompt, and then its model's first sign
    // (`silent_turn.rs`).
    "turn_silent",
    "turn_heard",
    "turn_alive",
    // A bounded tool-call loop started or made progress (`loop_detector.rs`).
    "loop_detected",
    "loop_cleared",
    // A turn's last reply's claims and the runs that back them or not (`claim_check.rs`).
    "claim_checks",
    // The harness retries the turn's failed model request (`turn_retry.rs`).
    "turn_retrying",
    "turn_result",
    // A turn the person did not start, around its rows (`background_turn.rs`).
    "background_turn",
    "permission_request",
    "permission_auto",
    "permission_decision",
    "permission_group",
    "permission_chat_allowance",
    "message_superseded",
    "failover",
    // Cards the chat draws under a turn: the away recap (`away_recap.rs`), the memory inbox's
    // offer and its answer (`memory_inbox.rs`). A record left off this list never reaches a
    // chat client.
    "recap",
    "memory_offer",
    "memory_resolved",
    // A policy narrower than approve-all that the chat's harness cannot keep
    // (`policy_mode.rs`): the chat says so where it happened.
    "policy_unenforced",
    // A line from outside any chat, such as cmux Cloud's after it resized the machine
    // (`server/methods/host_notice.rs`).
    "host_notice",
    // A chat moved to another place from the place menu (`server/place_set.rs`).
    "moved",
    // A model name read as its catalog id, or a turn retried under it (`model_alias.rs`).
    "model_rewrite",
    "model_reroute",
    // A sustained overload moved the chat to a smaller model, or back
    // (`auto_resume/capacity_failover.rs`).
    "capacity_failover",
    "capacity_restored",
    "forked",
    "imported",
    "session_offer",
    "session_offer_decision",
    "mode",
    "model",
    "stopped",
    "exited",
    // The agent process started again: a client reads a subagent the old
    // process left running as stopped, as `processes.rs` does its processes.
    "resumed",
    "reopened",
    "host_started",
    "host_ended",
    // A plan built in new worktrees, and the build kept (`plan_build.rs`): the chat's card.
    "plan_build",
    // A model race snapshot updates the parent's compare view and must travel with transcript
    // subscriptions, including reconnect paging.
    "race",
    // The chat's plan usage limits, whole, after a harness report changed them
    // (`permissions.rs` `USAGE_LIMITS_KIND`): the composer's plan ring. A v1 attach is already at
    // a remote cmux-tui's 8 kinds, so it reaches an open pane with `transcript`, as `race` does.
    "usage_limits",
];

/// Which records a page or a live event stream carries. `kinds` entries are
/// either a category (`transcript`, `mux`, `wire`, `all`) or an exact record
/// kind; a record passes when any entry matches.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct EventFilter {
    kinds: Option<Vec<String>>,
    /// A page read newest first leaves out what newer tool call updates in it make moot
    /// (`store/superseded.rs`). Pages only; a live stream ignores it.
    omit_superseded: bool,
    /// Only one subagent's own records (`_acpmux/events` `subagent`): the updates acpmux tagged
    /// with it (`_meta.acpmux.subagent`, its own words and calls) and those that start or change
    /// it (`_meta.acpmux.subagents[].id`, its spawn and its end). A subagent pane reads its
    /// subagent with it when the chat's loaded page no longer holds that subagent.
    subagent: Option<String>,
    /// Records past this many bytes go as stubs (`_acpmux/events` `recordMaxBytes`): a page
    /// always carries its first record, so without it one large record is the whole page, every
    /// time it is asked. A durable watch on a peer chat asked for the same 1 MB record every
    /// few seconds for good (2026-11-10). The stub keeps the record's seq, dir and kind.
    record_max: Option<usize>,
    /// A tool call record past this many bytes goes with its output cut to its head
    /// (`_acpmux/events` `toolOutputMaxBytes`, `hub/tool_output_cut.rs`): the phone's pages.
    tool_output_max: Option<usize>,
    /// Runs of a streamed reply's chunks go joined, one record a run (`_acpmux/events`
    /// `joinChunks`, `hub/chunk_join.rs`): the phone's open and its older pages.
    join_chunks: bool,
    /// A durable watch's `match` text (`_acpmux/events` `match`): a stub of a reply chunk says
    /// whether its whole text held it, since the stub no longer holds that text.
    pattern: Option<String>,
}

impl EventFilter {
    pub fn all() -> Self {
        Self::default()
    }

    /// The `kinds` parameter that parses back to this filter's kinds (null: every record).
    pub fn kinds_value(&self) -> Value {
        self.kinds.as_ref().map_or(Value::Null, |k| serde_json::json!(k))
    }

    /// Parse the `kinds` parameter: absent or null means every record.
    pub fn parse(v: Option<&Value>) -> Result<Self, RpcError> {
        match v {
            None | Some(Value::Null) => Ok(Self::all()),
            Some(Value::String(s)) => Ok(Self { kinds: Some(vec![s.clone()]), ..Self::default() }),
            Some(Value::Array(a)) => {
                let mut kinds = Vec::with_capacity(a.len());
                for k in a {
                    let k = k.as_str().ok_or_else(|| {
                        RpcError::invalid_params("kinds must be an array of strings")
                    })?;
                    kinds.push(k.to_owned());
                }
                Ok(Self { kinds: Some(kinds), ..Self::default() })
            }
            Some(_) => Err(RpcError::invalid_params("kinds must be an array of strings")),
        }
    }

    /// For a page a client bounds by bytes (it names `maxBytes`): the app's open and its older
    /// pages. Every call still ends as logged; a reader that wants every record (an export, a
    /// lane report) names no bound and reads them all.
    pub fn omitting_superseded(mut self, on: bool) -> Self {
        self.omit_superseded = on;
        self
    }

    /// Only subagent `id`'s own records (``subagent_owns``); `None` or a blank id keeps them all.
    pub fn of_subagent(mut self, id: Option<&str>) -> Self {
        self.subagent = id.filter(|id| !id.is_empty()).map(str::to_owned);
        self
    }

    /// Records over `bytes` go as stubs (``fit``); `None` keeps the usual message-sized limit.
    pub fn stubbing_over(mut self, bytes: Option<usize>) -> Self {
        self.record_max = bytes;
        self
    }

    /// Tool call records over `bytes` go with their output cut (``tool_output_cut``); `None`
    /// sends every record's output whole.
    pub fn cutting_tool_output(mut self, bytes: Option<usize>) -> Self {
        self.tool_output_max = bytes.filter(|b| *b > 0);
        self
    }

    /// A newest-first page joins each run of streamed chunks into one record (``chunk_join``).
    pub fn joining_chunks(mut self, on: bool) -> Self {
        self.join_chunks = on;
        self
    }

    /// `rec` (of `bytes`, when known) as the page carries it: its tool output cut when the
    /// reader asked for that, then a stub when it is still past `over`.
    fn shape(
        &self,
        rec: EventRecord,
        bytes: Option<usize>,
        over: Option<usize>,
    ) -> (EventRecord, usize) {
        let bytes = bytes.unwrap_or_else(|| record_bytes(&rec));
        let (rec, bytes) = match self.tool_output_max {
            Some(max) => super::tool_output_cut::cut_tool_output(rec, bytes, max),
            None => (rec, bytes),
        };
        fit_sized(rec, bytes, over, self.pattern.as_deref())
    }

    /// The text a stubbed reply chunk is checked for (``stub_msg``); `None` or blank: none.
    pub fn matching(mut self, pattern: Option<&str>) -> Self {
        self.pattern = pattern.filter(|p| !p.is_empty()).map(str::to_owned);
        self
    }

    /// The most bytes a record goes out whole with, in a page bounded by bytes or not.
    fn stub_over(&self, bounded: bool) -> Option<usize> {
        match (bounded, self.record_max) {
            (_, Some(max)) => Some(max.min(MAX_RECORD_BYTES)),
            (true, None) => Some(MAX_RECORD_BYTES),
            (false, None) => None,
        }
    }

    /// Bytes every line of a matching record holds: a subagent's id as the log writes the JSON
    /// string (``subagent_owns`` reads it from `_meta.acpmux`), so a store passes the chat's other
    /// lines unparsed (`Store::scan_matching`). None when any line may match.
    fn line_needle(&self) -> Option<Vec<u8>> {
        serde_json::to_vec(self.subagent.as_deref()?).ok()
    }

    /// Whether a page reads only kinds the log keeps copies of (`store/kind_index.rs`
    /// `INDEXED_KINDS`): exact kinds, none a group (`transcript`, `mux`, `wire`, `all`), and no
    /// subagent. Such a page is read with `Store::scan_back_indexed` (`Hub::events_page`).
    fn reads_indexed_kinds(&self) -> bool {
        self.subagent.is_none()
            && self.kinds.as_ref().is_some_and(|kinds| {
                !kinds.is_empty()
                    && kinds.iter().all(|k| crate::store::INDEXED_KINDS.contains(&k.as_str()))
            })
    }

    /// The exact kinds of a page [`Self::reads_indexed_kinds`] holds, as `Store::scan_kinds_after`
    /// takes them; None for every other page.
    fn indexed_kinds(&self) -> Option<Vec<&str>> {
        self.reads_indexed_kinds()
            .then(|| self.kinds.iter().flatten().map(String::as_str).collect())
    }

    pub fn is_all(&self) -> bool {
        match &self.kinds {
            None => true,
            Some(k) => k.iter().any(|k| k == "all"),
        }
    }

    /// True when no record with this `dir` and `kind` can match, so a store can
    /// pass its line without parsing it. False means "parse and ask `matches`":
    /// an `in` record's kind alone does not say whether it is an agent update,
    /// except for the kinds that never are (raw harness lines, responses, load
    /// replays and bookkeeping updates).
    pub fn surely_skips(&self, dir: &[u8], kind: &[u8]) -> bool {
        // A subagent's records are agent updates, never mux records.
        if self.subagent.is_some() && dir != b"in" {
            return true;
        }
        let Some(kinds) = &self.kinds else { return false };
        !kinds.iter().any(|k| match k.as_str() {
            "all" | "wire" => true,
            "transcript" => transcript_may_match(dir, kind),
            "mux" => dir == b"mux",
            exact => kind == exact.as_bytes(),
        })
    }

    /// `matches` for a record as it happens, sent to a client's event stream: a `transcript`
    /// subscription also hears a live suggested next prompt (`LIVE_TRANSCRIPT_UPDATES`), which
    /// a page never holds, so a local, remote or peer chat's composer gets it with no extra kind.
    pub fn matches_live(&self, rec: &EventRecord) -> bool {
        self.matches(rec)
            || (is_agent_update(rec)
                && LIVE_TRANSCRIPT_UPDATES.contains(&rec.kind.as_str())
                && self.kinds.as_ref().is_some_and(|k| k.iter().any(|k| k == "transcript")))
    }

    pub fn matches(&self, rec: &EventRecord) -> bool {
        if let Some(id) = &self.subagent
            && !subagent_owns(rec, id)
        {
            return false;
        }
        let Some(kinds) = &self.kinds else { return true };
        kinds.iter().any(|k| match k.as_str() {
            "all" => true,
            "transcript" => is_transcript(rec),
            "mux" => rec.dir == "mux",
            "wire" => is_wire(rec),
            exact => rec.kind == exact,
        })
    }
}

/// Whether `rec` is one of subagent `id`'s own records: an agent update acpmux tagged with it, or
/// one that starts or changes it (`subagents.rs` writes both into `_meta.acpmux`).
fn subagent_owns(rec: &EventRecord, id: &str) -> bool {
    if !is_agent_update(rec) {
        return false;
    }
    let Some(mux) = rec.msg.pointer("/params/_meta/acpmux") else { return false };
    mux.get("subagent").and_then(Value::as_str) == Some(id)
        || mux.get("subagents").and_then(Value::as_array).is_some_and(|changes| {
            changes.iter().any(|change| change.get("id").and_then(Value::as_str) == Some(id))
        })
}

fn is_agent_update(rec: &EventRecord) -> bool {
    rec.dir == "in" && rec.msg.get("method").and_then(Value::as_str) == Some(method::SESSION_UPDATE)
}

/// A record a chat transcript renders: an agent `session/update` that is
/// not a load replay or bookkeeping, or a mux record in `TRANSCRIPT_MUX_KINDS`.
pub fn is_transcript(rec: &EventRecord) -> bool {
    if is_agent_update(rec) {
        return !rec.kind.ends_with(".replay")
            && !NON_TRANSCRIPT_UPDATES.contains(&rec.kind.as_str());
    }
    rec.dir == "mux" && TRANSCRIPT_MUX_KINDS.contains(&rec.kind.as_str())
}

/// Whether a record with this `dir` and `kind` may be a transcript record
/// (`is_transcript`); false only when it surely is not.
fn transcript_may_match(dir: &[u8], kind: &[u8]) -> bool {
    match dir {
        b"mux" => TRANSCRIPT_MUX_KINDS.iter().any(|k| k.as_bytes() == kind),
        // A live agent update's kind is its `sessionUpdate` (hub/tap.rs); a raw
        // harness line keeps its `claude.` or `codex.` method (`codex_app_server::tap_kind`)
        // and a reply is `response`. A Codex chat's raw app-server lines (a resumed thread's
        // `codex.response` is its whole history) were parsed whole and dropped: the newest
        // page of a long Codex chat parsed 84 to 148 MB of them for 200 records.
        b"in" => {
            !kind.ends_with(b".replay")
                && !kind.starts_with(b"claude.")
                && !kind.starts_with(b"codex.")
                && kind != b"response"
                && !NON_TRANSCRIPT_UPDATES.iter().any(|k| k.as_bytes() == kind)
        }
        _ => false,
    }
}

/// Raw protocol traffic: requests, responses, replays and harness lines.
fn is_wire(rec: &EventRecord) -> bool {
    let live_update = is_agent_update(rec) && !rec.kind.ends_with(".replay");
    (rec.dir == "in" || rec.dir == "out") && !live_update
}

struct ByteCounter(usize);

impl std::io::Write for ByteCounter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0 = self.0.saturating_add(buf.len());
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// About what a record adds to a page's JSON: the record as written, escapes and all, plus the
/// `sessionId` the page adds. Uses a zero-allocation counting writer instead of allocating a
/// serialized String per candidate record.
pub(super) fn record_bytes(rec: &EventRecord) -> usize {
    let mut counter = ByteCounter(0);
    let len = if serde_json::to_writer(&mut counter, rec).is_ok() { counter.0 } else { 0 };
    len + 120
}

/// The most JSON one page holds when the caller names no `maxBytes`, and the most it may
/// name. A page's records are parsed trees until the reply is written, many times their
/// JSON: one read of a whole 31 MB log held about 1 GB (huge-blue, 2026-10-21), and a 4 MiB
/// page still grew the daemon by 95 MB. A longer read takes more pages through `hasMore`;
/// the app's pages are 128 and 256 KiB. A page also goes out as one message, under
/// `rpc::MAX_MESSAGE_BYTES`: 5000 records of a chat with long tool outputs were 32.8 MB.
pub const DEFAULT_PAGE_BYTES: usize = 1 << 20;
pub const MAX_PAGE_BYTES: usize = 4 << 20;

/// A page's byte limit from `maxBytes`: [`DEFAULT_PAGE_BYTES`] when absent, at most
/// [`MAX_PAGE_BYTES`].
pub fn page_bytes(params: &Value) -> usize {
    let asked = params.get("maxBytes").and_then(Value::as_u64);
    asked
        .map_or(DEFAULT_PAGE_BYTES, |b| usize::try_from(b).unwrap_or(usize::MAX))
        .min(MAX_PAGE_BYTES)
}

/// The most JSON one record may hold in a page: a page always carries at least one record and
/// goes out as one message, so a record must leave room under `rpc::MAX_MESSAGE_BYTES` for the
/// reply around it.
pub const MAX_RECORD_BYTES: usize = crate::rpc::MAX_MESSAGE_BYTES - (1 << 20);

/// A record (of `bytes`) past `over` (no message can carry it, or past the caller's
/// `recordMaxBytes`) goes as a stub with its kind and seq: what it left out, and how much
/// (``stub_msg``). Also returns what the record adds to the page.
fn fit_sized(
    mut rec: EventRecord,
    bytes: usize,
    over: Option<usize>,
    pattern: Option<&str>,
) -> (EventRecord, usize) {
    if over.is_none_or(|max| bytes <= max) {
        return (rec, bytes);
    }
    rec.msg = stub_msg(&rec.msg, bytes, pattern);
    // A kind is an agent's own name for its update, and can be the large part.
    if rec.kind.len() > ENVELOPE_FIELD_BYTES {
        rec.kind.clear();
    }
    let stub = record_bytes(&rec);
    (rec, stub)
}

/// The longest top-level string, and key, a stub keeps from its record (``stub_msg``).
const STUB_FIELD_BYTES: usize = 256;

/// The most JSON a stub's `msg` holds: well under any page's budget, whatever the record held.
pub const STUB_BYTES: usize = 8 * 1024;
/// How much of a stubbed reply chunk's text a stub keeps at each end, at least: enough for a
/// watch's `match` that spans into the chunk from the one before it, or out of it into the next.
const STUB_TEXT_CHARS: usize = 1024;
/// Where a reply chunk holds its text.
const STUB_TEXT_AT: &str = "/params/update/content/text";

/// What a stubbed record's `msg` becomes, at most [`STUB_BYTES`] of JSON. First what the stub
/// left out (`_meta.acpmux.omitted`: its bytes; for a reply chunk whether its whole text held the
/// reader's `match`, so a stub never reads as a non-match, and the ends of that text; whether it
/// was a subagent's), then the record's short top-level fields, ids first, while they fit. A
/// stub that had to leave fields or text out says `truncated`.
pub(super) fn stub_msg(msg: &Value, bytes: usize, pattern: Option<&str>) -> Value {
    let mut omitted = serde_json::Map::new();
    omitted.insert("bytes".into(), json!(bytes));
    omitted.insert("reason".into(), json!("too_large"));
    if msg.pointer("/params/_meta/acpmux/subagent").is_some() {
        omitted.insert("subagent".into(), json!(true));
    }
    let text = msg.pointer(STUB_TEXT_AT).and_then(Value::as_str);
    if let (Some(text), Some(pattern)) = (text, pattern) {
        omitted.insert("matched".into(), json!(text.contains(pattern)));
    }
    let mut fields = serde_json::Map::new();
    let build = |omitted: &serde_json::Map<String, Value>,
                 fields: &serde_json::Map<String, Value>| {
        let mut msg = fields.clone();
        msg.insert("_meta".into(), json!({"acpmux": {"omitted": omitted}}));
        Value::Object(msg)
    };
    let size = |v: &Value| serde_json::to_string(v).map_or(usize::MAX, |s| s.len());
    let mut truncated = false;
    // Room left for the `truncated` flag, added once the fields are in.
    let fill = STUB_BYTES - r#","truncated":true"#.len();
    let short: Vec<(&String, &Value)> = msg
        .as_object()
        .into_iter()
        .flatten()
        .filter(|(k, v)| {
            k.as_str() != "_meta"
                && k.len() <= STUB_FIELD_BYTES
                && match v {
                    Value::String(s) => s.len() <= STUB_FIELD_BYTES,
                    Value::Number(_) | Value::Bool(_) | Value::Null => true,
                    _ => false,
                }
        })
        .collect();
    let is_id = |k: &str| k == "id" || k.ends_with("Id") || k.ends_with("_id");
    // The text's ends go in first, before any field, each at least the pattern's length (at most
    // `MAX_MATCH_BYTES`, `server/watches.rs`) always: a match that runs out of this chunk into the
    // next, or into this one from the last, is found only from them. That floor may pass
    // STUB_BYTES on text that escapes long (6 bytes a char at worst), still far under any page's
    // record bound.
    if let Some(text) = text {
        let chars = text.chars().count();
        let floor = pattern.map_or(0, |p| p.chars().count()).min(chars);
        let mut keep = STUB_TEXT_CHARS.max(floor);
        let wanted = keep.min(chars);
        loop {
            let head: String = text.chars().take(keep.max(floor)).collect();
            let tail: String = text.chars().skip(chars.saturating_sub(keep.max(floor))).collect();
            omitted.insert("textHead".into(), json!(head));
            omitted.insert("textTail".into(), json!(tail));
            if keep == 0 || size(&build(&omitted, &fields)) <= fill {
                break;
            }
            keep /= 2;
        }
        truncated |= keep.min(chars) < wanted;
    }
    for &(k, v) in short.iter().filter(|(k, _)| is_id(k)) {
        fields.insert(k.clone(), v.clone());
        if size(&build(&omitted, &fields)) > fill {
            fields.remove(k);
            truncated = true;
        }
    }
    for &(k, v) in short.iter().filter(|(k, _)| !is_id(k)) {
        fields.insert(k.clone(), v.clone());
        if size(&build(&omitted, &fields)) > fill {
            fields.remove(k);
            truncated = true;
        }
    }
    if truncated {
        omitted.insert("truncated".into(), json!(true));
    }
    build(&omitted, &fields)
}

/// What a record's `msg` becomes when no message can carry it: what it left out, and how much.
pub fn omitted(bytes: usize) -> Value {
    json!({"_meta": {"acpmux": {"omitted": {"bytes": bytes, "reason": "too_large"}}}})
}

/// The most a reply carrying records holds before its JSON-RPC envelope: the same one MiB room
/// as a record's ([`MAX_RECORD_BYTES`]) for the id, the wrapper and a relaying peer's name.
pub const MAX_REPLY_BYTES: usize = MAX_RECORD_BYTES;

/// The fields of `_acpmux/attach`'s `session` that only its detail carries
/// (`Hub::session_detail`), each copied whole from what the agent said: the first a reply that
/// must fit gives up, largest first, each to its empty value.
const DETAIL_FIELDS: &[(&str, fn() -> Value)] = &[
    ("modes", || Value::Null),
    ("configOptions", || Value::Null),
    ("models", || Value::Null),
    ("agentInfo", || Value::Null),
    ("agentCapabilities", || Value::Null),
    ("usage", || Value::Null),
    ("goal", || Value::Null),
    ("contextBreakdown", || Value::Null),
    ("usageLimits", || Value::Null),
    ("availableCommands", || Value::Null),
    ("rulesJson", || Value::Null),
    ("pending", || Value::Array(Vec::new())),
];

/// The `session` fields that name the chat and where it runs, besides its `sessionId`: they go
/// last, only when nothing else is left to give up, so no value an agent sets (a title, a tag,
/// its own session id in `sessionReceipt`) can keep a chat from opening.
const IDENTITY_FIELDS: &[&str] =
    &["id", "qualifiedSessionId", "sessionReceipt", "status", "harness", "cwd", "peer"];

/// A record envelope field (`kind`, `dir`) past this is given up with the record's `msg`.
const ENVELOPE_FIELD_BYTES: usize = 1 << 10;

/// `value`'s empty value of its own type: what a field given up becomes after the detail's.
fn empty_like(value: &Value) -> Value {
    match value {
        Value::String(_) => Value::String(String::new()),
        Value::Array(_) => Value::Array(Vec::new()),
        Value::Object(_) => Value::Object(serde_json::Map::new()),
        _ => Value::Null,
    }
}

/// Makes a reply of records fit one message when each part fits but together they do not:
/// `_acpmux/attach`'s page and its `turnOpener` each keep a record of up to
/// [`MAX_RECORD_BYTES`], so a large prompt and its large answer were an 18.9 MB reply refused
/// as `message.too_large` at every open, and the chat never opened again (Leo, 2026-10-31:
/// "this is completely hardlocked bc of message size").
///
/// First the largest records' `msg` become [`omitted`] stubs, largest first, until the reply
/// fits; every record keeps its seq and time, and its kind unless that is past
/// [`ENVELOPE_FIELD_BYTES`]. The records are `events` (an array of
/// `_acpmux/event` values) and `turnOpener` (one). If it still does not fit, the `session`
/// detail's own fields ([`DETAIL_FIELDS`]) go, largest first, and then any other field but
/// the chat's identity ([`IDENTITY_FIELDS`]), each to its empty value and named in
/// `session._meta.acpmux.omitted`; the pane then reads as for an older acpmux that sent none.
/// Last, since an agent's own ids (`sessionReceipt.agentSessionId`) reach them too, the
/// identity fields go the same way. Only `sessionId`, acpmux's own id, always stays, so what
/// is left is at most that id and the records' envelopes, a few hundred bytes each.
pub fn fit_reply(reply: &mut Value) {
    let size = |value: &Value| {
        let mut counter = ByteCounter(0);
        if serde_json::to_writer(&mut counter, value).is_ok() { counter.0 } else { usize::MAX }
    };
    let mut bytes = size(reply);
    if bytes <= MAX_REPLY_BYTES {
        return;
    }
    let mut records: Vec<(String, usize)> = reply
        .get("events")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
        .map(|(index, record)| (format!("/events/{index}"), size(record)))
        .collect();
    if let Some(opener) = reply.get("turnOpener").filter(|opener| opener.is_object()) {
        records.push(("/turnOpener".to_owned(), size(opener)));
    }
    records.sort_by_key(|(_, bytes)| std::cmp::Reverse(*bytes));
    for (at, record_size) in records {
        if bytes <= MAX_REPLY_BYTES {
            return;
        }
        let Some(record) = reply.pointer_mut(&at).and_then(Value::as_object_mut) else {
            continue;
        };
        // Each change only shrinks the record: a stub smaller than its msg, an empty value.
        if let Some(msg) = record.get_mut("msg") {
            let msg_size = size(&*msg);
            let stub = omitted(msg_size);
            if size(&stub) < msg_size {
                *msg = stub;
            }
        }
        // The envelope too: an agent's own `sessionUpdate` name is its `kind`.
        for (name, value) in record.iter_mut() {
            if name != "seq" && name != "msg" && size(&*value) > ENVELOPE_FIELD_BYTES {
                *value = empty_like(&*value);
            }
        }
        let Some(record) = reply.pointer(&at) else { continue };
        bytes = bytes - record_size + size(record);
    }
    let Some(session) = reply.get_mut("session").and_then(Value::as_object_mut) else { return };
    let mut left_out = Vec::new();
    // The detail's fields first, then the rest but the chat's identity, then that identity but
    // its sessionId; each pass largest first.
    let detail: Vec<(String, Value)> = DETAIL_FIELDS
        .iter()
        .filter_map(|&(name, empty)| session.get(name).map(|_| (name.to_owned(), empty())))
        .collect();
    let rest: Vec<(String, Value)> = session
        .iter()
        .filter(|(name, _)| {
            *name != "sessionId"
                && !IDENTITY_FIELDS.contains(&name.as_str())
                && !DETAIL_FIELDS.iter().any(|(detail, _)| detail == name)
        })
        .map(|(name, value)| (name.clone(), empty_like(value)))
        .collect();
    let identity: Vec<(String, Value)> = IDENTITY_FIELDS
        .iter()
        .filter_map(|&name| session.get(name).map(|value| (name.to_owned(), empty_like(value))))
        .collect();
    for pass in [detail, rest, identity] {
        let mut fields: Vec<(String, Value, usize)> = pass
            .into_iter()
            .filter_map(|(name, empty)| {
                let field_size = session.get(&name).map(size)?;
                Some((name, empty, field_size))
            })
            .collect();
        fields.sort_by_key(|(_, _, bytes)| std::cmp::Reverse(*bytes));
        for (name, empty, field_size) in fields {
            if bytes <= MAX_REPLY_BYTES {
                break;
            }
            let empty_size = size(&empty);
            if empty_size >= field_size {
                break;
            }
            bytes = bytes - field_size + empty_size;
            session.insert(name.clone(), empty);
            left_out.push(Value::String(name));
        }
    }
    if !left_out.is_empty() {
        session.insert(
            "_meta".to_owned(),
            json!({"acpmux": {"omitted": {"fields": left_out, "reason": "too_large"}}}),
        );
    }
}

/// One page of a session's log, oldest first.
#[derive(Debug, Default)]
pub struct EventPage {
    pub events: Vec<EventRecord>,
    /// More matching records exist beyond the page: older ones when paging
    /// backwards, newer ones (below `before`) when paging forwards.
    pub has_more: bool,
}

impl Hub {
    /// Read a page of matching records with `after < seq < before`.
    /// `newest` picks the last `limit` of them instead of the first. A page
    /// also ends before its records' JSON would pass `max_bytes` (the reply a
    /// remote client downloads); it always holds at least one record.
    pub fn events_page(
        &self,
        id: &str,
        after: u64,
        before: Option<u64>,
        limit: usize,
        max_bytes: Option<usize>,
        newest: bool,
        filter: &EventFilter,
    ) -> Result<EventPage> {
        let before = before.unwrap_or(u64::MAX);
        // A subagent's page starts where its records start, once a read proved where
        // (`subagent_starts.rs`): a subagent that began late in a long chat no longer reads
        // the chat before it.
        let start = self.subagent_start(id, filter);
        let after = match start.as_ref().and_then(|s| s.seq) {
            Some(first) => after.max(first.saturating_sub(1)),
            None => after,
        };
        // Whether this read covers the log from its start: its first match is the subagent's.
        let proves = start.as_ref().is_some_and(|s| s.seq.is_none()) && after == 0;
        let mut first_match: Option<u64> = None;
        let bounded = max_bytes.is_some();
        let over = filter.stub_over(bounded);
        // An ask in the log reads as acpmux shows it now (`Hub::display_logged`).
        let session = self.session_get(id);
        let mut page = EventPage::default();
        let mut bytes = 0usize;
        // Whether the page is full before `rec`: by count, or by size once it holds a record.
        let mut full = |rec_bytes: usize, found: usize| {
            if found == limit {
                return true;
            }
            let Some(max) = max_bytes else { return false };
            bytes += rec_bytes;
            found > 0 && bytes > max
        };
        if limit == 0 || !newest {
            let mut found = 0usize;
            // The subagent id's searcher, built once for the page, not once per line
            // (`store::Needle`).
            let needle = filter.line_needle().map(|n| crate::store::Needle::new(&n));
            // A line of a kind the filter never wants passes unparsed, as a page read back does
            // (`skip` below): a kinds page read forward from the start parsed the chat's every
            // line, and the app asks for one on each open (about 30% of the daemon's busy CPU
            // on Leo's Mac, 2026-11-29). A line at or past `before` is parsed, so the read stops.
            let may_match = |line: &[u8]| {
                let wanted = crate::store::line_head(line).is_none_or(|(seq, dir, kind)| {
                    seq >= before || !filter.surely_skips(dir, kind)
                });
                wanted && needle.as_ref().is_none_or(|needle| needle.in_line(line))
            };
            let mut visit = |rec: EventRecord| {
                if rec.seq >= before {
                    return false;
                }
                if !filter.matches(&rec) {
                    return true;
                }
                first_match.get_or_insert(rec.seq);
                let mut rec = rec;
                self.display_logged(session.as_deref(), &mut rec);
                let (rec, rec_bytes) = filter.shape(rec, None, over);
                if full(rec_bytes, found) {
                    page.has_more = true;
                    return false;
                }
                found += 1;
                page.events.push(rec);
                true
            };
            // A page of kinds the log keeps copies of reads the copies (`store/kind_index.rs`),
            // as the newest-first page below does: read forward, it still looked at every line's
            // head. A peer's outbox checks whether a chat holds its message by paging that chat's
            // `_acpmux/message` records from seq 0, once a minute per held message, and with 8
            // held against 1-3 GB chats the reads took 38% of a core of the NIGHTLY daemon on a
            // person's Mac (227 s busy in 10 min, 2,514 pages, 2026-12-03).
            match filter.indexed_kinds() {
                Some(kinds) => self.store.scan_kinds_after(id, after, &kinds, &mut visit)?,
                None => self.store.scan_matching(id, after, &may_match, &mut visit)?,
            }
            if proves && let (Some(start), Some(first)) = (start, first_match) {
                self.page_replies.starts.put(id, &start.subagent, &start.kinds, start.stamp, first);
            }
            return Ok(page);
        }
        // Newest first; a slot a later (older) record made moot is empty.
        let mut found: Vec<Option<(EventRecord, usize)>> = Vec::new();
        let mut held = 0usize;
        // A Codex command's updates each carry its whole output so far: without this, a few of
        // them fill the page (`store/superseded.rs`). Its prompts are read whatever the kinds: a
        // call id names a call within one prompt.
        let omit = filter.omit_superseded;
        let skip = |dir: &[u8], kind: &[u8]| {
            filter.surely_skips(dir, kind) && !(omit && crate::store::starts_prompt(dir, kind))
        };
        let mut superseded = omit.then(crate::store::Superseded::default);
        // A page of prompts, the queue or turn results reads the log's copies of those kinds
        // where they are good, segment by segment, newest first: read back from the end, a page
        // of a chat's last 16 prompts walked its whole log when it had fewer, and every open asks
        // for one (`turn_opener.rs`), 4 s for a 1 GB chat. The superseded fold below touches tool
        // calls only, so it changes nothing on such a page.
        let indexed = filter.reads_indexed_kinds();
        // A subagent's page passes the chat's other lines on a byte search, unparsed, as its
        // forward page does; a line that starts a prompt is still read for the superseded fold.
        let needle = filter.line_needle().map(|n| crate::store::Needle::new(&n));
        let may_match = |line: &[u8], dir: &[u8], kind: &[u8]| {
            needle.as_ref().is_none_or(|needle| needle.in_line(line))
                || (omit && crate::store::starts_prompt(dir, kind))
        };
        let back = |skip: &dyn Fn(&[u8], &[u8]) -> bool,
                    visit: &mut dyn FnMut(EventRecord) -> bool| {
            if indexed {
                self.store.scan_back_indexed(id, after, before, skip, visit)
            } else if needle.is_some() {
                self.store.scan_back_matching(id, after, before, skip, &may_match, visit)
            } else {
                self.store.scan_back(id, after, before, skip, visit)
            }
        };
        back(&skip, &mut |rec| {
            let matches = filter.matches(&rec);
            if matches {
                first_match = Some(rec.seq);
            }
            let mut rec = rec;
            if matches {
                self.display_logged(session.as_deref(), &mut rec);
            }
            // Its bytes, once its superseded content is out: whether it goes out whole.
            let mut sized = None;
            let moot = match superseded.as_mut() {
                Some(superseded)
                    if matches
                        || crate::store::starts_prompt(rec.dir.as_bytes(), rec.kind.as_bytes()) =>
                {
                    superseded.read(&mut rec, found.len(), |rec| {
                        let bytes = record_bytes(rec);
                        sized = Some(bytes);
                        over.is_none_or(|max| bytes <= max)
                    })
                }
                _ => None,
            };
            if !matches {
                return true;
            }
            let (mut rec, rec_bytes) = filter.shape(rec, sized, over);
            // A chunk of the stream the record after it goes on with joins it, within what the
            // page and one record may still hold (`chunk_join.rs`); it takes no slot of `limit`.
            if filter.join_chunks
                && moot.is_none()
                && let Some(Some((newer, newer_bytes))) = found.last_mut()
            {
                let page_room = max_bytes.map_or(usize::MAX, |max| max.saturating_sub(bytes));
                let room = page_room
                    .min(super::chunk_join::JOINED_TEXT_BYTES.saturating_sub(*newer_bytes));
                match super::chunk_join::join(rec, newer, room) {
                    Ok(grew) => {
                        *newer_bytes += grew;
                        bytes += grew;
                        return true;
                    }
                    Err(back) => rec = back,
                }
            }
            let moot_bytes = moot.and_then(|slot| found.get(slot)?.as_ref()).map_or(0, |(_, b)| *b);
            let kept = held + 1 - usize::from(moot.is_some());
            let size = bytes + rec_bytes - moot_bytes;
            // Full by count, or by size once it holds another record.
            if kept > limit || (kept > 1 && max_bytes.is_some_and(|max| size > max)) {
                page.has_more = true;
                return false;
            }
            if let Some(entry) = moot.and_then(|slot| found.get_mut(slot)) {
                *entry = None;
            }
            (held, bytes) = (kept, size);
            found.push(Some((rec, rec_bytes)));
            true
        })?;
        page.events = found.into_iter().rev().flatten().map(|(rec, _)| rec).collect();
        // Read back to the log's start with nothing left: the oldest match is the subagent's first.
        if proves
            && !page.has_more
            && let (Some(start), Some(first)) = (start, first_match)
        {
            self.page_replies.starts.put(id, &start.subagent, &start.kinds, start.stamp, first);
        }
        Ok(page)
    }

    /// For a page of one subagent's records: the key its start is kept under,
    /// the log's stamp, and the kept start under that stamp, if any.
    fn subagent_start(&self, id: &str, filter: &EventFilter) -> Option<SubagentStart> {
        let subagent = filter.subagent.clone()?;
        let stamp = self.store.log_stamp(id).ok()?;
        let kinds = serde_json::to_string(&filter.kinds).ok()?;
        let seq = self.page_replies.starts.get(id, &subagent, &kinds, stamp);
        Some(SubagentStart { subagent, kinds, stamp, seq })
    }
}

/// A subagent page's start, as `Hub::subagent_start` reads it.
struct SubagentStart {
    subagent: String,
    kinds: String,
    stamp: u64,
    /// The kept first seq; None when no read proved it yet under this stamp.
    seq: Option<u64>,
}

/// How much of a prompt's text an entry of the prompt index keeps: the rail's hover card title
/// clamps to three lines, so a pasted log never travels whole.
pub const PROMPT_INDEX_TEXT_CHARS: usize = 240;

/// How much of a turn's reply an entry of the prompt index keeps (`msg.reply`): the rail's hover
/// card shows a few blocks of the reply's start (webviews `replyPreview`), so the first agent
/// message travels cut, never whole (RFD 0199 §1).
pub const PROMPT_INDEX_REPLY_CHARS: usize = 600;

/// The most log bytes one prompt index page reads back for its prompts' replies. The prompts come
/// from the log's copies of them (`store/kind_index.rs`), but the replies are the agent's
/// `agent_message_chunk` records, which no copy holds: their read walks the log itself, so it is
/// bounded by bytes, never by the chat's length. A prompt past it carries no `reply`, and the rail
/// reads that turn's preview when its card opens (RFD 0199 §1, step 3b).
pub const PROMPT_INDEX_REPLY_SCAN_BYTES: usize = 4 << 20;

/// A prompt's record as the prompt index carries it: its id, whether it was a steer or went on
/// with a turn, the start of its text, and `others` when the person did not type it
/// (`prompt_provenance::persons_prompt_record`): the scroll rail ticks only the person's prompts.
/// Nothing else (images, pastes, `_meta`).
pub fn prompt_index_msg(msg: &Value) -> Value {
    let mut out = serde_json::Map::new();
    for key in ["promptId", "steer", "turnId", "continues"] {
        if let Some(value) = msg.get(key) {
            out.insert(key.to_owned(), value.clone());
        }
    }
    if let Some(text) = msg.get("text").and_then(Value::as_str) {
        let cut: String = text.chars().take(PROMPT_INDEX_TEXT_CHARS).collect();
        out.insert("text".to_owned(), Value::String(cut));
    }
    if !crate::prompt_provenance::persons_prompt_record(msg) {
        out.insert("others".to_owned(), Value::Bool(true));
    }
    Value::Object(out)
}

impl Hub {
    /// The newest `user_message` before seq `before` that `opens` takes, among the newest `read`
    /// of them: the prompt that opened the turn an attach page starts inside
    /// (`server/requests/turn_opener.rs`). It reads the log's copies of its prompts
    /// (`store/kind_index.rs`) back from the end and stops at the first one `opens` takes, so it
    /// costs one turn's records, not `read` turns': a page of the 16 newest prompts read 16
    /// turns of a long chat on every attach, the whole log of a short one, and the warm attach
    /// grew with the chat (`chat_size_sweep` `/attachUs/p50`, 1M→100M→1G 5541→8785→8654 us;
    /// goal infinite-chats, Leo, 2026-11-19: "we need to be able to have infinite chats,
    /// infinitely long chats").
    pub fn newest_prompt_where(
        &self,
        id: &str,
        before: u64,
        read: usize,
        opens: &dyn Fn(&EventRecord) -> bool,
    ) -> Result<Option<EventRecord>> {
        let session = self.session_get(id);
        let skip = |dir: &[u8], kind: &[u8]| dir != b"mux" || kind != b"user_message";
        let mut seen = 0usize;
        let mut found = None;
        self.store.scan_back_indexed(id, 0, before, &skip, &mut |mut rec| {
            if rec.seq >= before || rec.dir != "mux" || rec.kind != "user_message" {
                return true;
            }
            seen += 1;
            if opens(&rec) {
                self.display_logged(session.as_deref(), &mut rec);
                found = Some(rec);
                return false;
            }
            seen < read
        })?;
        Ok(found)
    }

    /// The newest prompts (`user_message`) of a session's log before `before`, oldest first, each
    /// cut to [`prompt_index_msg`], at most `limit` of them and about `max_bytes` of JSON (always
    /// one): the thread rail lays out a long chat's every turn from its first frame instead of
    /// growing as history pages in (Leo, 2026-10-31), and reads the older pages by `hasMore`, each
    /// from the first prompt it holds (direct.ts `readPromptIndex`). It reads the log's copies of
    /// its prompts (`store/kind_index.rs`) back from the end, and stops at the page: a scan of the
    /// whole log for its prompts took 10 s on a 566 MB chat and held the rail's pending ticks
    /// blank (Leo, 2026-11-03: "the hover previews ... aren't loading past the first bits"), and
    /// one reply of every prompt cost 113 ms on a 1 GB chat against 0.2 ms on a 1 MB one, a page
    /// of each from the whole log (goal infinite-chats, `chat_size_sweep`: Leo, 2026-11-19, "we
    /// need to be able to have infinite chats, infinitely long chats").
    pub fn prompt_index(
        &self,
        id: &str,
        before: Option<u64>,
        limit: usize,
        max_bytes: Option<usize>,
    ) -> Result<EventPage> {
        self.prompt_index_with_options(id, before, limit, max_bytes, true)
    }

    /// Like [`Self::prompt_index`], with `include_replies: false` skipping the raw-log reply scan
    /// so a long chat's full prompt rail skeleton loads from `kind_index` alone in one fast read.
    pub fn prompt_index_with_options(
        &self,
        id: &str,
        before: Option<u64>,
        limit: usize,
        max_bytes: Option<usize>,
        include_replies: bool,
    ) -> Result<EventPage> {
        let before = before.unwrap_or(u64::MAX);
        let limit = limit.max(1);
        let mut page = EventPage::default();
        let mut bytes = 0usize;
        let skip = |dir: &[u8], kind: &[u8]| dir != b"mux" || kind != b"user_message";
        self.store.scan_back_indexed(id, 0, before, &skip, &mut |mut rec| {
            if rec.seq >= before || rec.dir != "mux" || rec.kind != "user_message" {
                return true;
            }
            rec.msg = prompt_index_msg(&rec.msg);
            let rec_bytes = record_bytes(&rec);
            let found = page.events.len();
            if found == limit || (found > 0 && max_bytes.is_some_and(|max| bytes + rec_bytes > max))
            {
                page.has_more = true;
                return false;
            }
            bytes += rec_bytes;
            page.events.push(rec);
            true
        })?;
        page.events.reverse();
        if include_replies {
            self.attach_prompt_replies(id, before, &mut page.events)?;
            // A reply makes its prompt's entry longer: the page keeps its newest prompts within
            // `max_bytes` (always one), and the older ones go on the next page, read from the first
            // prompt this one holds.
            if let Some(max) = max_bytes {
                let mut total: usize = page.events.iter().map(record_bytes).sum();
                let mut cut = 0;
                while total > max && page.events.len().saturating_sub(cut) > 1 {
                    let Some(event) = page.events.get(cut) else { break };
                    total = total.saturating_sub(record_bytes(event));
                    cut += 1;
                }
                if cut > 0 {
                    page.events.drain(..cut);
                    page.has_more = true;
                }
            }
        }
        Ok(page)
    }

    /// Sets `msg.reply` on each prompt of `prompts` (oldest first, all before `before`): the start
    /// of the first agent message that follows it, before a tool call, another message or the
    /// next prompt ([`PROMPT_INDEX_REPLY_CHARS`]). One read of the log back from `before` to the
    /// oldest prompt, at most [`PROMPT_INDEX_REPLY_SCAN_BYTES`] of it, parsing only the prompts,
    /// the agent's own message chunks and its tool calls; the newest prompts are reached first.
    fn attach_prompt_replies(
        &self,
        id: &str,
        before: u64,
        prompts: &mut [EventRecord],
    ) -> Result<()> {
        let Some(oldest) = prompts.first().map(|rec| rec.seq) else { return Ok(()) };
        let wanted = |dir: &[u8], kind: &[u8]| match dir {
            b"mux" => kind == b"user_message",
            b"in" => kind == b"agent_message_chunk" || kind == b"tool_call",
            _ => false,
        };
        let read = std::cell::Cell::new(0usize);
        let spent = || read.get() > PROMPT_INDEX_REPLY_SCAN_BYTES;
        // Every line passes `skip`, so `may_match` sees its bytes: past the budget a line is let
        // through to `visit`, which ends the read.
        let may = |line: &[u8], dir: &[u8], kind: &[u8]| {
            read.set(read.get() + line.len() + 1);
            spent() || wanted(dir, kind)
        };
        let mut replies = std::collections::HashMap::<u64, String>::new();
        // The message being read back: its id and the chunks seen so far, newest first, trimmed to
        // those that can still hold its first `PROMPT_INDEX_REPLY_CHARS` characters.
        let mut open: Option<String> = None;
        let mut chunks = std::collections::VecDeque::<String>::new();
        let mut held = 0usize;
        self.store.scan_back_matching(
            id,
            oldest.saturating_sub(1),
            before,
            &|_, _| false,
            &may,
            &mut |rec| {
                if spent() {
                    return false;
                }
                if !wanted(rec.dir.as_bytes(), rec.kind.as_bytes()) {
                    return true;
                }
                if rec.kind == "user_message" {
                    if !chunks.is_empty() {
                        let text: String = chunks.iter().rev().map(String::as_str).collect();
                        let cut: String =
                            text.trim_start().chars().take(PROMPT_INDEX_REPLY_CHARS).collect();
                        if !cut.trim().is_empty() {
                            replies.insert(rec.seq, cut);
                        }
                    }
                    chunks.clear();
                    held = 0;
                    open = None;
                    return true;
                }
                let Some(params) = rec.msg.get("params") else { return true };
                if crate::subagents::is_subagents(params) {
                    return true;
                }
                if rec.kind == "tool_call" {
                    // A tool call ends the message before it: the next chunk back starts another.
                    open = None;
                    return true;
                }
                let Some(text) = params.pointer("/update/content/text").and_then(Value::as_str)
                else {
                    return true;
                };
                let message =
                    params.pointer("/update/messageId").and_then(Value::as_str).unwrap_or("");
                if open.as_deref() != Some(message) {
                    // An earlier message: the turn's first reply is the earliest one.
                    chunks.clear();
                    held = 0;
                    open = Some(message.to_owned());
                }
                held += text.chars().count();
                chunks.push_back(text.to_owned());
                while chunks.len() > 1
                    && held - chunks.front().map_or(0, |c| c.chars().count())
                        >= PROMPT_INDEX_REPLY_CHARS
                {
                    held -= chunks.pop_front().map_or(0, |c| c.chars().count());
                }
                true
            },
        )?;
        for rec in prompts.iter_mut() {
            if let (Some(reply), Some(msg)) = (replies.remove(&rec.seq), rec.msg.as_object_mut()) {
                msg.insert("reply".to_owned(), Value::String(reply));
            }
        }
        Ok(())
    }
}

#[path = "turn_window.rs"]
mod turn_window;

#[path = "subagent_starts.rs"]
pub(crate) mod subagent_starts;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "paging_tests.rs"]
mod paging_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "paging_transcript_kind_tests.rs"]
mod transcript_kind_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "paging_forward_skip_tests.rs"]
mod forward_skip_tests;
