//! The answers that arrive with nobody waiting for them, and the claimer of a prompt's.
use super::*;

/// Answers that came with no waiter (a replayed answer to a request of the previous daemon):
/// `await_response` takes them by id. A prompt's answer (one with a `stopReason`) goes to the
/// claimer instead, when one waits: the turn it ended was settled `outcome_unknown` while its
/// agent still ran it (`await_unclaimed_prompt_answer`).
#[derive(Default)]
pub(super) struct Orphans {
    queue: std::collections::VecDeque<(String, Result<Value, RpcError>)>,
    claimer: Option<oneshot::Sender<Value>>,
}

fn is_prompt_answer(answer: &Result<Value, RpcError>) -> bool {
    matches!(answer, Ok(v) if v.get("stopReason").is_some())
}

impl Orphans {
    pub(super) fn push(&mut self, id: &Id, answer: Result<Value, RpcError>) {
        if is_prompt_answer(&answer)
            && let Some(tx) = self.claimer.take()
            && let Ok(v) = &answer
        {
            let _ = tx.send(v.clone());
            return;
        }
        if self.queue.len() >= ORPHAN_ANSWERS {
            self.queue.pop_front();
        }
        self.queue.push_back((key(id), answer));
    }

    pub(super) fn take(&mut self, key: &str) -> Option<Result<Value, RpcError>> {
        let at = self.queue.iter().position(|(k, _)| k == key)?;
        self.queue.remove(at).map(|(_, answer)| answer)
    }

    /// `tx` gets the next prompt answer: one kept already, else the next to come.
    pub(super) fn claim(&mut self, tx: oneshot::Sender<Value>) {
        let at = self.queue.iter().position(|(_, a)| is_prompt_answer(a));
        match at.and_then(|i| self.queue.remove(i)) {
            Some((_, Ok(answer))) => {
                let _ = tx.send(answer);
            }
            _ => self.claimer = Some(tx),
        }
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.queue.len()
    }
}
