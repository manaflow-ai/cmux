// The prompt/inbox dedupe index is session-owned and loaded lazily.
//
// Historical records at or below `window_floor_seq` are screened through compact 64-bit Blake3
// fingerprints loaded via `Store::scan_kinds_keyed` (without parsing full `serde_json::Value`
// event payloads or retaining per-record heap allocations). Brand-new prompts prove absence in
// O(1) with zero disk I/O; live post-load records sit in a strictly bounded recent window (both
// record count and byte budget) and evict oldest-first into the fingerprint sets. Any resend
// touching historical records transparently falls back to `Store::scan_kinds_keyed` for exact
// parity.

use super::*;
use rustc_hash::FxHashSet;
use std::collections::{BTreeMap, VecDeque};

const DEDUPE_KINDS: &[&str] = &[
    "turn_stop_requested",
    "queued",
    "user_message",
    "turn_started",
    "turn_result",
    "prompt_refused",
    "steer_withdrawn",
    "queue_declined",
    "queue_removed",
    "dequeued",
    "inbox",
    "inbox_noticed",
    "inbox_returned",
    "inbox_answered",
    "inbox_removed",
];

/// Maximum recent dedupe records retained in memory per session.
pub(super) const MAX_RECENT_RECORDS: usize = 2_048;

/// Maximum estimated heap bytes of recent dedupe records retained per session.
pub(super) const MAX_RECENT_BYTES: usize = 2 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DedupeKind {
    TurnStopRequested,
    Queued,
    UserMessage,
    TurnStarted,
    TurnResult,
    PromptRefused,
    SteerWithdrawn,
    QueueDeclined,
    QueueRemoved,
    Dequeued,
    Inbox,
    InboxNoticed,
    InboxReturned,
    InboxAnswered,
    InboxRemoved,
}

impl DedupeKind {
    fn from_str(kind: &str) -> Option<Self> {
        match kind {
            "turn_stop_requested" => Some(Self::TurnStopRequested),
            "queued" => Some(Self::Queued),
            "user_message" => Some(Self::UserMessage),
            "turn_started" => Some(Self::TurnStarted),
            "turn_result" => Some(Self::TurnResult),
            "prompt_refused" => Some(Self::PromptRefused),
            "steer_withdrawn" => Some(Self::SteerWithdrawn),
            "queue_declined" => Some(Self::QueueDeclined),
            "queue_removed" => Some(Self::QueueRemoved),
            "dequeued" => Some(Self::Dequeued),
            "inbox" => Some(Self::Inbox),
            "inbox_noticed" => Some(Self::InboxNoticed),
            "inbox_returned" => Some(Self::InboxReturned),
            "inbox_answered" => Some(Self::InboxAnswered),
            "inbox_removed" => Some(Self::InboxRemoved),
            _ => None,
        }
    }

    const fn as_str(self) -> &'static str {
        match self {
            Self::TurnStopRequested => "turn_stop_requested",
            Self::Queued => "queued",
            Self::UserMessage => "user_message",
            Self::TurnStarted => "turn_started",
            Self::TurnResult => "turn_result",
            Self::PromptRefused => "prompt_refused",
            Self::SteerWithdrawn => "steer_withdrawn",
            Self::QueueDeclined => "queue_declined",
            Self::QueueRemoved => "queue_removed",
            Self::Dequeued => "dequeued",
            Self::Inbox => "inbox",
            Self::InboxNoticed => "inbox_noticed",
            Self::InboxReturned => "inbox_returned",
            Self::InboxAnswered => "inbox_answered",
            Self::InboxRemoved => "inbox_removed",
        }
    }

    // Only these records are consumed by the prompt ledger through a turn-wide join. Shared
    // user_message, queued, and turn_started rows remain reachable through their prompt or digest
    // keys without making every steer in a shared turn part of a resend lookup.
    const fn is_turn_join(self) -> bool {
        matches!(
            self,
            Self::TurnStopRequested
                | Self::TurnResult
                | Self::QueueDeclined
                | Self::QueueRemoved
                | Self::Dequeued
        )
    }
}

/// 64-bit Blake3 fingerprint for compact historical presence screening.
/// False negatives are impossible; any ~2^-64 collision only triggers the exact
/// `Store::scan_kinds_keyed` disk fallback.
fn id_fingerprint(id: &str) -> u64 {
    let hash = blake3::hash(id.as_bytes());
    let mut bytes = [0u8; 8];
    bytes.copy_from_slice(&hash.as_bytes()[..8]);
    u64::from_le_bytes(bytes)
}

fn estimated_value_bytes(value: &Value) -> usize {
    match value {
        Value::Null | Value::Bool(_) | Value::Number(_) => std::mem::size_of::<Value>(),
        Value::String(s) => std::mem::size_of::<Value>().saturating_add(s.capacity()),
        Value::Array(items) => std::mem::size_of::<Value>()
            .saturating_add(items.capacity().saturating_mul(std::mem::size_of::<Value>()))
            .saturating_add(items.iter().map(estimated_value_bytes).sum::<usize>()),
        Value::Object(map) => std::mem::size_of::<Value>().saturating_add(
            map.iter()
                .map(|(k, v)| {
                    48usize.saturating_add(k.capacity()).saturating_add(estimated_value_bytes(v))
                })
                .sum::<usize>(),
        ),
    }
}

#[derive(Clone)]
struct IndexedRecord {
    seq: u64,
    kind: DedupeKind,
    msg: Value,
    estimated_bytes: usize,
}

impl IndexedRecord {
    fn new(seq: u64, kind: DedupeKind, msg: Value) -> Self {
        let estimated_bytes =
            std::mem::size_of::<Self>().saturating_add(estimated_value_bytes(&msg));
        Self { seq, kind, msg, estimated_bytes }
    }

    fn event(&self) -> EventRecord {
        EventRecord {
            seq: self.seq,
            at: 0,
            dir: "mux".to_owned(),
            kind: self.kind.as_str().to_owned(),
            msg: self.msg.clone(),
            host_seq: None,
        }
    }
}

pub(super) struct PromptDedupeIndex {
    /// Highest `seq` covered by `older_*` (inclusive). Records at or below this floor are
    /// screened via `older_*`; records strictly above it live in the bounded `records` window.
    window_floor_seq: u64,
    /// Conservative fallback flag if any historical head was unreadable or had an unknown list.
    has_unread: bool,
    /// Fingerprints of prompt/name ids from records at or below `window_floor_seq`.
    older_prompts: FxHashSet<u64>,
    /// Fingerprints of `turnId` from `is_turn_join()` records at or below `window_floor_seq`.
    older_turns: FxHashSet<u64>,
    /// Fingerprints of `noticePromptId` from records at or below `window_floor_seq`.
    older_notices: FxHashSet<u64>,

    /// Bounded recent window (`seq > window_floor_seq`), ordered by `seq` for O(log N) eviction.
    records: BTreeMap<u64, IndexedRecord>,
    recent_bytes: usize,
    max_recent_records: usize,
    max_recent_bytes: usize,
    by_prompt: HashMap<String, Vec<u64>>,
    by_name: HashMap<String, Vec<u64>>,
    by_notice: HashMap<String, Vec<u64>>,
    by_turn: HashMap<String, Vec<u64>>,
}

impl Default for PromptDedupeIndex {
    fn default() -> Self {
        Self::with_limits(MAX_RECENT_RECORDS, MAX_RECENT_BYTES)
    }
}

impl PromptDedupeIndex {
    fn with_limits(max_recent_records: usize, max_recent_bytes: usize) -> Self {
        Self {
            window_floor_seq: 0,
            has_unread: false,
            older_prompts: FxHashSet::default(),
            older_turns: FxHashSet::default(),
            older_notices: FxHashSet::default(),
            records: BTreeMap::new(),
            recent_bytes: 0,
            max_recent_records,
            max_recent_bytes,
            by_prompt: HashMap::new(),
            by_name: HashMap::new(),
            by_notice: HashMap::new(),
            by_turn: HashMap::new(),
        }
    }

    fn load(store: &dyn Store, session_id: &str, session_seq: u64) -> anyhow::Result<Self> {
        let mut index = Self { window_floor_seq: session_seq, ..Self::default() };
        // Scan only compact kind heads (`keep` always returns `false`), so historical records
        // never parse into full `EventRecord` / `serde_json::Value` trees during load.
        let mut keep = |head: &crate::store::KindHead<'_>| -> bool {
            index.observe_head(head);
            false
        };
        let mut visit = |_record: EventRecord| -> bool { true };
        store.scan_kinds_keyed(session_id, DEDUPE_KINDS, &mut keep, &mut visit)?;
        index.older_prompts.shrink_to_fit();
        index.older_turns.shrink_to_fit();
        index.older_notices.shrink_to_fit();
        Ok(index)
    }

    fn observe_head(&mut self, head: &crate::store::KindHead<'_>) {
        if head.unread {
            self.has_unread = true;
        }
        match head.seq {
            Some(seq) => self.window_floor_seq = self.window_floor_seq.max(seq),
            None => self.has_unread = true,
        }
        let Some(kind) = DedupeKind::from_str(head.kind) else {
            self.has_unread = true;
            return;
        };
        if let Some(id) = head.prompt_id {
            self.older_prompts.insert(id_fingerprint(id));
        }
        if let Some(id) = head.digest_prompt_id {
            self.older_prompts.insert(id_fingerprint(id));
        }
        if head.names(|id| {
            self.older_prompts.insert(id_fingerprint(id));
            false
        }) {
            self.has_unread = true;
        }
        if let Some(id) = head.notice_prompt_id {
            self.older_notices.insert(id_fingerprint(id));
        }
        if kind.is_turn_join()
            && let Some(id) = head.turn_id
        {
            self.older_turns.insert(id_fingerprint(id));
        }
    }

    fn record_older_from_msg(&mut self, kind: DedupeKind, msg: &Value) {
        for key in ["promptId", "digestPromptId"] {
            if let Some(id) = msg.get(key).and_then(Value::as_str) {
                self.older_prompts.insert(id_fingerprint(id));
            }
        }
        if let Some(ids) = msg.get("promptIds").and_then(Value::as_array) {
            for id in ids.iter().filter_map(Value::as_str) {
                self.older_prompts.insert(id_fingerprint(id));
            }
        }
        for id in super::digest::inbox_digest::took(msg) {
            self.older_prompts.insert(id_fingerprint(&id));
        }
        if let Some(parts) = msg.pointer("/_meta/provenance/parts").and_then(Value::as_array) {
            for id in parts.iter().filter_map(|p| p.get("promptId").and_then(Value::as_str)) {
                self.older_prompts.insert(id_fingerprint(id));
            }
        }
        if let Some(id) = msg.get("noticePromptId").and_then(Value::as_str) {
            self.older_notices.insert(id_fingerprint(id));
        }
        if kind.is_turn_join()
            && let Some(id) = msg.get("turnId").and_then(Value::as_str)
        {
            self.older_turns.insert(id_fingerprint(id));
        }
    }

    fn observe(&mut self, record: &EventRecord) {
        let Some(kind) = DedupeKind::from_str(&record.kind) else {
            return;
        };
        if ["promptId", "turnId", "joinedTurnId", "digestPromptId", "noticePromptId"]
            .iter()
            .any(|k| record.msg.get(*k).is_some_and(|v| !v.is_string() && !v.is_null()))
        {
            self.has_unread = true;
        }
        let seq = record.seq;
        if seq <= self.window_floor_seq {
            self.record_older_from_msg(kind, &record.msg);
            return;
        }
        if let Some(previous) = self.records.remove(&seq) {
            self.recent_bytes = self.recent_bytes.saturating_sub(previous.estimated_bytes);
            self.remove_keys(&previous);
        }
        let indexed = IndexedRecord::new(seq, kind, compact_message(record));
        self.recent_bytes = self.recent_bytes.saturating_add(indexed.estimated_bytes);
        self.index_keys(&indexed);
        self.records.insert(seq, indexed);
        self.evict_if_needed();
    }

    fn index_keys(&mut self, record: &IndexedRecord) {
        let seq = record.seq;
        for key in ["promptId", "digestPromptId"] {
            if let Some(id) = record.msg.get(key).and_then(Value::as_str) {
                self.by_prompt.entry(id.to_owned()).or_default().push(seq);
            }
        }
        if let Some(ids) = record.msg.get("promptIds").and_then(Value::as_array) {
            for id in ids.iter().filter_map(Value::as_str) {
                self.by_name.entry(id.to_owned()).or_default().push(seq);
            }
        }
        if let Some(id) = record.msg.get("noticePromptId").and_then(Value::as_str) {
            self.by_notice.entry(id.to_owned()).or_default().push(seq);
        }
        for id in super::digest::inbox_digest::took(&record.msg) {
            self.by_name.entry(id).or_default().push(seq);
        }
        if record.kind.is_turn_join()
            && let Some(id) = record.msg.get("turnId").and_then(Value::as_str)
        {
            self.by_turn.entry(id.to_owned()).or_default().push(seq);
        }
    }

    fn remove_keys(&mut self, record: &IndexedRecord) {
        for key in ["promptId", "digestPromptId"] {
            if let Some(id) = record.msg.get(key).and_then(Value::as_str) {
                remove_seq(&mut self.by_prompt, id, record.seq);
            }
        }
        if let Some(ids) = record.msg.get("promptIds").and_then(Value::as_array) {
            for id in ids.iter().filter_map(Value::as_str) {
                remove_seq(&mut self.by_name, id, record.seq);
            }
        }
        if let Some(id) = record.msg.get("noticePromptId").and_then(Value::as_str) {
            remove_seq(&mut self.by_notice, id, record.seq);
        }
        for id in super::digest::inbox_digest::took(&record.msg) {
            remove_seq(&mut self.by_name, &id, record.seq);
        }
        if record.kind.is_turn_join()
            && let Some(id) = record.msg.get("turnId").and_then(Value::as_str)
        {
            remove_seq(&mut self.by_turn, id, record.seq);
        }
    }

    fn evict_if_needed(&mut self) {
        while self.records.len() > self.max_recent_records
            || self.recent_bytes > self.max_recent_bytes
        {
            let Some((seq, record)) = self.records.pop_first() else {
                break;
            };
            self.recent_bytes = self.recent_bytes.saturating_sub(record.estimated_bytes);
            self.remove_keys(&record);
            self.record_older_from_msg(record.kind, &record.msg);
            self.window_floor_seq = self.window_floor_seq.max(seq);
        }
    }

    /// Returns `Some(records)` when the recent window is guaranteed to hold every record
    /// participating in `prompt_id`. Returns `None` if historical records at or below
    /// `window_floor_seq` (or an unreadable head) may participate so the caller runs its
    /// exact `Store::scan_kinds_keyed` fallback.
    fn may_fallback_to_disk(&self, prompt_id: &str) -> bool {
        if self.has_unread || self.older_prompts.contains(&id_fingerprint(prompt_id)) {
            return true;
        }
        if !self.by_prompt.contains_key(prompt_id) && !self.by_name.contains_key(prompt_id) {
            return false;
        }
        self.records_for(prompt_id, DEDUPE_KINDS).is_none()
    }

    fn records_for(&self, prompt_id: &str, kinds: &[&str]) -> Option<Vec<EventRecord>> {
        if self.has_unread || self.older_prompts.contains(&id_fingerprint(prompt_id)) {
            return None;
        }
        if !self.by_prompt.contains_key(prompt_id) && !self.by_name.contains_key(prompt_id) {
            return Some(Vec::new());
        }
        let mut prompts = VecDeque::from([prompt_id.to_owned()]);
        let mut turns = VecDeque::new();
        let mut notices = VecDeque::new();
        let mut seen_prompts = HashSet::new();
        let mut seen_turns = HashSet::new();
        let mut seen_notices = HashSet::new();
        let mut selected = HashSet::new();
        let mut inspect = VecDeque::new();

        while let Some(id) = prompts.pop_front() {
            if !seen_prompts.insert(id.clone()) {
                continue;
            }
            if self.older_prompts.contains(&id_fingerprint(&id)) {
                return None;
            }
            for seq in self.by_prompt.get(&id).into_iter().flatten() {
                add_record(&mut selected, &mut inspect, *seq);
            }
            for seq in self.by_name.get(&id).into_iter().flatten() {
                add_record(&mut selected, &mut inspect, *seq);
            }
            self.expand_records(
                &mut inspect,
                &mut turns,
                &mut prompts,
                &mut notices,
                &mut seen_turns,
            );
            while let Some(turn_id) = turns.pop_front() {
                if self.older_turns.contains(&id_fingerprint(&turn_id)) {
                    return None;
                }
                for seq in self.by_turn.get(&turn_id).into_iter().flatten() {
                    add_record(&mut selected, &mut inspect, *seq);
                }
                self.expand_records(
                    &mut inspect,
                    &mut turns,
                    &mut prompts,
                    &mut notices,
                    &mut seen_turns,
                );
            }
            while let Some(notice_id) = notices.pop_front() {
                if !seen_notices.insert(notice_id.clone()) {
                    continue;
                }
                if self.older_notices.contains(&id_fingerprint(&notice_id)) {
                    return None;
                }
                for seq in self.by_notice.get(&notice_id).into_iter().flatten() {
                    add_record(&mut selected, &mut inspect, *seq);
                }
                self.expand_records(
                    &mut inspect,
                    &mut turns,
                    &mut prompts,
                    &mut notices,
                    &mut seen_turns,
                );
            }
        }
        let mut records: Vec<EventRecord> = selected
            .into_iter()
            .filter_map(|seq| self.records.get(&seq))
            .filter(|record| kinds.contains(&record.kind.as_str()))
            .map(IndexedRecord::event)
            .collect();
        records.sort_unstable_by_key(|record| record.seq);
        Some(records)
    }

    fn expand_records(
        &self,
        inspect: &mut VecDeque<u64>,
        turns: &mut VecDeque<String>,
        prompts: &mut VecDeque<String>,
        notices: &mut VecDeque<String>,
        seen_turns: &mut HashSet<String>,
    ) {
        while let Some(seq) = inspect.pop_front() {
            let Some(record) = self.records.get(&seq) else { continue };
            for key in ["turnId", "joinedTurnId"] {
                if let Some(id) = record.msg.get(key).and_then(Value::as_str)
                    && seen_turns.insert(id.to_owned())
                {
                    turns.push_back(id.to_owned());
                }
            }
            if let Some(id) = record.msg.get("digestPromptId").and_then(Value::as_str) {
                prompts.push_back(id.to_owned());
            }
            // A legacy digest receipt can name the carried prompt only through `took`.
            // Follow the digest queue's own prompt id so its later turn rows remain reachable
            // even when the matching `dequeued` row was lost during a journal failure.
            if record.kind == DedupeKind::Queued
                && !super::digest::inbox_digest::took(&record.msg).is_empty()
                && let Some(id) = record.msg.get("promptId").and_then(Value::as_str)
            {
                prompts.push_back(id.to_owned());
            }
            if let Some(id) = record.msg.get("noticePromptId").and_then(Value::as_str) {
                notices.push_back(id.to_owned());
            }
        }
    }

    fn stored_turn_result(&self, turn_id: &str) -> Option<Option<Value>> {
        if self.has_unread || self.older_turns.contains(&id_fingerprint(turn_id)) {
            return None;
        }
        let result = self
            .turn_result_seq(turn_id)
            .and_then(|seq| self.records.get(&seq).map(|record| record.msg.clone()));
        Some(result)
    }

    fn turn_result_seq(&self, turn_id: &str) -> Option<u64> {
        self.by_turn.get(turn_id).and_then(|seqs| {
            seqs.iter()
                .rev()
                .find(|seq| {
                    self.records
                        .get(seq)
                        .is_some_and(|record| record.kind == DedupeKind::TurnResult)
                })
                .copied()
        })
    }

    fn replace_after(&mut self, after: u64, records: &[EventRecord]) {
        let removed = self.records.split_off(&after.saturating_add(1));
        for record in removed.values() {
            self.recent_bytes = self.recent_bytes.saturating_sub(record.estimated_bytes);
            self.remove_keys(record);
        }
        for record in records {
            self.observe(record);
        }
    }

    #[cfg(test)]
    fn estimated_heap_bytes(&self) -> usize {
        let older_bytes = (self.older_prompts.capacity()
            + self.older_turns.capacity()
            + self.older_notices.capacity())
        .saturating_mul(std::mem::size_of::<u64>() + 1);
        let map_bytes = |m: &HashMap<String, Vec<u64>>| -> usize {
            m.capacity().saturating_mul(std::mem::size_of::<(String, Vec<u64>)>() + 1)
                + m.iter()
                    .map(|(k, v)| {
                        k.capacity().saturating_add(v.capacity() * std::mem::size_of::<u64>())
                    })
                    .sum::<usize>()
        };
        older_bytes
            .saturating_add(self.recent_bytes)
            .saturating_add(map_bytes(&self.by_prompt))
            .saturating_add(map_bytes(&self.by_name))
            .saturating_add(map_bytes(&self.by_notice))
            .saturating_add(map_bytes(&self.by_turn))
    }
}

fn add_record(selected: &mut HashSet<u64>, inspect: &mut VecDeque<u64>, seq: u64) {
    if selected.insert(seq) {
        inspect.push_back(seq);
    }
}

fn remove_seq(index: &mut HashMap<String, Vec<u64>>, key: &str, seq: u64) {
    if let Some(seqs) = index.get_mut(key) {
        seqs.retain(|candidate| *candidate != seq);
        if seqs.is_empty() {
            index.remove(key);
        }
    }
}

fn compact_message(record: &EventRecord) -> Value {
    if record.kind == "prompt_refused"
        || (record.kind == "turn_result"
            && record.msg.get("status").and_then(Value::as_str) == Some("failed"))
    {
        return record.msg.clone();
    }
    let keys = match record.kind.as_str() {
        "turn_result" => &[
            "promptId",
            "turnId",
            "status",
            "stopReason",
            super::open_delivery::RERUN_ON_RESEND,
            "code",
            "error",
            "errorText",
            "data",
            "errorKind",
            "recovery",
        ][..],
        "inbox" => &["promptId", "surgeHeld", "threadId"][..],
        "inbox_answered" => &["promptIds", "noticePromptId", "answer", "error"][..],
        "inbox_noticed" | "inbox_returned" => &["promptIds", "noticePromptId"][..],
        "queue_declined" | "queue_removed" => &["promptId", "turnId", "reason"][..],
        "turn_stop_requested" | "steer_withdrawn" => &["promptId", "turnId"][..],
        "dequeued" => &["promptId", "turnId", "joinedTurnId", "digestPromptId"][..],
        "queued" | "user_message" | "turn_started" => {
            &["promptId", "turnId", "requeued", "steer"][..]
        }
        "prompt_refused" => &[
            "promptId",
            "turnId",
            "status",
            "code",
            "error",
            "errorText",
            "data",
            "errorKind",
            "recovery",
        ][..],
        "inbox_removed" => &["promptId"][..],
        _ => &[][..],
    };
    let mut msg = serde_json::Map::new();
    // Keep the delivery requirement without retaining any hidden payload.
    if record.kind == "user_message" && record.msg.get("hiddenContext").is_some() {
        msg.insert("hiddenContext".to_owned(), Value::Bool(true));
    }
    for key in keys {
        if let Some(value) = record.msg.get(*key) {
            msg.insert((*key).to_owned(), value.clone());
        }
    }
    let took = super::digest::inbox_digest::took(&record.msg);
    if !took.is_empty() {
        msg.insert(
            "took".to_owned(),
            Value::Array(took.into_iter().map(|id| json!({"promptId": id})).collect()),
        );
        msg.insert(
            "_meta".to_owned(),
            json!({"provenance": {"kind": super::digest::inbox_digest::KIND}}),
        );
    }
    Value::Object(msg)
}

impl Hub {
    pub(super) fn load_prompt_dedupe_index(&self, session: &Session) {
        if session.prompt_index.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
            return;
        }
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut index = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        if index.is_none() {
            let session_seq = session.seq.load(Ordering::SeqCst);
            match PromptDedupeIndex::load(self.store.as_ref(), &session.id, session_seq) {
                Ok(loaded) => *index = Some(loaded),
                Err(error) => {
                    tracing::warn!(session = %session.id, %error, "cannot load prompt dedupe index")
                }
            }
        }
    }

    pub(super) fn observe_prompt_dedupe(&self, session: &Session, record: &EventRecord) {
        if let Some(index) = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
        {
            index.observe(record);
        }
    }

    pub(super) fn sync_prompt_dedupe_after_restore(
        &self,
        session: &Session,
        after: u64,
        records: &[EventRecord],
    ) {
        let mut guard = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        let Some(index) = guard.as_mut() else {
            return;
        };
        if after < index.window_floor_seq {
            *guard = None;
            return;
        }
        index.replace_after(after, records);
    }

    pub(super) fn prompt_dedupe_stored_turn_result(
        &self,
        session: &Session,
        turn_id: &str,
    ) -> Option<Option<Value>> {
        self.load_prompt_dedupe_index(session);
        let guard = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        let index = guard.as_ref()?;
        index.stored_turn_result(turn_id)
    }

    /// Whether durable resend dedupe for `prompt_id` may touch disk (either because the
    /// session's dedupe index is not loaded yet or because `prompt_id` may join historical
    /// records below the recent in-memory window).
    pub(super) fn prompt_dedupe_may_scan_disk(&self, session: &Session, prompt_id: &str) -> bool {
        let guard = match session.prompt_index.try_lock() {
            Ok(guard) => guard,
            Err(std::sync::TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(std::sync::TryLockError::WouldBlock) => return true,
        };
        let Some(index) = guard.as_ref() else {
            return true;
        };
        index.may_fallback_to_disk(prompt_id)
    }

    pub(super) fn prompt_dedupe_records(
        &self,
        session: &Session,
        prompt_id: &str,
        kinds: &[&str],
        include_unstored: bool,
    ) -> Option<Vec<EventRecord>> {
        self.load_prompt_dedupe_index(session);
        let guard = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        let index = guard.as_ref()?;
        let mut records = index.records_for(prompt_id, kinds)?;
        drop(guard);
        if include_unstored {
            records.extend(self.kept_unstored(session, kinds));
        }
        records.sort_unstable_by_key(|record| record.seq);
        records.dedup_by_key(|record| record.seq);
        Some(records)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "prompt_dedupe_index_tests.rs"]
mod tests;
