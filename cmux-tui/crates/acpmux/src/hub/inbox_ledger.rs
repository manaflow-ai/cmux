//! Part of the chat inbox (`inbox.rs`): what the log says of a resent inbox message, kept per
//! chat between resends so a resend reads only the log's records past the last one it read.
//!
//! [`Hub::logged_inbox_answer`] answers a resent message from its records (its `inbox`, a
//! withdrawal, a notice, an answer). It read every segment's kind index of the chat on each
//! resend: a coordinator's resends kept three of Leo's NIGHTLY daemon's threads in
//! `read_kind_index` for a whole sample (2026-12-09, 2,072 of 2,072 samples each, acpmux at 96%
//! of a core for over an hour on a Mac at load 170). Its cost grew with the chat, every resend.
//!
//! Leo, 2026-11-23: "likewise, i want ultra good compression and being able to rapidly partially
//! decompact or wahteer the heck".
//!
//! Now each chat keeps a ledger: the log's stamp ([`crate::store::Store::log_stamp`], a count of
//! rewrites of lines already written), the seq it has read through, and the facts of each
//! message a resend asked about. A resend reads the records of [`INBOX_ANSWER_KINDS`] past that
//! seq only ([`crate::store::Store::scan_kinds_after`]), folds them into every message the
//! ledger holds, and answers from it. A message the ledger does not hold yet is read from the
//! whole log once, as before. A log whose stamp changed (a retention cut, a history that
//! arrived) is read whole again: its lines before the seq may not be the ones read.
//!
//! Folding a record twice gives what folding it once did (flags only turn on; the surge thread
//! and the answer are the last record's), so a record read by both a whole read and the next
//! tail read is harmless. Records kept for the chat but not stored yet (`kept_unstored`) are
//! folded into the answer only, never into the ledger: they are not in the log the seq counts.
//!
//! Bounded: [`LEDGER_CHATS`] chats and [`LEDGER_PROMPTS`] messages a chat; past either, the
//! oldest are let go (a later resend of one reads the whole log once, as before).

use super::*;

/// The chats whose ledger is kept.
pub(in crate::hub) const LEDGER_CHATS: usize = 64;
/// The messages a chat's ledger holds.
pub(in crate::hub) const LEDGER_PROMPTS: usize = 256;

/// What the log says of one inbox message ([`Hub::logged_inbox_answer`]).
#[derive(Clone, Debug, Default)]
pub(in crate::hub) struct Facts {
    pub found: bool,
    pub removed: bool,
    pub noticed: bool,
    pub surge_thread: Option<Value>,
    pub answer: Option<super::super::queue::Answer>,
}

impl Facts {
    /// Folds record `e` into the facts of message `prompt_id`.
    pub(in crate::hub) fn fold(&mut self, prompt_id: &str, e: &EventRecord) {
        let own = e.msg.get("promptId").and_then(Value::as_str) == Some(prompt_id);
        let names = || {
            let ids = e.msg.get("promptIds").and_then(Value::as_array);
            ids.is_some_and(|ids| ids.iter().any(|v| v.as_str() == Some(prompt_id)))
        };
        match e.kind.as_str() {
            "inbox" if own => {
                self.found = true;
                if e.msg.get("surgeHeld") == Some(&Value::Bool(true)) {
                    self.surge_thread = e.msg.get("threadId").cloned();
                }
            }
            "inbox_removed" if own => self.removed = true,
            "inbox_noticed" if names() => self.noticed = true,
            "inbox_answered" if names() => {
                self.answer = answered_record(&e.msg).map(|a| a.1);
            }
            _ => {}
        }
    }
}

/// The message ids record `e` names: its `promptId` and its `promptIds`.
fn named(e: &EventRecord) -> impl Iterator<Item = &str> {
    let one = e.msg.get("promptId").and_then(Value::as_str);
    let many = e.msg.get("promptIds").and_then(Value::as_array);
    one.into_iter().chain(many.into_iter().flatten().filter_map(Value::as_str))
}

/// One chat's ledger (module docs).
#[derive(Debug, Default)]
pub(in crate::hub) struct Ledger {
    /// The log's stamp when it was read.
    stamp: u64,
    /// Every stored record through this seq has been folded in.
    through: u64,
    /// The messages asked about, each with the turn it was last asked at (the oldest go first).
    prompts: HashMap<String, (u64, Facts)>,
    asked: u64,
}

/// Every chat's ledger, keyed by chat id.
#[derive(Default)]
pub(in crate::hub) struct Ledgers {
    map: StdMutex<HashMap<String, (u64, Ledger)>>,
    asked: std::sync::atomic::AtomicU64,
}

impl Ledgers {
    fn take(&self, id: &str) -> Option<Ledger> {
        self.map.lock().unwrap_or_else(|e| e.into_inner()).remove(id).map(|(_, l)| l)
    }

    fn put(&self, id: &str, ledger: Ledger) {
        let at = self.asked.fetch_add(1, Ordering::Relaxed);
        let mut map = self.map.lock().unwrap_or_else(|e| e.into_inner());
        if map.len() >= LEDGER_CHATS && !map.contains_key(id) {
            let oldest = map.iter().min_by_key(|(_, (at, _))| *at).map(|(k, _)| k.clone());
            if let Some(oldest) = oldest {
                map.remove(&oldest);
            }
        }
        map.insert(id.to_owned(), (at, ledger));
    }

    #[cfg(test)]
    pub(in crate::hub) fn through(&self, id: &str) -> Option<u64> {
        self.map.lock().unwrap_or_else(|e| e.into_inner()).get(id).map(|(_, l)| l.through)
    }
}

impl Hub {
    /// The facts of message `prompt_id` of chat `session` (module docs).
    pub(in crate::hub) fn inbox_facts(&self, session: &Session, prompt_id: &str) -> Facts {
        let kinds = INBOX_ANSWER_KINDS;
        let Ok(stamp) = self.store.log_stamp(&session.id) else {
            return self.inbox_facts_whole(session, prompt_id);
        };
        // Every record through `mark` is stored: a scan begun after this read sees them all.
        let mark = self.settled_seq(session);
        let mut ledger = match self.inbox_ledgers.take(&session.id) {
            Some(l) if l.stamp == stamp && l.through <= mark => l,
            _ => Ledger { stamp, ..Ledger::default() },
        };
        // The records past the ledger's seq, folded into every message it holds.
        if !ledger.prompts.is_empty() && ledger.through < mark {
            let prompts = &mut ledger.prompts;
            let read = self.store.scan_kinds_after(&session.id, ledger.through, kinds, &mut |e| {
                for id in named(&e) {
                    if let Some((_, facts)) = prompts.get_mut(id) {
                        facts.fold(id, &e);
                    }
                }
                true
            });
            if read.is_err() {
                return self.inbox_facts_whole(session, prompt_id);
            }
        }
        ledger.through = mark;
        ledger.asked = ledger.asked.saturating_add(1);
        let asked = ledger.asked;
        if let Some((at, _)) = ledger.prompts.get_mut(prompt_id) {
            *at = asked;
        } else {
            // A message not held yet: the whole log once, its records only.
            let facts = self.inbox_facts_stored(session, prompt_id);
            if ledger.prompts.len() >= LEDGER_PROMPTS {
                let oldest = ledger.prompts.iter().min_by_key(|(_, (at, _))| *at);
                if let Some(oldest) = oldest.map(|(k, _)| k.clone()) {
                    ledger.prompts.remove(&oldest);
                }
            }
            ledger.prompts.insert(prompt_id.to_owned(), (asked, facts));
        }
        let mut facts = ledger.prompts.get(prompt_id).map(|(_, f)| f.clone()).unwrap_or_default();
        self.inbox_ledgers.put(&session.id, ledger);
        if !self.at_918d() {
            for e in self.kept_unstored(session, kinds) {
                facts.fold(prompt_id, &e);
            }
        }
        facts
    }

    /// The facts of `prompt_id` from the chat's stored records, the whole log read (only the
    /// records naming it are read whole: by `promptId`, or in `promptIds`, which the head holds).
    fn inbox_facts_stored(&self, session: &Session, prompt_id: &str) -> Facts {
        let mut facts = Facts::default();
        let keep = &mut |h: &crate::store::KindHead<'_>| -> bool {
            h.unread || h.prompt_id == Some(prompt_id) || h.names(|p| p == prompt_id)
        };
        let _ = self.store.scan_kinds_keyed(&session.id, INBOX_ANSWER_KINDS, keep, &mut |e| {
            facts.fold(prompt_id, &e);
            true
        });
        facts
    }

    /// [`Self::inbox_facts`] with no ledger: the whole log and the records kept unstored.
    fn inbox_facts_whole(&self, session: &Session, prompt_id: &str) -> Facts {
        let mut facts = self.inbox_facts_stored(session, prompt_id);
        if !self.at_918d() {
            for e in self.kept_unstored(session, INBOX_ANSWER_KINDS) {
                facts.fold(prompt_id, &e);
            }
        }
        facts
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "inbox_ledger_tests.rs"]
mod tests;
