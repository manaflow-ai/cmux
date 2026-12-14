//! Held sessions: a session whose client went away (a network cut, a sleep) is held for the
//! resume lease (or with no lease, until it comes back), so the client resumes it with nothing lost: its replay, its streams and its
//! forwards. The lease is long ([`super::DEFAULT_RESUME_LEASE`]): a cut of hours still resumes,
//! and a client that relinks after a longer one costs one ssh login (`ssh_control::redial`).
//!
//! What a held session keeps is bounded twice over, not by a short clock:
//! - each session's replay is bounded by its lanes' replay budget (`SessionLimits`); a lane that
//!   overflows it resynchronizes from a snapshot, as before;
//! - at most [`MAX_HELD_SESSIONS`] are held at once, and a new session that finds every client
//!   slot taken frees the oldest held one. The oldest held session goes first: its client is the
//!   least likely to come back.
//!
//! A client that closes its session (`close`, a goodbye) ends it at once, held or not.

use std::sync::Arc;

use tokio::time::Instant;

use super::{RemoteDaemon, ServerConnection};

/// The most sessions the daemon holds for clients that went away. With the replay budget of each
/// session's lanes, this bounds the bytes held for absent clients.
pub const MAX_HELD_SESSIONS: usize = 8;

impl ServerConnection {
    /// When this session became held and the generation it lost, while it is held, a client
    /// resuming it or not. Read from the diagnostics, which every change of the lease writes
    /// under the lifecycle lock, so a session whose lifecycle is busy (a resume holds it across
    /// the replay) still counts: the limit is hard. While held, the diagnostics' generation is
    /// the one it lost (only a resume that succeeded moves it, and that ends the hold).
    fn held(&self) -> Option<(Instant, u64)> {
        // A session whose close began is held no more, though its lease is still written down
        // until the close takes the lifecycle lock.
        if self.closed.load(std::sync::atomic::Ordering::Acquire) {
            return None;
        }
        let diagnostics =
            self.diagnostics.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Some((diagnostics.held_since?, diagnostics.generation))
    }
}

impl RemoteDaemon {
    /// Whether a link of `connection`'s client is registering: its registration lock is taken,
    /// or a group of its links waits for its last lane (the first lanes of a resume over several
    /// links have registered and let the lock go).
    async fn registering(&self, connection: &ServerConnection) -> bool {
        let state = self.state.lock().await;
        state.pending.keys().any(|(key, _, _)| *key == connection.key)
            || state
                .registration_locks
                .get(&connection.key)
                .and_then(std::sync::Weak::upgrade)
                .is_some_and(|lock| lock.try_lock().is_err())
    }

    /// Ends the oldest held sessions until at most `keep` are held. A session that a client is
    /// resuming (registering, [`Self::registering`]) counts as held but is never ended: its
    /// client is back. A session ends only if it is still held at the generation it lost, and
    /// its registration lock is taken for the close, so a resume that starts meanwhile waits and
    /// then finds it closed. Returns how many ended.
    pub(super) async fn release_held_beyond(&self, keep: usize) -> usize {
        let mut count = 0_usize;
        let mut held = Vec::new();
        for connection in self.connections().await {
            if let Some((since, generation)) = connection.held() {
                count += 1;
                if !self.registering(&connection).await {
                    held.push((since, generation, connection));
                }
            }
        }
        if count <= keep {
            return 0;
        }
        // The session held longest goes first (with no lease there is no deadline to sort by).
        held.sort_by_key(|(since, _, _)| *since);
        let over = count - keep;
        let mut ended = 0;
        for (_, generation, connection) in held {
            if ended == over {
                break;
            }
            let registration = self.registration_lock(&connection.key).await;
            if let Ok(_registering) = registration.try_lock() {
                // The state lock is let go before the close: the close removes the session
                // from the registry under it.
                let pending = {
                    let state = self.state.lock().await;
                    state.pending.keys().any(|(key, _, _)| *key == connection.key)
                };
                if !pending
                    && matches!(
                        connection.close_if_disconnected_generation(Some(generation)).await,
                        Ok(true)
                    )
                {
                    ended += 1;
                }
            }
            self.release_registration_lock(&connection.key, &registration).await;
        }
        ended
    }

    /// A new session found every client slot taken: frees the oldest held session's slot.
    /// Returns whether one ended.
    pub(super) async fn release_oldest_held(&self) -> bool {
        let held = self.held_count().await;
        held > 0 && self.release_held_beyond(held - 1).await > 0
    }

    async fn held_count(&self) -> usize {
        let mut count = 0;
        for connection in self.connections().await {
            count += usize::from(connection.held().is_some());
        }
        count
    }
}

/// The session `connection` was just found held: keep the held sessions within
/// [`MAX_HELD_SESSIONS`].
pub(super) async fn bound_held(owner: &Arc<RemoteDaemon>) {
    owner.release_held_beyond(MAX_HELD_SESSIONS).await;
}
