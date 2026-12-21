//! The brain must stay available for Stop even when an adopted host
//! takes longer than a dispatch slice to serve a page. Keep the in-flight
//! request on the same link and poll it on the next adoption pass. No
//! worker can write history or retire the session behind the brain's back.

use super::{Acpmux, AcpmuxEvent, RpcClient, RpcError};
use crate::rpc::CONTROL_DEADLINE;
use serde_json::{json, value::Value};
use std::collections::HashMap;
use std::sync::mpsc;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

pub(crate) const READING: &str = "events: waiting for an adoption page";
const SLICE: Duration = Duration::from_millis(500);

/// Independent readers. Never let a read made before Stop stand in
/// for the drain after it, or a tool probe satisfy a retirement check.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum HistoryPass {
    /// Identify the latest turn on a retained legacy session.
    Origin,
    // Own the cursor and the prompt identity together across slow pages.
    Admission,
    Probe,
    Fold,
    Drain,
    // Legacy post-cancel verification cannot share a pre-Stop view.
    DrainCheck,
    Check,
}

#[derive(Default)]
pub(super) struct Reads {
    pages: Mutex<HashMap<(String, HistoryPass), Read>>,
    catalogs: Mutex<HashMap<String, PendingCatalog>>,
}

struct PendingCatalog {
    harness: String,
    link: Weak<RpcClient>,
    id: u64,
    result: mpsc::Receiver<Result<Value, RpcError>>,
    sent: Instant,
}

impl Drop for PendingCatalog {
    fn drop(&mut self) {
        if let Some(client) = self.link.upgrade() {
            client.forget(self.id);
        }
    }
}

struct Read {
    link: Weak<RpcClient>,
    after: u64,
    cursor: u64,
    // Keep the incremental fold alongside the pending request. Never
    // retain raw event pages or replay a growing prefix on each poll.
    progress: Option<Box<crate::fold::TurnFold>>,
    resume: bool,
    id: u64,
    result: mpsc::Receiver<Result<Value, RpcError>>,
    sent: Instant,
}

impl Drop for Read {
    fn drop(&mut self) {
        if let Some(client) = self.link.upgrade() {
            client.forget(self.id);
        }
    }
}

impl Reads {
    fn pending_catalog(&self) -> std::sync::MutexGuard<'_, HashMap<String, PendingCatalog>> {
        self.catalogs
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Poll the same catalog RPC across dispatches. Keep the original
    /// deadline and never carry a result across a link or profile change.
    pub(super) fn catalog(
        &self,
        client: &Arc<RpcClient>,
        session: &str,
        harness: &str,
    ) -> Result<Value, String> {
        let link = Arc::downgrade(client);
        let saved = {
            let mut pending = self.pending_catalog();
            // Only the owning session may consume its response or time
            // out its request. Another adoption cannot reset this clock.
            pending.retain(|_, r| r.link.ptr_eq(&link));
            pending.remove(session).filter(|r| r.harness == harness)
        };
        let read = saved.unwrap_or_else(|| {
            let (id, result) = client.send("_acpmux/harnesses", json!({}));
            PendingCatalog {
                link,
                id,
                result,
                harness: harness.to_owned(),
                sent: Instant::now(),
            }
        });
        let wait = SLICE.min(CONTROL_DEADLINE.saturating_sub(read.sent.elapsed()));
        match read.result.recv_timeout(wait) {
            Ok(result) if !client.is_closed() => result.map_err(|e| format!("harnesses: {e}")),
            Err(mpsc::RecvTimeoutError::Timeout) if read.sent.elapsed() < CONTROL_DEADLINE => {
                self.pending_catalog().insert(session.to_owned(), read);
                Err(READING.to_owned())
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                Err("harnesses: adoption lookup timed out".into())
            }
            _ => Err("harnesses: connection closed".into()),
        }
    }

    pub(super) fn forget_catalog(&self, session: &str) {
        self.pending_catalog().remove(session);
    }

    pub(super) fn remove(&self, session: &str) {
        self.forget_catalog(session);
        self.pages
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .retain(|(id, _), _| id != session);
    }

    pub(super) fn read(
        &self,
        port: &Acpmux,
        session: &str,
        after: u64,
        pass: HistoryPass,
        progress: &mut crate::fold::TurnFold,
        visit: &mut dyn FnMut(&mut crate::fold::TurnFold, &[AcpmuxEvent]),
    ) -> Result<(), String> {
        let by = Instant::now() + SLICE;
        let (client, resume) = {
            let live = port
                .client
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let link = live
                .as_ref()
                .filter(|l| !l.rpc.is_closed())
                .ok_or("acpmux is not connected")?;
            (
                link.rpc.clone(),
                link.resume && !link.listening.contains(session),
            )
        };
        let key = (session.to_owned(), pass);
        let saved = {
            let mut reads = self
                .pages
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            reads.retain(|(id, p), r| {
                // The receiver reports a real deadline on the next poll.
                // Dropping it here would reset the clock on every timeout.
                // Completed sessions and new connections clear these slots.
                r.link.ptr_eq(&Arc::downgrade(&client))
                    && (id != session
                        || pass != HistoryPass::Drain
                        || matches!(p, HistoryPass::Drain | HistoryPass::DrainCheck))
            });
            reads.remove(&key).filter(|r| {
                (r.after..=r.cursor).contains(&after)
                    && (pass != HistoryPass::Probe || r.cursor == after)
            })
        };
        let send = |cursor, resume| {
            if resume {
                client.send("session/resume", json!({"sessionId":session}))
            } else {
                client.send(
                    "_acpmux/events",
                    json!({"sessionId":session,"afterSeq":cursor,"limit":super::EVENT_LIMIT}),
                )
            }
        };
        let mut read = saved.unwrap_or_else(|| {
            let (id, result) = send(after, resume);
            Read {
                link: Arc::downgrade(&client),
                after,
                cursor: after,
                progress: None,
                resume,
                id,
                result,
                sent: Instant::now(),
            }
        });
        read.after = after;
        if let Some(saved) = read.progress.take() {
            *progress = *saved;
        }
        loop {
            let wait = by
                .saturating_duration_since(Instant::now())
                .min(CONTROL_DEADLINE.saturating_sub(read.sent.elapsed()));
            let result = match read.result.recv_timeout(wait) {
                Ok(answer) => answer.map_err(|e| format!("events: {e}"))?,
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    return Err("events: connection closed".into());
                }
                Err(mpsc::RecvTimeoutError::Timeout) if read.sent.elapsed() >= CONTROL_DEADLINE => {
                    return Err("events: adoption page timed out".into());
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    // The brain already owns a running probe and uses
                    // its live state to prevent replay across a restart.
                    if pass != HistoryPass::Probe {
                        read.progress = Some(Box::new(std::mem::take(progress)));
                    }
                    self.pages
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .insert(key, read);
                    return Err(READING.into());
                }
            };
            if client.is_closed() {
                return Err("events: connection closed".into());
            }
            if read.resume {
                port.listening(&client, session);
                read.resume = false;
            } else {
                let (page, more, last) = super::event_page(&result, read.cursor);
                visit(progress, &page);
                if !more {
                    return Ok(());
                }
                if last <= read.cursor {
                    return Err("events: page advertised a successor but made no progress".into());
                }
                read.cursor = last;
            }
            (read.id, read.result) = send(read.cursor, false);
            read.sent = Instant::now();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;

    #[test]
    fn a_pi_result_cannot_retire_a_replacement_link_with_an_old_watch() {
        use super::super::AgentPort;
        let port = Acpmux::new(Default::default(), None, Vec::new());
        let (a, _original) = UnixStream::pair().unwrap();
        let (b, _other) = UnixStream::pair().unwrap();
        port.link_up(
            RpcClient::over(a, |_| {}).unwrap(),
            true,
            true,
            super::super::PromptControls {
                stop: true,
                steer: true,
            },
            false,
            Default::default(),
        );
        let watch = port.recovery_profile("chief").unwrap();
        // The replacement link has no guarded close support. A stale
        // verification must ask for re-adoption before using that link.
        port.link_up(
            RpcClient::over(b, |_| {}).unwrap(),
            false,
            true,
            super::super::PromptControls {
                stop: true,
                steer: true,
            },
            false,
            Default::default(),
        );
        assert_eq!(
            port.retire_verified("chief", 2, Some(&watch)),
            Err(READING.to_owned())
        );
    }

    #[test]
    fn a_pi_result_keeps_the_last_revision_through_queued_changes() {
        use super::super::AgentPort;
        let port = Acpmux::new(Default::default(), None, Vec::new());
        let (a, _original) = UnixStream::pair().unwrap();
        let profiles = Arc::new(super::super::profiles::Profiles::default());
        port.link_up(
            RpcClient::over(a, |_| {}).unwrap(),
            true,
            true,
            super::super::PromptControls {
                stop: true,
                steer: true,
            },
            false,
            profiles.clone(),
        );
        let row = |h: &str, n| {
            serde_json::from_value(
                json!({"sessionId":"s","name":"s","status":"idle","harness":h,"stateSeq":n}),
            )
            .unwrap()
        };
        let temp = tempfile::tempdir().unwrap();
        let chat =
            crate::browse::open_offline(temp.path(), &temp.path().join("chat.sqlite3")).unwrap();
        let mut seen = HashMap::new();
        crate::turn::observe_profile(&chat, &mut seen, &row("claude", 1), true).unwrap();
        profiles.observe(&row("claude", 1), true);
        let watch = port.recovery_profile("s").unwrap();
        profiles.observe(&row("claude-sr", 5), false);
        profiles.observe(&row("unknown-harness", 6), false);
        profiles.remove("s");
        let latest = watch.remember("s", &mut seen);
        chat.put_state(&[(crate::state::pending_profile_key("s"), latest)])
            .unwrap();
        crate::turn::observe_profile(&chat, &mut seen, &row("claude-sr", 5), false).unwrap();
        assert_eq!(
            chat.state(&crate::state::pending_profile_key("s"))
                .unwrap()
                .as_deref(),
            Some("unknown-harness")
        );
        assert_eq!(seen["s"].0, 6);
    }

    #[test]
    fn catalog_poll_cannot_restart_a_peers_expired_deadline() {
        let (side, _peer) = UnixStream::pair().unwrap();
        let rpc = RpcClient::over(side, |_| {}).unwrap();
        let reads = Reads::default();
        for session in ["a", "b"] {
            let (id, result) = rpc.send("_acpmux/harnesses", json!({}));
            reads.pending_catalog().insert(
                session.to_owned(),
                PendingCatalog {
                    harness: "pi".into(),
                    link: Arc::downgrade(&rpc),
                    id,
                    result,
                    sent: Instant::now() - CONTROL_DEADLINE,
                },
            );
        }
        for session in ["a", "b"] {
            assert_eq!(
                reads.catalog(&rpc, session, "pi"),
                Err("harnesses: adoption lookup timed out".into()),
                "{session}"
            );
        }
    }

    #[test]
    fn a_pending_stop_keeps_its_matched_start_across_a_slow_second_page() {
        use crate::fold::{QueuedStop, TurnFold};
        let (side, peer) = UnixStream::pair().unwrap();
        let rpc = RpcClient::over(side, |_| {}).unwrap();
        let port = Acpmux::new(Default::default(), None, Vec::new());
        *port.client.lock().unwrap() = Some(super::super::ActiveClient {
            profile_epoch: Default::default(),
            profiles: Default::default(),
            rpc: rpc.clone(),
            stop_if_idle: true,
            interrupt_text: true,
            prompt_controls: super::super::PromptControls {
                stop: true,
                steer: true,
            },
            resume: false,
            listening: Default::default(),
            stopped_during_recovery: Default::default(),
        });
        let (complete, result) = mpsc::channel();
        let mut prior = TurnFold::after(3);
        prior.queued_stop = Some(QueuedStop::Running);
        // The first page (after 3, through 41) contained our keyed
        // start. Page two is still waiting for acpmux.
        let pass = HistoryPass::Admission;
        port.recovery.pages.lock().unwrap().insert(
            ("s".to_owned(), pass),
            Read {
                link: Arc::downgrade(&rpc),
                after: 3,
                cursor: 41,
                progress: Some(Box::new(prior)),
                resume: false,
                id: 1,
                result,
                sent: Instant::now(),
            },
        );
        let mut current = TurnFold::after(3);
        let first = port
            .recovery
            .read(&port, "s", 3, pass, &mut current, &mut |_, _| {});
        assert_eq!(first, Err(READING.to_owned()));
        let saved = port.recovery.pages.lock().unwrap();
        assert_eq!(saved.get(&("s".to_owned(), pass)).unwrap().cursor, 41);
        drop(saved);
        complete
            .send(Ok(json!({"events":[],"hasMore":false})))
            .unwrap();
        let mut final_fold = TurnFold::after(3);
        port.recovery
            .read(&port, "s", 3, pass, &mut final_fold, &mut |_, _| {})
            .unwrap();
        assert_eq!(final_fold.queued_stop, Some(QueuedStop::Running));
        drop(peer);
    }

    #[test]
    fn a_deadline_between_dispatches_reports_the_actual_timeout() {
        let (side, peer) = UnixStream::pair().unwrap();
        let rpc = RpcClient::over(side, |_| {}).unwrap();
        let port = Acpmux::new(Default::default(), None, Vec::new());
        *port.client.lock().unwrap() = Some(super::super::ActiveClient {
            profile_epoch: Default::default(),
            profiles: Default::default(),
            rpc: rpc.clone(),
            stop_if_idle: true,
            interrupt_text: true,
            prompt_controls: super::super::PromptControls {
                stop: true,
                steer: true,
            },
            resume: false,
            listening: Default::default(),
            stopped_during_recovery: Default::default(),
        });
        let (id, result) = rpc.send("_acpmux/events", json!({}));
        let pass = HistoryPass::Check;
        port.recovery.pages.lock().unwrap().insert(
            ("s".to_owned(), pass),
            Read {
                link: Arc::downgrade(&rpc),
                after: 0,
                cursor: 0,
                progress: None,
                resume: false,
                id,
                result,
                sent: Instant::now() - CONTROL_DEADLINE,
            },
        );
        let mut fold = crate::fold::TurnFold::new();
        let result = port
            .recovery
            .read(&port, "s", 0, pass, &mut fold, &mut |_, _| {});
        drop(peer);
        assert_eq!(result, Err("events: adoption page timed out".into()));
    }

    #[test]
    fn stop_drops_only_its_pending_catalog_even_without_a_live_peer() {
        use crate::acpmux::AgentPort;
        let (side, _peer) = UnixStream::pair().unwrap();
        let rpc = RpcClient::over(side, |_| {}).unwrap();
        let port = Acpmux::new(Default::default(), None, Vec::new());
        for session in ["a", "b"] {
            let (id, result) = rpc.send("_acpmux/harnesses", json!({}));
            port.recovery.pending_catalog().insert(
                session.into(),
                PendingCatalog {
                    harness: "pi".into(),
                    link: Arc::downgrade(&rpc),
                    id,
                    result,
                    sent: Instant::now(),
                },
            );
        }
        assert!(port.cancel_for_recovery("a").is_err());
        let saved = port.recovery.pending_catalog();
        assert!(!saved.contains_key("a"));
        assert!(saved.contains_key("b"));
    }
}
