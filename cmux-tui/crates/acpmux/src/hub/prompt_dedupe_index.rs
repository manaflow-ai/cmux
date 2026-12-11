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
    "queue_declined",
    "queue_removed",
    "dequeued",
    "inbox",
    "inbox_noticed",
    "inbox_answered",
    "inbox_removed",
];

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
        if self.records.contains_key(&seq) {
            return;
        }
        self.records.insert(
            seq,
            IndexedRecord { seq, kind: record.kind.clone(), msg: compact_message(record) },
        );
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
        for id in super::digest::inbox_digest::took(&record.msg) {
            self.by_name.entry(id).or_default().push(seq);
        }
        for key in ["turnId", "joinedTurnId"] {
            if let Some(id) = record.msg.get(key).and_then(Value::as_str) {
                self.by_turn.entry(id.to_owned()).or_default().push(seq);
            }
        }
    }

    fn records_for(&self, prompt_id: &str, kinds: &[&str]) -> Vec<EventRecord> {
        let mut prompts = VecDeque::from([prompt_id.to_owned()]);
        let mut turns = VecDeque::new();
        let mut seen_prompts = HashSet::new();
        let mut seen_turns = HashSet::new();
        let mut selected = HashSet::new();
        let mut direct = HashSet::new();

        while let Some(id) = prompts.pop_front() {
            if !seen_prompts.insert(id.clone()) {
                continue;
            }
            for seq in self.by_prompt.get(&id).into_iter().flatten() {
                self.seed_direct(
                    *seq,
                    &mut selected,
                    &mut direct,
                    &mut turns,
                    &mut prompts,
                    &mut seen_turns,
                );
            }
            for seq in self.by_name.get(&id).into_iter().flatten() {
                self.seed_direct(
                    *seq,
                    &mut selected,
                    &mut direct,
                    &mut turns,
                    &mut prompts,
                    &mut seen_turns,
                );
            }
            // A turn is part of the prompt's history, but records reached through that turn do
            // not expose other prompts' digest keys. This avoids a shared turn becoming a
            // transitive graph walk across unrelated prompt histories.
            while let Some(turn_id) = turns.pop_front() {
                for seq in self.by_turn.get(&turn_id).into_iter().flatten() {
                    selected.insert(*seq);
                }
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

    fn seed_direct(
        &self,
        seq: u64,
        selected: &mut HashSet<u64>,
        direct: &mut HashSet<u64>,
        turns: &mut VecDeque<String>,
        prompts: &mut VecDeque<String>,
        seen_turns: &mut HashSet<String>,
    ) {
        selected.insert(seq);
        if !direct.insert(seq) {
            return;
        }
        let Some(record) = self.records.get(&seq) else { return };
        for key in ["turnId", "joinedTurnId"] {
            if let Some(id) = record.msg.get(key).and_then(Value::as_str)
                && seen_turns.insert(id.to_owned())
            {
                turns.push_back(id.to_owned());
            }
        }
        // Only a direct record may name the digest prompt whose history belongs to this lookup.
        if let Some(id) = record.msg.get("digestPromptId").and_then(Value::as_str) {
            prompts.push_back(id.to_owned());
        }
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    fn record(seq: u64, kind: &str, msg: Value) -> EventRecord {
        EventRecord {
            seq,
            at: 0,
            dir: "mux".to_owned(),
            kind: kind.to_owned(),
            msg,
            host_seq: None,
        }
    }

    #[test]
    fn records_for_ignores_unrelated_stops_and_shared_turn_digest_keys() {
        let mut index = PromptDedupeIndex::default();
        index.observe(&record(
            1,
            "user_message",
            json!({"promptId": "prompt-a", "turnId": "turn-a"}),
        ));
        index.observe(&record(
            2,
            "turn_stop_requested",
            json!({"promptId": "prompt-a", "turnId": "turn-a"}),
        ));
        index.observe(&record(
            3,
            "turn_stop_requested",
            json!({"promptId": "unrelated", "turnId": "turn-unrelated"}),
        ));
        index.observe(&record(
            4,
            "user_message",
            json!({
                "promptId": "prompt-b",
                "turnId": "turn-a",
                "digestPromptId": "prompt-c"
            }),
        ));
        index.observe(&record(
            5,
            "turn_result",
            json!({"promptId": "prompt-c", "turnId": "turn-c", "status": "completed"}),
        ));

        let records = index.records_for(
            "prompt-a",
            &["turn_stop_requested", "turn_result", "user_message"],
        );
        let seqs: Vec<u64> = records.into_iter().map(|record| record.seq).collect();
        assert_eq!(seqs, vec![1, 2, 4]);
    }
}

fn compact_message(record: &EventRecord) -> Value {
    let keys = match record.kind.as_str() {
        "turn_result" => {
            &["turnId", "status", "stopReason", super::open_delivery::RERUN_ON_RESEND][..]
        }
        "inbox" => &["promptId", "surgeHeld", "threadId"][..],
        "inbox_answered" => &["promptIds", "noticePromptId", "answer", "error"][..],
        "inbox_noticed" => &["promptIds"][..],
        "queue_declined" | "queue_removed" => &["turnId", "reason"][..],
        "turn_stop_requested" => &["promptId", "turnId"][..],
        "dequeued" => &["promptId", "turnId", "joinedTurnId", "digestPromptId"][..],
        "queued" | "user_message" | "turn_started" => {
            &["promptId", "turnId", "requeued", "steer"][..]
        }
        "prompt_refused" => &["promptId", "turnId"][..],
        "inbox_removed" => &["promptId"][..],
        _ => &[][..],
    };
    let mut msg = serde_json::Map::new();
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

    pub(super) fn prompt_dedupe_records(
        &self,
        session: &Session,
        prompt_id: &str,
        kinds: &[&str],
    ) -> Option<Vec<EventRecord>> {
        self.load_prompt_dedupe_index(session);
        let mut guard = session.prompt_index.lock().unwrap_or_else(|e| e.into_inner());
        let index = guard.as_mut()?;
        let mut records = index.records_for(prompt_id, kinds);
        records.extend(self.kept_unstored(session, kinds));
        records.sort_unstable_by_key(|record| record.seq);
        records.dedup_by_key(|record| record.seq);
        Some(records)
    }
}
