//! Keep a Chief turn's original waiter, including the stream it publishes to
//! Home. A service restart changes which daemon can answer. Only the original
//! request contains input. Every replacement gets a read for the same prompt.

use super::{Acpmux, DAEMON_RESTARTING, RpcClient, RpcError, TurnRoute, TurnSignal};
use serde_json::{Value, json};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

/// No automatic retry is safe once an action might have reached the harness.
pub const UNCONFIRMED: &str = "I lost the connection and couldn’t confirm whether the work finished. I haven’t repeated it. Send “continue” to check the result and pick up where I left off.";

type Answer = Receiver<Result<Value, RpcError>>;
pub(super) enum Link {
    Down(Instant),
    Ready(Weak<RpcClient>),
}

impl Acpmux {
    /// The request waiter receives the same disconnect from the RPC reader.
    /// Keep Chief's stream even after the original prompt has answered. A
    /// carried Claude turn can still be producing events on the same route.
    pub(super) fn link_down(&self) -> bool {
        let mut routes = self
            .turns
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        routes.retain(|_, route| {
            if let Some(tx) = &route.follow {
                // A restarting error can precede EOF. Start the discovery
                // window when the link actually begins recovery.
                let _ = tx.send(Link::Down(Instant::now()));
                return route.tx.send(TurnSignal::Handoff).is_ok();
            }
            let _ = route.tx.send(TurnSignal::Lost);
            false
        });
        !routes.is_empty()
    }

    /// Publish only a fully initialized, watched client. Serialize registration
    /// with this snapshot so a new prompt never waits on its own connection.
    pub(super) fn link_up(
        &self,
        client: Arc<RpcClient>,
        stop_if_idle: bool,
        interrupt_text: bool,
        prompt_controls: super::PromptControls,
        resume: bool,
        profiles: Arc<super::profiles::Profiles>,
    ) {
        let mut routes = self
            .turns
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let next = Arc::downgrade(&client);
        *self
            .client
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(super::ActiveClient {
            profile_epoch: Default::default(),
            rpc: client,
            profiles,
            stop_if_idle,
            interrupt_text,
            prompt_controls,
            resume,
            listening: Default::default(),
            stopped_during_recovery: Default::default(),
        });
        routes.retain(|_, route| {
            if let Some(tx) = &route.follow {
                // Resume from the stream cursor, including events written
                // during the gap, even if no more notifications arrive.
                if route.tx.send(TurnSignal::Noted).is_err() {
                    return false;
                }
                let _ = tx.send(Link::Ready(next.clone()));
            }
            true
        });
    }

    pub(super) fn prompt(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
        signals: Sender<TurnSignal>,
        follow: bool,
    ) -> Result<(), String> {
        let (tx, links) = channel();
        // A start error on a kept session permits a fresh start. Allocate
        // the waiter before writing anything that could execute a tool.
        let (submit, pending) = channel::<Answer>();
        let id = session.to_owned();
        let key = prompt_id.to_owned();
        let stream = signals.clone();
        std::thread::Builder::new()
            .name("acpmux-prompt".into())
            .spawn(move || {
                if let Ok(answer) = pending.recv() {
                    let done = outcome(answer, &id, &key, follow.then_some(links));
                    let _ = stream.send(done);
                }
            })
            .map_err(|e| e.to_string())?;
        let client = {
            let mut routes = self
                .turns
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let client = self.client()?;
            routes.insert(
                session.to_owned(),
                TurnRoute {
                    origin: Arc::downgrade(&client),
                    tx: signals.clone(),
                    spoke: false,
                    follow: follow.then_some(tx),
                },
            );
            client
        };
        let answer = client.start(
            "session/prompt",
            json!({"sessionId":session,"prompt":blocks,"_meta":{"acpmux":{"promptId":prompt_id}}}),
        );
        if submit.send(answer).is_err() {
            let _ = signals.send(TurnSignal::Done(Err(UNCONFIRMED.into())));
        }
        Ok(())
    }
}

fn outcome(
    mut answer: Answer,
    session: &str,
    prompt_id: &str,
    links: Option<Receiver<Link>>,
) -> TurnSignal {
    let unknown = || TurnSignal::Done(Err(UNCONFIRMED.to_owned()));
    let mut reading = false;
    loop {
        match answer.recv() {
            Ok(Ok(value)) => {
                if reading && !confirmed(&value, prompt_id) {
                    return unknown();
                }
                return TurnSignal::Done(Ok(value));
            }
            Ok(Err(RpcError::Remote {
                kind: Some(kind), ..
            })) if kind == DAEMON_RESTARTING => {}
            Ok(Err(RpcError::Remote { message, .. })) => {
                return if reading {
                    unknown()
                } else {
                    TurnSignal::Done(Err(message))
                };
            }
            Ok(Err(RpcError::Closed | RpcError::Timeout(_) | RpcError::Stopped)) | Err(_) => {}
        }
        // Subagents have their own adoption protocol. Summary jobs own
        // their own retry slots. Only a live Chief turn follows the read.
        let Some(links) = &links else {
            return TurnSignal::Lost;
        };
        let Some(client) = next_client(|within| links.recv_timeout(within).ok()) else {
            return unknown();
        };
        reading = true;
        answer = client.start(
            "_acpmux/wait",
            json!({"until":["promptOutcome"],"sessionId":session,"promptId":prompt_id}),
        );
    }
}

fn next_client(mut receive: impl FnMut(Duration) -> Option<Link>) -> Option<Arc<RpcClient>> {
    use crate::acpmux_daemon::ACTIVE_LINK_WAIT;
    let mut until = Instant::now() + ACTIVE_LINK_WAIT;
    loop {
        let left = until.saturating_duration_since(Instant::now());
        match receive(left)? {
            Link::Down(started) => until = started + ACTIVE_LINK_WAIT,
            Link::Ready(next) => {
                if let Some(client) = next.upgrade().filter(|c| !c.is_closed()) {
                    return Some(client);
                }
            }
        }
    }
}

fn confirmed(value: &Value, prompt_id: &str) -> bool {
    let meta = value.pointer("/_meta/acpmux");
    !meta
        .and_then(|m| m.get("promptId"))
        .is_some_and(|p| p != prompt_id)
        && meta.and_then(|m| m.get("status")).and_then(Value::as_str) != Some("interrupted")
        && value
            .get("stopReason")
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::acpmux_daemon::ACTIVE_HANDOFF_WAIT;

    #[test]
    fn last_discovery_poll_still_leaves_time_to_subscribe() {
        // Model the link thread finding the socket on the final poll.
        // The prompt must still wait for initialize and watch. A delayed
        // consumer must not start another full discovery window either.
        let mut down = Some(Instant::now() - ACTIVE_HANDOFF_WAIT);
        let mut setup = Duration::ZERO;
        let result = next_client(|left| {
            if let Some(started) = down.take() {
                return Some(Link::Down(started));
            }
            setup = left;
            None
        });
        assert!(result.is_none());
        assert!(!setup.is_zero() && setup < ACTIVE_HANDOFF_WAIT, "{setup:?}");
    }
}
