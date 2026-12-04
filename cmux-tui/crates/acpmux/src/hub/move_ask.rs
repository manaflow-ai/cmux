//! Part of `Hub`; see `hub/mod.rs`. A chat move only the person may make is asked of them, never
//! refused bare (Leo, 2026-12-03: "but i didnt see an approval dialogue").
//!
//! `_acpmux/chat_move` (`server/auto_gate.rs`) opens the ask in the book ([`MoveAsks`], one per
//! chat: an agent that asks again gets the same ask) and raises a card on the chat itself through
//! the permission path every agent question uses, as the folder-trust card does
//! (`trust_wait.rs`): the chat shows it, the sidebar row its "Needs your input" mark, and the app
//! notifies for it like any question waiting on the person, with or without the chat's tab open.
//! Only a person answers it ([`questions::person_card`]): never a policy, full access, a parent
//! agent or a remote browser. The card is not tied to the agent's turn: the agent is told
//! "asked; approve in cmux (ask ID)" and may end its turn while the card stays up.
//!
//! Move makes the move as the person's (`auto_gate::make_move`); Not now, a withdrawn card or no
//! answer in [`WAIT`] leaves the chat where it is. A caller that passed `wait` gets the outcome.

use std::collections::HashMap;
use std::sync::Mutex as StdMutex;
use std::time::Duration;

use super::*;
use crate::chat_place::{MoveAsk, MoveAsks, Place};

/// How long a move ask stays up before it is withdrawn.
// timeout: past it the card goes and the chat stays where it is; the agent may ask again.
pub(crate) const WAIT: Duration = Duration::from_secs(30 * 60);

/// The open move asks, and each one's outcome for callers that wait on it.
#[derive(Default)]
pub(crate) struct MoveAskBook {
    asks: StdMutex<MoveAsks>,
    outcomes: StdMutex<HashMap<String, tokio::sync::watch::Sender<Option<Value>>>>,
}

/// What a caller of `_acpmux/chat_move` gets for an ask: the ask, whether this call opened it
/// (and so raises its card), and the ask's outcome once the person answered.
pub(crate) struct Opened {
    pub ask: MoveAsk,
    pub fresh: bool,
    pub outcome: tokio::sync::watch::Receiver<Option<Value>>,
}

/// Where a place is, in the card's words.
fn words(place: Place) -> &'static str {
    match place {
        Place::Local => "this Mac",
        Place::Cloud => "Cloud",
        Place::Auto => "AutoCloud",
    }
}

/// The card's request: `toolCall._meta.acpmux.moveAsk` marks it as the person's alone
/// (`questions::person_card`), `question` (harness `acp`) is what the chat draws.
pub(crate) fn card(ask: &MoveAsk) -> Value {
    let to = words(ask.to);
    let reason = ask.reason.trim();
    let prompt = if reason.is_empty() {
        format!("The agent asks to move this chat to {to}.")
    } else {
        format!("The agent asks to move this chat to {to}: {reason}")
    };
    json!({
        "toolCall": {
            "toolCallId": format!("move-ask-{}", ask.id),
            "title": format!("Move this chat to {to}?"),
            "kind": "other",
            "status": "pending",
            "_meta": {"acpmux": {
                "moveAsk": ask.to_json(),
                "question": {
                    "harness": "acp",
                    "agent": "cmux",
                    "items": [{
                        "id": "q0",
                        "header": "Move chat",
                        "prompt": prompt,
                        "options": [
                            {"id": "move", "label": format!("Move to {to}")},
                            {"id": "not_now", "label": "Not now"},
                        ],
                        "multiSelect": false,
                        "allowsOther": false,
                    }],
                },
            }},
        },
        "options": [
            {"optionId": "move", "name": format!("Move to {to}"), "kind": "allow_once"},
            {"optionId": "not_now", "name": "Not now", "kind": "reject_once"},
        ],
    })
}

/// Whether the person's answer to the card is Move.
pub(crate) fn approved(outcome: &Value) -> bool {
    outcome.pointer("/outcome/optionId").and_then(Value::as_str) == Some("move")
}

impl Hub {
    /// Opens the ask for `session` to `to`, or joins the one open for that place.
    pub(crate) fn move_ask_open(
        &self,
        session: &str,
        from: Place,
        to: Place,
        why: &'static str,
        reason: &str,
    ) -> Opened {
        let (ask, fresh) = self
            .move_asks
            .asks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .raise(session, from, to, why, reason);
        let mut outcomes = self.move_asks.outcomes.lock().unwrap_or_else(|e| e.into_inner());
        let outcome = match outcomes.get(&ask.id) {
            Some(tx) if !fresh => tx.subscribe(),
            _ => {
                let (tx, rx) = tokio::sync::watch::channel(None);
                outcomes.insert(ask.id.clone(), tx);
                rx
            }
        };
        Opened { ask, fresh, outcome }
    }

    /// Raises the ask's card on `session` and waits for the person: true for Move.
    pub(crate) async fn move_ask_card(
        self: &Arc<Self>,
        session: &Arc<Session>,
        ask: &MoveAsk,
    ) -> bool {
        let epoch = session.permission_epoch.load(std::sync::atomic::Ordering::SeqCst);
        let answer =
            tokio::time::timeout(WAIT, self.handle_permission(session, card(ask), epoch, None));
        let yes = matches!(answer.await, Ok(outcome) if approved(&outcome));
        if !yes {
            tracing::info!(session = %session.id, ask = %ask.id, "chat move ask: not moved");
        }
        yes
    }

    /// The ask `id` ended with `outcome` (the move's answer, or `{status: "declined"}`): it
    /// closes, and every caller waiting on it gets the outcome.
    pub(crate) fn move_ask_settle(&self, id: &str, outcome: Value) {
        self.move_asks.asks.lock().unwrap_or_else(|e| e.into_inner()).answer(id);
        if let Some(tx) =
            self.move_asks.outcomes.lock().unwrap_or_else(|e| e.into_inner()).remove(id)
        {
            let _ = tx.send(Some(outcome));
        }
    }

    /// Every open move ask (`_acpmux/chat_move` with `asks`).
    pub(crate) fn move_asks_open(&self) -> Vec<MoveAsk> {
        self.move_asks.asks.lock().unwrap_or_else(|e| e.into_inner()).list()
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "move_ask_tests.rs"]
mod tests;
