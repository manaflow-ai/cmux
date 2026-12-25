//! Keep the current chat launch and reconcile restored browser endpoints.

use super::*;

impl Gateway {
    /// Stops the chat's server and drops its tool servers, unless a request is in flight.
    pub fn stop_chat(&self, session: &str) {
        let chat = self.chats.lock().unwrap_or_else(PoisonError::into_inner).get(session).cloned();
        let Some(chat) = chat.filter(|c| c.inflight.load(Ordering::SeqCst) == 0) else { return };
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        chat.release_tools();
        let scope = chat.scope.clone();
        scope.spawn_named("mcp gateway stop", async move { chat.stop().await });
    }

    /// How many chats have a server running now.
    pub fn running(&self) -> usize {
        let chats: Vec<_> =
            self.chats.lock().unwrap_or_else(PoisonError::into_inner).values().cloned().collect();
        chats
            .iter()
            .filter(|c| c.server.try_lock().map_or(true, |s| s.as_ref().is_some_and(|s| s.live())))
            .count()
    }

    pub fn keep(&self, session: &str, launch: Launch) -> Result<()> {
        if !valid_session(session) {
            return Err(anyhow!("not a session id"));
        }
        let path = launch_path(&self.home, session);
        let mut chats = self.chats.lock().unwrap_or_else(PoisonError::into_inner);
        let before = chats
            .get(session)
            .map(|c| c.kept.lock().unwrap_or_else(PoisonError::into_inner).clone());
        // The harness starting again sends `initialize` again; until then a kept one replays.
        let same = before.as_ref().filter(|k| k.launch == launch);
        let initialize = same.and_then(|k| k.initialize.clone());
        let answers = same.and_then(|k| k.answers.clone());
        let kept = Kept { launch, initialize, answers };
        crate::agent_tools::write_private(&path, &serde_json::to_vec(&kept)?)?;
        match chats.get(session) {
            Some(_) if before.as_ref().is_some_and(|k| k.launch == kept.launch) => {}
            Some(chat) => {
                *chat.kept.lock().unwrap_or_else(PoisonError::into_inner) = kept;
                let chat = chat.clone();
                if tokio::runtime::Handle::try_current().is_ok() {
                    let scope = chat.scope.clone();
                    scope.spawn_named("mcp gateway stop", async move { chat.stop().await });
                }
            }
            None => {
                let chat = Chat::new(session, path, kept, self);
                chats.insert(session.to_owned(), Arc::new(chat));
            }
        }
        Ok(())
    }

    // Only authenticated callers reach here. A cold read may materialize
    // journal records and open a launch file. Keep it off the reactor.
    pub(super) async fn for_request(self: &Arc<Self>, session: &str) -> Option<Arc<Chat>> {
        if let Some(chat) = self.chats.lock().unwrap_or_else(PoisonError::into_inner).get(session) {
            return Some(chat.clone());
        }
        // A client can be waiting on a handed-over socket before the
        // new daemon has attached its session store. Don't turn that
        // normal startup gap into a permanent "no such chat".
        #[cfg(unix)]
        if let Some(sessions) = &self.sessions {
            let mut ready = sessions.subscribe();
            if ready.borrow_and_update().is_none() {
                ready.changed().await.ok()?;
            }
        }
        let gateway = self.clone();
        let session = session.to_owned();
        tokio::task::spawn_blocking(move || gateway.chat(&session)).await.ok()?
    }

    /// The chat, from memory or from its kept launch (a chat an earlier daemon registered).
    pub(super) fn chat(&self, session: &str) -> Option<Arc<Chat>> {
        if let Some(chat) = self.chats.lock().unwrap_or_else(PoisonError::into_inner).get(session) {
            return Some(chat.clone());
        }
        // Only on a cache miss, outside the chats lock. The store
        // includes journal records not yet checkpointed to session.json.
        #[cfg(unix)]
        let meta = if let Some(sessions) = &self.sessions {
            let hub = sessions.borrow().as_ref()?.upgrade()?;
            Some(hub.store.load(session).ok()??)
        } else {
            None
        };
        let file = launch_path(&self.home, session);
        let bytes = std::fs::read(&file).ok()?;
        let kept: Kept = serde_json::from_slice(&bytes).ok()?;
        #[cfg(unix)]
        let kept = if let Some(meta) = meta {
            let mut kept = kept;
            if meta.id != session {
                return None;
            }
            match recovery::restore_chief(&mut kept.launch, &meta, &self.home, &self.socket) {
                Ok(true) => kept.answers = None,
                Ok(false) => {}
                Err(e) => {
                    tracing::warn!("mcp gateway: cannot restore Chief {session}: {e}");
                    return None;
                }
            }
            kept
        } else {
            kept
        };
        // Resolving an older launch can probe the CLI. A registration
        // or deletion in the meantime wins. No other chat waits on it.
        let mut chats = self.chats.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(chat) = chats.get(session) {
            return Some(chat.clone());
        }
        if std::fs::read(&file).ok()? != bytes {
            return None;
        }
        let chat = Arc::new(Chat::new(session, file, kept, self));
        chats.insert(session.to_owned(), chat.clone());
        Some(chat)
    }
}
