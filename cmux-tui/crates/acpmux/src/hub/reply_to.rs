//! Part of `Hub`; see `hub/mod.rs`. A session's answering session (`reply_to.rs`), read from
//! this daemon's own sessions and its kept table.

use super::*;
use crate::reply_to::TAG;

impl Hub {
    fn reply_to_table(&self) -> std::sync::MutexGuard<'_, crate::reply_to::Table> {
        self.reply_to.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The session here that `key` names exactly, when it is not closed.
    fn live_here(&self, key: &str) -> Option<Arc<Session>> {
        let s = self.resolve_here(key).ok()?;
        (s.read_meta(|m| m.status) != SessionStatus::Closed).then_some(s)
    }

    /// The live session here that answers for `session` (its `session.reply_to`), else None.
    /// Keeps the pair in the table, so the name still answers once `session` is gone.
    pub(crate) fn answerer_of(&self, session: &Session) -> Option<Arc<Session>> {
        let (name, target) =
            session.read_meta(|m| (m.name.clone(), m.tags.get(TAG).map(|t| t.value.clone())));
        let target = target?;
        self.reply_to_table().note(&name, &target);
        self.live_here(target.trim()).filter(|s| s.id != session.id)
    }

    /// `session`, or the live session that answers for it: the address a stamp names.
    pub(crate) fn answering(&self, session: Arc<Session>) -> Arc<Session> {
        self.answerer_of(&session).unwrap_or(session)
    }

    /// Keeps a leaving session's answering session (`soft_delete.rs`, `turns/close.rs`).
    pub(crate) fn keep_reply_to(&self, session: &Session) {
        let (name, target) =
            session.read_meta(|m| (m.name.clone(), m.tags.get(TAG).map(|t| t.value.clone())));
        if let Some(target) = target {
            let mut table = self.reply_to_table();
            table.note(&name, &target);
            table.save();
        }
    }

    /// The answering session a name no session here has any more (or one that runs no turn)
    /// stands for, by the table: its target, when that is a live session here.
    pub(crate) fn answerer_for_name(&self, key: &str) -> Option<Arc<Session>> {
        let target = self.reply_to_table().lookup(key)?;
        self.live_here(&target).filter(|s| s.read_meta(|m| m.name != key))
    }

    /// The table's target for `key` (`hub/locate.rs` reads it over every host's rows).
    pub(crate) fn reply_to_name(&self, key: &str) -> Option<String> {
        self.reply_to_table().lookup(key)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "reply_to_tests.rs"]
mod tests;
