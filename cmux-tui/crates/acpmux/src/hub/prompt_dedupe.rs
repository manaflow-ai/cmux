//! In-memory prompt and inbox dedupe records for resend recovery.

use super::*;

// The prompt/inbox dedupe index is session-owned and loaded once with the chat log. Keeping this
// below the existing prompt rail index leaves that public API unchanged while giving resend paths
// a bounded in-memory join over the records they need.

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

#[derive(Default)]
pub(super) struct PromptDedupeIndex {
    records: HashMap<u64, EventRecord>,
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
        if self.records.insert(seq, record.clone()).is_some() {
            return;
        }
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
        let mut prompts = HashSet::from([prompt_id.to_owned()]);
        let mut turns: HashSet<String> = HashSet::new();
        let mut seen_prompts = HashSet::new();
        let mut seen_turns = HashSet::new();
        let mut selected = HashSet::new();
        loop {
            let mut changed = false;
            let prompt_keys: Vec<String> =
                prompts.iter().filter(|id| seen_prompts.insert((*id).clone())).cloned().collect();
            for id in prompt_keys {
                for seq in self.by_prompt.get(&id).into_iter().flatten() {
                    changed |= selected.insert(*seq);
                }
                for seq in self.by_name.get(&id).into_iter().flatten() {
                    changed |= selected.insert(*seq);
                }
            }
            let turn_keys: Vec<String> =
                turns.iter().filter(|id| seen_turns.insert((*id).clone())).cloned().collect();
            for id in turn_keys {
                for seq in self.by_turn.get(&id).into_iter().flatten() {
                    changed |= selected.insert(*seq);
                }
            }
            let before_prompts = prompts.len();
            let before_turns = turns.len();
            for seq in selected.iter() {
                let Some(record) = self.records.get(seq) else { continue };
                for key in ["promptId", "digestPromptId"] {
                    if let Some(id) = record.msg.get(key).and_then(Value::as_str) {
                        prompts.insert(id.to_owned());
                    }
                }
                for key in ["turnId", "joinedTurnId"] {
                    if let Some(id) = record.msg.get(key).and_then(Value::as_str) {
                        turns.insert(id.to_owned());
                    }
                }
            }
            changed |= prompts.len() != before_prompts || turns.len() != before_turns;
            if !changed {
                break;
            }
        }
        let mut records: Vec<EventRecord> = selected
            .into_iter()
            .filter_map(|seq| self.records.get(&seq).cloned())
            .filter(|record| kinds.contains(&record.kind.as_str()))
            .collect();
        records.sort_unstable_by_key(|record| record.seq);
        records
    }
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
