//! Keep a Chief turn's original waiter, including the stream it publishes to
//! Home. A service restart changes which daemon can answer. Only the original
//! request contains input. Every replacement gets a read for the same prompt.

use super::{Acpmux, DAEMON_RESTARTING, RpcClient, RpcError, TurnRoute, TurnSignal};
use serde_json::{Value, json};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Weak};
use std::time::Instant;

pub(crate) const UNCONFIRMED: &str = "I lost the connection and couldn’t confirm whether the work finished. I haven’t repeated it. Send “continue” to check the result and pick up where I left off.";

type Answer = Receiver<Result<Value, RpcError>>;
type Link = Option<Weak<RpcClient>>;

impl Acpmux {
    /// The request waiter receives the same disconnect from the RPC reader.
    /// Keep the stream route only while that waiter can follow this prompt.
    pub(super) fn link_down(&self) {
        self.turns
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .retain(|_, route| {
                if route
                    .follow
                    .as_ref()
                    .is_some_and(|tx| tx.send(None).is_ok())
                {
                    return true;
                }
                let _ = route.tx.send(TurnSignal::Lost);
                false
            });
    }

    /// Publish only a fully initialized, watched client. Serialize registration
    /// with this snapshot so a new prompt never waits on its own connection.
    pub(super) fn link_up(&self, client: Arc<RpcClient>) {
        let routes = self
            .turns
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let next = Arc::downgrade(&client);
        *self
            .client
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(client);
        for route in routes.values() {
            if let Some(tx) = &route.follow {
                let _ = tx.send(Some(next.clone()));
            }
        }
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
        let client = {
            let mut routes = self
                .turns
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let client = self.client()?;
            routes.insert(
                session.to_owned(),
                TurnRoute {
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
        let session = session.to_owned();
        let prompt_id = prompt_id.to_owned();
        std::thread::Builder::new()
            .name("acpmux-prompt".into())
            .spawn(move || {
                let done = outcome(
                    answer,
                    &signals,
                    &session,
                    &prompt_id,
                    follow.then_some(links),
                );
                let _ = signals.send(done);
            })
            .map_err(|e| e.to_string())?;
        Ok(())
    }
}

fn outcome(
    mut answer: Answer,
    signals: &Sender<TurnSignal>,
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
        let until = Instant::now() + crate::acpmux_daemon::HANDOFF_WAIT;
        let client = loop {
            match links.recv_timeout(until.saturating_duration_since(Instant::now())) {
                Ok(Some(next)) => {
                    if let Some(client) = next.upgrade().filter(|c| !c.is_closed()) {
                        break client;
                    }
                }
                Ok(None) => {}
                Err(_) => return unknown(),
            }
        };
        // The last event might already have arrived on the replacement.
        // The normal fold resumes from its cursor, including partial text.
        if signals.send(TurnSignal::Noted).is_err() {
            return unknown();
        }
        reading = true;
        answer = client.start(
            "_acpmux/wait",
            json!({"until":["promptOutcome"],"sessionId":session,"promptId":prompt_id}),
        );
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
