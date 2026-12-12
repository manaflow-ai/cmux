//! Signing in enrolls this machine; signing out leaves only the join signing in made
//! (`cli/cloud_join/enroll.rs`). The app only says who is signed in now:
//! `_acpmux/machine_signed_in {userId|null, previous?, accessToken?, hub?, buildTag?}` ->
//! `{accepted, recorded?, leave, enroll}`. This daemon decides the rest:
//!
//! - The account signing out (or switched away from) is recorded at once, durably
//!   (`record_leave_intent`), before the reply and before anything waits: never queued behind an
//!   earlier change's enroll or its retry wait, which the app may not outlive.
//! - Then, one change after another: the leave (`leave_if_auto`, only that account's sign-in
//!   join), then the enroll for the person signed in, tried again while the hub does not answer:
//!   first [`RETRY_WAIT`] later, each wait after doubling up to [`RETRY_WAIT_MAX`], at most
//!   [`ENROLL_ATTEMPTS`] enrolls (about half an hour). A hub that misses one or two calls at a
//!   machine's start (pair-e2e run 48698467284 attempt 2: neither Mac joined in 422 s while both
//!   apps were signed in) no longer leaves the machine out until the app reconnects. A change
//!   while a retry waits ends the wait; a retry goes only while that person is still signed in.
//! - The first change this daemon sees decides with no history: signed out leaves as `previous`
//!   (the app's account before, if it knew one; else acpmux leaves as the accounts it recorded),
//!   and signed in only enrolls (an enroll that finds the last person's sign-in join finishes
//!   that leave itself). The same person again changes nothing, unless that person's enroll is
//!   not done: a report with no access token (signing in publishes the person before its token
//!   can be read), or an enroll the hub did not answer [`ENROLL_ATTEMPTS`] times. Then the same
//!   person with a token enrolls (after the work queued before it); none goes twice for one
//!   sign-in once one answered. The same person with a token while that person's enroll waits to
//!   retry hands the retry the new token, and the retry goes at once.
//!
//! The app sends the signed-in person again whenever its acpmux connection comes back, taken or
//! not: a daemon that restarted lost the enroll it took (the token is never on disk), and the
//! resend, with a token, enrolls again. A daemon that did not restart changes nothing.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::{Notify, watch};
use zeroize::Zeroizing;

use super::Conn;
use crate::cloud_join::{EnrollOutcome, EnrollRequest};
use crate::hub::Hub;
use crate::no_panic::LockExt;
use crate::rpc::RpcError;

/// The wait before an enroll the hub did not answer goes again; each later wait doubles.
pub(crate) const RETRY_WAIT: Duration = Duration::from_secs(30);
/// The longest wait between two enrolls of one sign-in: 4 x [`RETRY_WAIT`].
pub(crate) const RETRY_WAIT_MAX: Duration = Duration::from_secs(120);
/// The enrolls one sign-in makes while the hub does not answer: with [`RETRY_WAIT`] 30 s, the last
/// goes 1650 s (27.5 min) after the first.
pub(crate) const ENROLL_ATTEMPTS: u32 = 16;
const _: () = assert!(RETRY_WAIT_MAX.as_secs() == 4 * RETRY_WAIT.as_secs());

/// The wait before retry `retry` (1 is the first) of an enroll, `base` the first wait: doubling
/// from `base`, never above 4 x `base`.
pub(crate) fn retry_wait(base: Duration, retry: u32) -> Duration {
    let doublings = retry.saturating_sub(1).min(2);
    base.saturating_mul(1 << doublings)
}

type Boxed<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// What a change does: the daemon's join (tests put their own).
pub(crate) trait Port: Send + Sync + 'static {
    /// Records durably that `account` signs out; false when it was not recorded.
    fn record(&self, account: String) -> Boxed<'_, bool>;
    /// Leaves only a join signing in made for `account` (none: the accounts recorded).
    fn leave(&self, account: Option<String>) -> Boxed<'_, ()>;
    /// Enrolls this machine for `user`.
    fn enroll(&self, user: String, access: Zeroizing<String>) -> Boxed<'_, EnrollOutcome>;
}

/// The signed-in person the app reports.
pub(crate) struct Change {
    /// Signed in now; None signed out.
    pub user_id: Option<String>,
    /// Who the app last reported before this, if it knew one.
    pub previous: Option<String>,
    /// The access token an enroll mints with; only with `user_id`.
    pub access: Option<Zeroizing<String>>,
}

/// What a change started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Accepted {
    /// Whether the account signing out was recorded; None when none signs out.
    pub recorded: Option<bool>,
    pub leave: bool,
    pub enroll: bool,
}

#[derive(Default)]
struct State {
    /// Whether a change was seen since this daemon started.
    decided: bool,
    current: Option<String>,
    /// Counts the changes of the signed-in person: one sign-in's enrolls carry its number.
    session: u64,
    /// The sign-in whose enroll got an answer (anything but `Unavailable`): no enroll goes again
    /// for it. Any other sign-in's enroll is not done yet.
    enrolled: Option<u64>,
    /// The sign-in whose enroll with a token is queued or running: the same person again, with a
    /// token, waits for it rather than queueing another.
    in_flight: Option<u64>,
    /// The newest access token the app sent for sign-in `session`: an enroll's retry mints with it,
    /// never with one a resend has since replaced (a token can expire within the retries).
    access: Option<Zeroizing<String>>,
    /// The last change's work: done once it holds true (or its task is gone).
    last: Option<watch::Receiver<bool>>,
}

/// The signed-in person as this daemon follows it, and its changes' work in order.
pub(crate) struct Follow {
    state: Mutex<State>,
    /// Woken on every change: an enroll's retry wait ends.
    changed: Notify,
    retry_wait: Duration,
}

/// This daemon's [`Follow`].
static FOLLOW: OnceLock<Arc<Follow>> = OnceLock::new();

/// Resolves once the work `done` tracks has ended.
async fn ended(done: Option<watch::Receiver<bool>>) {
    if let Some(mut done) = done {
        let _ = done.wait_for(|done| *done).await;
    }
}

impl Follow {
    pub(crate) fn new(retry_wait: Duration) -> Self {
        Self { state: Mutex::new(State::default()), changed: Notify::new(), retry_wait }
    }

    /// Whether sign-in `session` is still the signed-in person's and its enroll is not done.
    fn needs_enroll(&self, session: u64) -> bool {
        let state = self.state.lock_or_recover();
        state.session == session && state.current.is_some() && state.enrolled != Some(session)
    }

    /// Whether sign-in `session`'s enroll got an answer.
    fn enrolled(&self, session: u64) -> bool {
        self.state.lock_or_recover().enrolled == Some(session)
    }

    /// Sign-in `session`'s enroll got an answer.
    fn enroll_done(&self, session: u64) {
        let mut state = self.state.lock_or_recover();
        if state.session == session {
            state.enrolled = Some(session);
        }
    }

    /// The newest access token of sign-in `session`, when it is still the signed-in person's.
    fn access(&self, session: u64) -> Option<Zeroizing<String>> {
        let state = self.state.lock_or_recover();
        (state.session == session).then(|| state.access.clone()).flatten()
    }

    /// Sign-in `session`'s queued enroll ended, answered or not.
    fn enroll_ended(&self, session: u64) {
        let mut state = self.state.lock_or_recover();
        if state.in_flight == Some(session) {
            state.in_flight = None;
        }
    }

    /// Waits for every change so far (tests).
    #[cfg(test)]
    pub(crate) async fn settled(&self) {
        let last = self.state.lock_or_recover().last.clone();
        ended(last).await;
    }

    /// Takes `change`: records the account signing out now, then queues its leave and enroll on
    /// `scope` after the changes before it.
    pub(crate) async fn change(
        self: &Arc<Self>,
        scope: &cmux_scope::Scope,
        port: Arc<dyn Port>,
        change: Change,
    ) -> Accepted {
        let Change { user_id, previous, access } = change;
        let (leave, leaving, before, done, session) = {
            let mut state = self.state.lock_or_recover();
            if state.decided && state.current == user_id {
                // The same person again: only an enroll not done yet goes, now with a token.
                let session = state.session;
                let (Some(user), Some(access)) = (user_id, access) else {
                    return Accepted { recorded: None, leave: false, enroll: false };
                };
                if state.enrolled == Some(session) {
                    return Accepted { recorded: None, leave: false, enroll: false };
                }
                if state.in_flight == Some(session) {
                    // That enroll's next retry mints with this token, and goes now.
                    state.access = Some(access);
                    drop(state);
                    self.changed.notify_waiters();
                    return Accepted { recorded: None, leave: false, enroll: false };
                }
                state.access = Some(access.clone());
                state.in_flight = Some(session);
                let (done, watching) = watch::channel(false);
                let before = state.last.replace(watching);
                drop(state);
                // An enroll waiting to retry goes now, with this token queued behind it.
                self.changed.notify_waiters();
                self.spawn_enroll(scope, port, before, done, session, None, user, access);
                return Accepted { recorded: None, leave: false, enroll: true };
            }
            let leave = if state.decided { state.current.is_some() } else { user_id.is_none() };
            let leaving = if state.decided {
                state.current.clone()
            } else {
                previous.filter(|previous| Some(previous) != user_id.as_ref())
            };
            state.decided = true;
            state.current = user_id.clone();
            state.session += 1;
            state.in_flight = (user_id.is_some() && access.is_some()).then_some(state.session);
            state.access = user_id.is_some().then(|| access.clone()).flatten();
            let (done, watching) = watch::channel(false);
            let before = state.last.replace(watching);
            (leave, leaving, before, done, state.session)
        };
        // An enroll waiting to retry for the last person stops waiting.
        self.changed.notify_waiters();
        let recorded = match leaving.clone() {
            Some(account) => Some(port.record(account).await),
            None => None,
        };
        let enroll = user_id.is_some() && access.is_some();
        let leave_asked = leave;
        let leave = leave.then_some(leaving);
        match (user_id, access) {
            (Some(user), Some(access)) => {
                self.spawn_enroll(scope, port, before, done, session, leave, user, access);
            }
            _ => {
                // At most one leave, bounded by the hub client's deadlines; ends with it, or
                // with the daemon's scope.
                let _task = scope.spawn_named("machine-signed-in", async move {
                    ended(before).await;
                    if let Some(leaving) = leave {
                        port.leave(leaving).await;
                    }
                    let _ = done.send(true);
                });
            }
        }
        Accepted { recorded, leave: leave_asked, enroll }
    }

    /// Queues, after `before`: the `leave` (the account it names), then sign-in `session`'s enroll
    /// for `user`, unless that enroll is done by then.
    fn spawn_enroll(
        self: &Arc<Self>,
        scope: &cmux_scope::Scope,
        port: Arc<dyn Port>,
        before: Option<watch::Receiver<bool>>,
        done: watch::Sender<bool>,
        session: u64,
        leave: Option<Option<String>>,
        user: String,
        access: Zeroizing<String>,
    ) {
        let follow = Arc::clone(self);
        // At most one leave and ENROLL_ATTEMPTS enrolls, each bounded by the hub client's
        // deadlines, and their retry waits; ends with them, or with the daemon's scope.
        let _task = scope.spawn_named("machine-signed-in", async move {
            ended(before).await;
            if let Some(leaving) = leave {
                port.leave(leaving).await;
            }
            follow.enroll(port.as_ref(), session, user, access).await;
            follow.enroll_ended(session);
            let _ = done.send(true);
        });
    }

    /// Sign-in `session`'s enroll for `user` unless one was answered, again after each
    /// [`retry_wait`] while the hub does not answer, at most [`ENROLL_ATTEMPTS`] times, while it is
    /// still the signed-in person's.
    async fn enroll(&self, port: &dyn Port, session: u64, user: String, access: Zeroizing<String>) {
        for attempt in 0..ENROLL_ATTEMPTS {
            if attempt > 0 {
                let changed = self.changed.notified();
                tokio::pin!(changed);
                changed.as_mut().enable();
                if !self.needs_enroll(session) {
                    return;
                }
                tokio::select! {
                    () = tokio::time::sleep(retry_wait(self.retry_wait, attempt)) => {}
                    () = &mut changed => {}
                }
                if !self.needs_enroll(session) {
                    return;
                }
            }
            if self.enrolled(session) {
                return;
            }
            let access = self.access(session).unwrap_or_else(|| access.clone());
            let outcome = port.enroll(user.clone(), access).await;
            tracing::info!(?outcome, attempt, "sign-in enroll");
            if outcome != EnrollOutcome::Unavailable {
                self.enroll_done(session);
                return;
            }
        }
    }
}

/// The daemon's join, for one change's hub and build tag.
struct Daemon {
    hub: Arc<Hub>,
    request: EnrollRequest,
}

impl Port for Daemon {
    fn record(&self, account: String) -> Boxed<'_, bool> {
        Box::pin(async move {
            // Signed out now: this change is the newest the app sent.
            let recorded = crate::cloud_join::record_leave_intent(&account, None).await;
            if let Err(e) = &recorded {
                tracing::info!("sign-out: the account was not recorded: {e:#}");
            }
            recorded.is_ok_and(|recorded| recorded)
        })
    }

    fn leave(&self, account: Option<String>) -> Boxed<'_, ()> {
        Box::pin(async move {
            let leave = crate::cloud_join::leave_if_auto(account.as_deref());
            super::machine_enroll::leave_transition(&self.hub, leave).await;
        })
    }

    fn enroll(&self, user: String, access: Zeroizing<String>) -> Boxed<'_, EnrollOutcome> {
        Box::pin(async move {
            let request = EnrollRequest { user_id: Some(user), ..self.request.clone() };
            let enroll = crate::cloud_join::enroll_self(request, access);
            let hub = &self.hub;
            super::machine_enroll::enroll_transition(hub, enroll, || {
                super::machine_enroll::relay_on_disk(hub)
            })
            .await
            .0
        })
    }
}

/// `_acpmux/machine_signed_in`: the app's signed-in person changed (see the module doc).
pub(super) async fn signed_in(
    hub: &Arc<Hub>,
    conn: &Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    super::machine_enroll::local(conn, crate::rpc::method::MUX_MACHINE_SIGNED_IN)?;
    let text = |key: &str| {
        params.get(key).and_then(Value::as_str).map(str::trim).filter(|v| !v.is_empty())
    };
    let id = |key: &str| -> Result<Option<String>, RpcError> {
        text(key)
            .map(|value| {
                crate::cloud_join::safe_id(value)
                    .ok_or_else(|| RpcError::invalid_params(format!("{key} is malformed")))
            })
            .transpose()
    };
    let change = Change {
        user_id: id("userId")?,
        previous: id("previous")?,
        access: text("accessToken").map(|token| Zeroizing::new(token.to_owned())),
    };
    let request = EnrollRequest {
        hub: text("hub").map(str::to_owned),
        user_id: None,
        build_tag: text("buildTag").map(str::to_owned),
    };
    let port = Arc::new(Daemon { hub: Arc::clone(hub), request });
    let follow = FOLLOW.get_or_init(|| Arc::new(Follow::new(RETRY_WAIT)));
    let accepted = follow.change(&hub.scope, port, change).await;
    Ok(json!({
        "accepted": true,
        "recorded": accepted.recorded,
        "leave": accepted.leave,
        "enroll": accepted.enroll,
    }))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "sign_in_follow_tests.rs"]
mod tests;
