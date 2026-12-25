//! Part of `Hub`; see `hub/mod.rs`. Keeps the New Agent Chat buttons' agents (`newChatTrio`,
//! `harness_view.rs`) current: a person's new chat or new pick can change their most used agents,
//! and the clients re-read `_acpmux/harnesses` only on `_acpmux/harnesses_changed`. After either,
//! the trio is worked out again (one walk of the chats, as a reply's) and a change is announced
//! as `{"newChatTrio": [...]}` on that feed; an unchanged trio announces nothing.

use super::*;

impl Hub {
    /// One more chat on harness `agent` (`lifecycle.rs`): counted in the opt-in usage patterns (its
    /// kind, not the chat), and the person's most used agents worked out again.
    pub(super) fn count_new_chat(self: &Arc<Self>, agent: &str) {
        cmux_usage_patterns::count("agent-chat", agent);
        self.refresh_new_chat_trio();
    }

    /// Works the trio out again and tells the watchers when it changed (module docs): after a new
    /// chat, and after a successful picks set (`server/requests.rs`: a new last agent). Runs on its
    /// own task: a chat's creation and a picks set never wait for it.
    pub(crate) fn refresh_new_chat_trio(self: &Arc<Self>) {
        let hub = Arc::clone(self);
        self.scope.spawn_named("new-chat-trio", async move { hub.announce_new_chat_trio().await });
    }

    /// Works the trio out now and sends it when it changed.
    pub(super) async fn announce_new_chat_trio(&self) {
        let trio = {
            let cfg = self.config.read().await;
            let chats = self.sessions_by_harness();
            let top = super::harness_view::top_harnesses(&cfg, &chats);
            let picks = self.person.new_chat_picks();
            let last = picks.as_ref().and_then(|p| p.get("lastAgent")).and_then(Value::as_str);
            super::harness_view::new_chat_trio(&cfg, &top, last)
        };
        if self.note_new_chat_trio(trio.clone()) {
            self.send_harness_change(json!({ "newChatTrio": trio }));
        }
    }

    /// Records `trio` as the last one sent; true when it differs from the last (a first one
    /// announces nothing: no client has read a reply yet, so none draws an old trio).
    pub(super) fn note_new_chat_trio(&self, trio: Vec<String>) -> bool {
        let mut last = self.harness_watch.last_trio.lock_or_recover();
        let changed = last.as_ref().is_some_and(|old| *old != trio);
        *last = Some(trio);
        changed
    }
}
