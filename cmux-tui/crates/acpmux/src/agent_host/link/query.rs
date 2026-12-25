//! Read a host progress barrier or request a conditional yield.

use super::*;

impl Link {
    /// The translator's state inside the host, or [`HostTimeout`] after
    /// [`QUERY_BUDGET`].
    pub async fn query(&self) -> Result<QueryReply> {
        self.query_within(QUERY_BUDGET).await
    }

    /// [`Link::query`] with the deadline given by the caller.
    pub async fn query_within(&self, budget: std::time::Duration) -> Result<QueryReply> {
        self.conditional_query(None, budget).await
    }

    /// A negative or missing acknowledgement is never permission to
    /// retry with an unconditional cancel.
    pub async fn interrupt_text(
        &self,
        session_id: String,
        turn_id: String,
        through: u64,
        budget: std::time::Duration,
    ) -> Result<bool> {
        let Some(deadline_ns) = TextInterrupt::now_ns()
            .and_then(|now| now.checked_add(u64::try_from(budget.as_nanos()).ok()?))
        else {
            return Ok(false);
        };
        let check = TextInterrupt { session_id, turn_id, through, deadline_ns };
        Ok(self.conditional_query(Some(check), budget).await?.interrupted == Some(true))
    }

    async fn conditional_query(
        &self,
        interrupt_text: Option<TextInterrupt>,
        budget: std::time::Duration,
    ) -> Result<QueryReply> {
        let id = self.next_query.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let (tx, rx) = oneshot::channel();
        self.queries.lock_or_recover().insert(id, tx);
        let check = interrupt_text.is_some();
        let frame = ControllerFrame::Query { id, interrupt_text };
        // Never leave a conditional cancel waiting to enter a congested writer.
        let send = if check {
            self.tx
                .try_send((frame, None, None))
                .map_err(|_| anyhow!("agent host writer unavailable"))
        } else {
            self.send(frame).await
        };
        if let Err(e) = send {
            self.queries.lock_or_recover().remove(&id);
            return Err(e);
        }
        match within("query", budget, rx).await {
            Ok(reply) => reply.map_err(|_| anyhow!("agent host closed before it answered")),
            Err(timeout) => {
                self.queries.lock_or_recover().remove(&id);
                Err(timeout.into())
            }
        }
    }

    /// A query with no deadline: the receiver gets the host's answer, or an error once this link's
    /// reader ends (it drops every query still open). For a caller that stops waiting at its own
    /// budget but still takes the answer when it comes (`ChildAgent::host_kind`).
    pub async fn query_answer(&self) -> Result<oneshot::Receiver<QueryReply>> {
        let id = self.next_query.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let (tx, rx) = oneshot::channel();
        self.queries.lock_or_recover().insert(id, tx);
        // A reader that already ended cleared the map before this insert and drops no more.
        if self.is_closed() {
            self.queries.lock_or_recover().remove(&id);
            return Err(anyhow!("agent host connection closed"));
        }
        if let Err(e) = self.send(ControllerFrame::Query { id, interrupt_text: None }).await {
            self.queries.lock_or_recover().remove(&id);
            return Err(e);
        }
        Ok(rx)
    }

    /// The last entry the host numbered before it answers a query sent now. The host handles this
    /// link's frames in order, the `Resume` sent at connect before this query, and sends its own in
    /// order: every entry it numbered before it handled that `Resume` (its hello's `last_h`, and
    /// any it numbered after the hello) reached this link before the answer. Once a reader logged
    /// through it, all the host kept as this link resumed is in the log (review 3 of #26057).
    pub async fn replay_end_within(&self, budget: std::time::Duration) -> Result<u64> {
        self.query_within(budget).await?;
        Ok(self.highest.load(std::sync::atomic::Ordering::SeqCst))
    }
}
