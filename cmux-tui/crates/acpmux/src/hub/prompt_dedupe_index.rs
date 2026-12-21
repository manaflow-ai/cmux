// The prompt/inbox dedupe index is session-owned and loaded lazily. Keeping this below the
// existing prompt rail index leaves that public API unchanged while giving resend paths a bounded
// in-memory join over the records they need.

use super::*;
use std::collections::VecDeque;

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

// Only these records are consumed by the prompt ledger through a turn-wide join. Shared
// user_message, queued, and turn_started rows remain reachable through their prompt or digest
// keys without making every steer in a shared turn part of a resend lookup.
const TURN_JOIN_KINDS: &[&str] =
    &["turn_stop_requested", "turn_result", "queue_declined", "queue_removed", "dequeued"];

#[derive(Clone)]
struct IndexedRecord {
    seq: u64,
    kind: String,
    msg: Value,
}

impl IndexedRecord {
    fn event(&self) -> EventRecord {
        EventRecord {
            seq: self.seq,
            at: 0,
            dir: "mux".to_owned(),
            kind: self.kind.clone(),
            msg: self.msg.clone(),
            host_seq: None,
        }
    }
}

#[derive(Default)]
pub(super) struct PromptDedupeIndex {
    records: HashMap<u64, IndexedRecord>,
    by_prompt: HashMap<String, Vec<u64>>,
    by_name: HashMap<String, Vec<u64>>,
    by_notice: HashMap<String, Vec<u64>>,
    by_turn: HashMap<String, Vec<u64>>,
}

impl PromptDedupeIndex {
    fn load(store: &dyn Store, session_id: &str) -> anyhow::Result<Self> {
        let mut index = Self::default();
        store.scan_kinds(session_id, DEDUPE_KINDS, &mut |record| {
            index.observe(&record);
            true
        })?;
        Ok(index)
    }

    fn observe(&mut self, record: &EventRecord) {
        if !DEDUPE_KINDS.contains(&record.kind.as_str()) {
            return;
        }
        let seq = record.seq;
        if let Some(previous) = self.records.remove(&seq) {
            self.remove_keys(&previous);
        }
        let indexed =
            IndexedRecord { seq, kind: record.kind.clone(), msg: compact_message(record) };
        self.records.insert(seq, indexed);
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
        if TURN_JOIN_KINDS.contains(&record.kind.as_str())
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
        if TURN_JOIN_KINDS.contains(&record.kind.as_str())
            && let Some(id) = record.msg.get("turnId").and_then(Value::as_str)
        {
            remove_seq(&mut self.by_turn, id, record.seq);
        }
    }

    fn records_for(&self, prompt_id: &str, kinds: &[&str]) -> Vec<EventRecord> {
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
            while let Some(id) = turns.pop_front() {
                for seq in self.by_turn.get(&id).into_iter().flatten() {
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
            .filter_map(|seq| self.records.get(&seq).cloned())
            .filter(|record| kinds.contains(&record.kind.as_str()))
            .map(|record| record.event())
            .collect();
        records.sort_unstable_by_key(|record| record.seq);
        records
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
            if record.kind == "queued"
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

    fn turn_result_seq(&self, turn_id: &str) -> Option<u64> {
        self.by_turn.get(turn_id).and_then(|seqs| {
            seqs.iter()
                .rev()
                .find(|seq| {
                    self.records.get(seq).is_some_and(|record| record.kind == "turn_result")
                })
                .copied()
        })
    }

    fn replace_after(&mut self, after: u64, records: &[EventRecord]) {
        let replaced: Vec<u64> = self.records.keys().copied().filter(|seq| *seq > after).collect();
        for seq in replaced {
            if let Some(record) = self.records.remove(&seq) {
                self.remove_keys(&record);
            }
        }
        for record in records {
            self.observe(record);
        }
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
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut index = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        if index.is_none() {
            match PromptDedupeIndex::load(self.store.as_ref(), &session.id) {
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
        if let Some(index) = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
        {
            index.replace_after(after, records);
        }
    }

    pub(super) fn prompt_dedupe_stored_turn_result(
        &self,
        session: &Session,
        turn_id: &str,
    ) -> Option<Option<Value>> {
        self.load_prompt_dedupe_index(session);
        let mut guard = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        let index = guard.as_mut()?;
        let result = index
            .turn_result_seq(turn_id)
            .and_then(|seq| index.records.get(&seq).map(|record| record.msg.clone()));
        Some(result)
    }

    pub(super) fn prompt_dedupe_records(
        &self,
        session: &Session,
        prompt_id: &str,
        kinds: &[&str],
        include_unstored: bool,
    ) -> Option<Vec<EventRecord>> {
        self.load_prompt_dedupe_index(session);
        let mut guard = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        let index = guard.as_mut()?;
        let mut records = index.records_for(prompt_id, kinds);
        if include_unstored {
            records.extend(self.kept_unstored(session, kinds));
        }
        records.sort_unstable_by_key(|record| record.seq);
        records.dedup_by_key(|record| record.seq);
        Some(records)
    }
}
