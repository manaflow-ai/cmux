//! Antigravity's ACP server accepts a second session/prompt while its turn
//! runs, but does not advertise steering in initialize. See #74251: a live
//! agy 1.5.23 probe kept a running command alive and answered both messages.
//! Its earlier request can answer end_turn before the new one settles; keep
//! those requests in the same logical turn. Explicit Stop continues to use
//! cancel.rs (including its main-only Antigravity path).

use super::*;
use std::sync::atomic::{AtomicU64, Ordering};

pub(crate) const ANTIGRAVITY_AGENT: &str = "Antigravity ACP Server";

pub(in crate::hub) fn antigravity(info: Option<&Value>) -> bool {
    info.and_then(|i| i.get("name")).and_then(Value::as_str) == Some(ANTIGRAVITY_AGENT)
}

pub(in crate::hub) fn steers(init: &Value) -> bool {
    init.pointer("/_meta/steering/supported").and_then(Value::as_bool).unwrap_or(false)
        || antigravity(init.get("agentInfo"))
}

pub(super) fn is_antigravity(session: &Session) -> bool {
    session.read_meta(|meta| antigravity(meta.agent_info.as_ref()))
}

/// Session-local state. A sequence belongs to one logical turn and one
/// request, so stale or out-of-order replies cannot hold a later turn open.
#[derive(Default)]
pub(in crate::hub) struct Style {
    next: AtomicU64,
    pending: StdMutex<HashMap<u64, String>>,
    pub(super) answered: Notify,
}

impl Style {
    fn written(&self, turn_id: &str) -> u64 {
        let seq = self.next.fetch_add(1, Ordering::Relaxed) + 1;
        self.pending.lock().unwrap_or_else(|e| e.into_inner()).insert(seq, turn_id.to_owned());
        seq
    }

    pub(super) fn has_later(&self, turn_id: &str, own: u64) -> bool {
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .any(|(seq, turn)| *seq > own && turn == turn_id)
    }

    fn answered(&self, seq: u64) {
        self.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&seq);
        self.answered.notify_waiters();
    }

    #[cfg(all(test, acpmux_tests_hub))]
    fn pending(&self) -> bool {
        !self.pending.lock().unwrap_or_else(|e| e.into_inner()).is_empty()
    }
}

fn style(session: &Session) -> Option<Arc<Style>> {
    if !is_antigravity(session) {
        return None;
    }
    let mut state = session.steer_now.lock().unwrap_or_else(|e| e.into_inner());
    Some(state.handover.get_or_insert_with(Arc::default).clone())
}

pub(super) struct InAgent<'a> {
    session: &'a Session,
    turn_id: &'a str,
    request: StdMutex<Option<(Arc<Style>, u64)>>,
}

impl<'a> InAgent<'a> {
    pub(super) fn new(session: &'a Session, turn_id: &'a str) -> Self {
        Self { session, turn_id, request: StdMutex::new(None) }
    }

    /// Arm before transport delivery so an early end_turn cannot race ahead.
    /// Drop clears the mark even if transport delivery fails.
    pub(super) fn written(&self) {
        let Some(style) = style(self.session) else { return };
        let seq = style.written(self.turn_id);
        *self.request.lock().unwrap_or_else(|e| e.into_inner()) = Some((style, seq));
    }

    pub(super) fn answered(&self) {
        if let Some((style, seq)) = self.request.lock().unwrap_or_else(|e| e.into_inner()).take() {
            style.answered(seq);
        }
    }

    pub(super) fn holds_after(
        &self,
        answer: &Result<Value, RpcError>,
    ) -> Option<(Arc<Style>, u64)> {
        if answer.as_ref().ok()?.get("stopReason")?.as_str()? != "end_turn"
            || super::super::cancel::is_stopping(self.session, self.turn_id)
        {
            return None;
        }
        let style = style(self.session)?;
        let own = self
            .request
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map_or(0, |(_, seq)| *seq);
        style.has_later(self.turn_id, own).then_some((style, own))
    }
}

impl Drop for InAgent<'_> {
    fn drop(&mut self) {
        self.answered();
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "steer_handover_tests.rs"]
mod tests;
