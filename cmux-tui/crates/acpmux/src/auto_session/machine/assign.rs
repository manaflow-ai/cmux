//! The machine's assignments: what the store asks this Cloud machine to do with a chat.
//!
//! The daemon holds one request open at the store (at most 25 s) and asks again as soon as it
//! returns, so an assignment arrives when it is made, also right after a start or a resume.
//!
//! The reader only reads. Each assignment it reads is told to the holder loop
//! (`HolderHandle::assigned`), which does the work in the chat's own order
//! (`runtime/run.rs` `assigned`): import the chat, take its inbox (`runtime/inbox.rs`), ack the
//! assignment, renew at work. So one place imports, drains and acks.
//!
//! - `takeover`: the chat's copy becomes a chat here and goes on with its work.
//! - `create`: a chat started with no laptop; its first message is in its inbox.
//! - `deliver`: messages for a chat that is here.
//!
//! An assignment stays at the store until it is acked, so the reader reads it again while its
//! work runs. A repeat changes nothing in the loop, and the reader asks less often for as long
//! as a round brings only repeats.
//!
//! A resume of this machine (a paused machine started again, `Hub::subscribe_resumes`) ends
//! whatever the reader was doing: an ask held across the pause, or the wait after a failed ask
//! (the agent and the store are often not answering yet around a pause). It asks again at once,
//! so a chat moved to a machine that was just resumed is read when it is assigned, not a backoff
//! later. Failures back off to 2 s at most for their first minute, then to a minute.

use std::sync::Arc;
use std::time::{Duration, Instant};

use cmux_auto_session::AutoCloud;
use cmux_auto_session::consts::WAIT_MAX_MS;
use cmux_auto_session::wire::Assignment;
use tokio::sync::watch;

/// The shortest time between two asks that had nothing to do: a wait that comes back empty at
/// once (a resume, a store that does not hold) does not spin.
const ROUND_MIN: Duration = Duration::from_secs(1);
/// The shortest time before asking again when every assignment read was told before: the
/// store answers an assignment at once until it is acked, and its work may take a while.
const REPEAT_MIN: Duration = Duration::from_secs(5);
/// After a failure the next ask waits this long, doubling up to [`BACKOFF_FAST`] for the first
/// [`FAST_FOR`] of failures in a row, then up to [`BACKOFF_MAX`]. A failure is most often the
/// agent or the store not answering yet around a pause or a start, and every second of backoff
/// after they answer again is a second the person's tree is not on the machine; a machine whose
/// agent stays down for long still asks only once a minute.
const BACKOFF_MIN: Duration = Duration::from_secs(1);
const BACKOFF_FAST: Duration = Duration::from_secs(2);
const BACKOFF_MAX: Duration = Duration::from_secs(60);
const FAST_FOR: Duration = Duration::from_secs(60);

/// Told of each assignment the reader reads.
type Tell = Box<dyn Fn(&Assignment) + Send + Sync>;

/// One assignment as the reader remembers it: the chat, its epoch and what was asked.
type Told = (String, u64, &'static str);

/// How one round of the reader ended.
enum Round {
    /// Something read was told for the first time, or nothing was assigned.
    Done,
    /// Everything read was told before and is still not acked.
    Repeat,
    Failed,
}

/// This machine's reader of its assignments.
pub struct Machine<C> {
    cloud: Arc<C>,
    /// Who does an assignment's work: the holder loop.
    tell: Tell,
}

impl<C: AutoCloud + 'static> Machine<C> {
    /// A reader over `cloud`, this machine's transport. `tell` gets each assignment and does
    /// its work (the holder loop: it imports, drains and acks in the chat's own order). An
    /// assignment is told again each time the store answers it, until it is acked.
    pub fn telling(
        cloud: Arc<C>,
        tell: impl Fn(&Assignment) + Send + Sync + 'static,
    ) -> Arc<Machine<C>> {
        Arc::new(Machine { cloud, tell: Box::new(tell) })
    }

    /// Asks for assignments and tells them, for as long as the daemon runs.
    pub async fn run(self: Arc<Self>) {
        let (_never, resumes) = watch::channel(0);
        self.run_waking(resumes).await
    }

    /// [`run`](Self::run), and each change of `resumes` (this machine resumed) ends the ask in
    /// flight or the wait after one and asks again at once, with the backoff back at its least.
    pub async fn run_waking(self: Arc<Self>, mut resumes: watch::Receiver<u64>) {
        let mut backoff = BACKOFF_MIN;
        // When the failures in a row began, while they go on.
        let mut failing_since: Option<Instant> = None;
        let mut told: Vec<Told> = Vec::new();
        loop {
            let asked = Instant::now();
            let read = tokio::select! {
                read = self.cloud.assignments(WAIT_MAX_MS) => read,
                Ok(()) = resumes.changed() => {
                    tracing::info!("auto mode: resumed, asking for assignments again");
                    (backoff, failing_since) = (BACKOFF_MIN, None);
                    continue;
                }
            };
            let round = match read {
                Ok(assignments) => {
                    if !assignments.is_empty() {
                        tracing::info!(
                            count = assignments.len(),
                            ms = asked.elapsed().as_millis() as u64,
                            "auto mode: assignments read"
                        );
                    }
                    tell_all(&self.tell, &assignments, &mut told)
                }
                Err(error) => {
                    // The first failure of a streak is worth a line; the rest repeat it.
                    if failing_since.is_none() {
                        tracing::info!("auto mode: assignments were not read: {error}");
                    } else {
                        tracing::debug!("auto mode: assignments were not read: {error}");
                    }
                    Round::Failed
                }
            };
            // A timer, not a poll: the store holds the next ask until there is news.
            let floor = match round {
                Round::Done => ROUND_MIN,
                Round::Repeat => REPEAT_MIN,
                Round::Failed => backoff,
            };
            match round {
                Round::Failed => {
                    let since = *failing_since.get_or_insert(asked);
                    backoff = next_backoff(backoff, since.elapsed());
                }
                Round::Done | Round::Repeat => {
                    if let Some(since) = failing_since.take() {
                        tracing::info!(
                            ms = since.elapsed().as_millis() as u64,
                            "auto mode: assignments read again after failures"
                        );
                    }
                    backoff = BACKOFF_MIN;
                }
            }
            if wait_or_resume(floor.saturating_sub(asked.elapsed()), &mut resumes).await {
                tracing::info!("auto mode: resumed, asking for assignments again");
                (backoff, failing_since) = (BACKOFF_MIN, None);
            }
        }
    }
}

/// Waits `wait`, or less if this machine resumes meanwhile (`resumes` changes): true then.
async fn wait_or_resume(wait: Duration, resumes: &mut watch::Receiver<u64>) -> bool {
    tokio::select! {
        () = tokio::time::sleep(wait) => false,
        Ok(()) = resumes.changed() => true,
    }
}

/// The wait after the next failure, after `backoff`, with failures in a row for `failing`.
fn next_backoff(backoff: Duration, failing: Duration) -> Duration {
    let cap = if failing < FAST_FOR { BACKOFF_FAST } else { BACKOFF_MAX };
    (backoff * 2).min(cap)
}

#[cfg(test)]
#[path = "assign_tests.rs"]
mod tests;

/// Tells each of `assignments`, and keeps in `told` what this round read.
fn tell_all(tell: &Tell, assignments: &[Assignment], told: &mut Vec<Told>) -> Round {
    let now: Vec<Told> = assignments
        .iter()
        .map(|assignment| {
            let view = &assignment.session;
            (view.id.clone(), view.epoch, assignment.kind.as_str())
        })
        .collect();
    for assignment in assignments {
        tell(assignment);
    }
    let repeat = !now.is_empty() && now.iter().all(|one| told.contains(one));
    *told = now;
    if repeat { Round::Repeat } else { Round::Done }
}
