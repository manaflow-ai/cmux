//! Reconcile the sidebar's input indicator with actionable push requests.
//!
//! A watch snapshot can arrive after the permission event was emitted. Read
//! pending requests once per input transition, then use the live-event classifier
//! so recovery preserves actions and shares its permission-ID deduplication.

use std::collections::{HashMap, HashSet, VecDeque};
use std::time::{Duration, Instant};

use cmux_mobile_link::api::NotifyEvent;
use serde_json::{Value, json};

use crate::notify::Classifier;

/// A lookup that never answers in this long fails, as an error answer does: it is asked again
/// later (`LOOKUP_RETRY`), never by reading the watch list again.
const INFO_TIMEOUT: Duration = Duration::from_secs(10);
/// A failed lookup is asked again this long after, doubling each time, up to `LOOKUP_TRIES` asks
/// in all; then it waits for the chat's next change. A chat waiting on the person does not change
/// until they answer, so without a retry one passing failure lost its push for good.
const LOOKUP_RETRY: Duration = Duration::from_secs(30);
const LOOKUP_TRIES: u32 = 4;
/// A page of the watch list that never answers reconnects the watch too. A page is up
/// to acpmux's largest reply, and acpmux may hold it back while it paces list builds.
const PAGE_TIMEOUT: Duration = Duration::from_secs(60);
const SESSION_LIMIT: usize = 4096;

#[derive(Default)]
pub(crate) struct Waiting {
    next_id: u64,
    sessions: HashMap<String, (InputState, u64)>,
    requests: HashMap<u64, Pending>,
    queued: VecDeque<u64>,
    /// Failed lookups asked again at their `retry_at`: queued once it comes.
    delayed: Vec<u64>,
    active: Option<u64>,
    /// The `_acpmux/sessions` reading the watch list's next page, and when it is due; none
    /// once the list is whole.
    page: Option<u64>,
    page_deadline: Option<Instant>,
    /// The page cursors this watch list gave: one given twice would page it forever.
    cursors: HashSet<String>,
}

#[derive(Clone, PartialEq, Eq)]
struct InputState {
    since: Option<u64>,
    kind: Option<String>,
    count: u64,
}

struct Pending {
    session: String,
    state: InputState,
    deadline: Option<Instant>,
    /// Asks of this state's lookup that failed so far.
    failed: u32,
    /// A retry's time to be asked (`delayed`); none for a first ask.
    retry_at: Option<Instant>,
}

impl Pending {
    fn new(session: String, state: InputState) -> Self {
        Self { session, state, deadline: None, failed: 0, retry_at: None }
    }
}

impl Waiting {
    pub(crate) fn next_deadline(&self) -> Option<Instant> {
        let lookup = self.active.and_then(|id| self.requests.get(&id)?.deadline);
        // A retry can start only with no lookup out: while one is, its own deadline wakes us.
        let retry = if self.active.is_none() {
            self.delayed.iter().filter_map(|id| self.requests.get(id)?.retry_at).min()
        } else {
            None
        };
        lookup.into_iter().chain(retry).chain(self.page_deadline).min()
    }

    /// `next_deadline` came: a page of the list that never answered ends the watch (the next one
    /// reads the list from its start), but a lookup that never answered fails as an error answer
    /// does (`fail`), and a retry whose time came is sent.
    pub(crate) fn expire(&mut self, now: Instant) -> Result<Vec<Value>, String> {
        if self.page_deadline.is_some_and(|at| at <= now) {
            return Err("acpmux session page timed out".into());
        }
        if let Some(id) = self.active
            && self.requests.get(&id).and_then(|request| request.deadline).is_some_and(|at| at <= now)
            && let Some(request) = self.requests.remove(&id)
        {
            // Still in the server's slot until it answers; a late answer is no longer `active`.
            self.active = None;
            tracing::debug!(session = %request.session, "pending-input lookup timed out");
            self.fail(id, request, now);
        }
        Ok(self.start_next(now))
    }

    /// A lookup that failed or never answered, of the chat's current state: asked again later
    /// under a new id, with a deadline doubling from `LOOKUP_RETRY`, up to `LOOKUP_TRIES` asks.
    /// Then the state is kept, so only the chat's next change asks again. The watch and its list
    /// are never read again for it: that read the whole session list on every reconnect, and a
    /// chat whose lookup always failed (a slow or gone machine) did so every 30 s for as long as
    /// hostd ran (Leo's Mac, 2026-11-19: 10 GB from acpmux to hostd in a few hours).
    fn fail(&mut self, id: u64, request: Pending, now: Instant) {
        if self.sessions.get(&request.session) != Some(&(request.state.clone(), id)) {
            return;
        }
        let failed = request.failed + 1;
        if failed >= LOOKUP_TRIES {
            tracing::debug!(session = %request.session, failed, "pending-input lookup gave up");
            return;
        }
        let Some(next) = self.next_id.checked_add(1) else { return };
        let next = next.max(10);
        self.next_id = next;
        let retry_at = now + LOOKUP_RETRY * 2u32.pow(failed - 1);
        self.sessions.insert(request.session.clone(), (request.state.clone(), next));
        self.requests.insert(
            next,
            Pending { failed, retry_at: Some(retry_at), ..Pending::new(request.session, request.state) },
        );
        self.delayed.push(next);
    }

    /// Outgoing acpmux queries and push requests for one watch frame.
    pub(crate) fn receive(
        &mut self,
        message: &Value,
        classifier: &mut Classifier,
    ) -> Result<(Vec<Value>, Vec<NotifyEvent>), String> {
        let id = message.get("id").and_then(Value::as_u64);
        if id == Some(2) || (id.is_some() && id == self.page) {
            let mut queries = Vec::new();
            if let Some(result) = message.get("result") {
                if id == Some(2) {
                    self.cursors.clear();
                } else if !result.get("sessions").is_some_and(Value::is_array) {
                    // A page that lists nothing would pass the rest of the list for read.
                    return Err("acpmux session page lists no sessions".into());
                }
                classifier.load(result);
                for session in result.get("sessions").and_then(Value::as_array).into_iter().flatten() {
                    self.observe(session)?;
                }
                queries.extend(self.next_page(result)?);
            } else if id != Some(2) {
                // The next watch reads the list again from its start.
                return Err("acpmux session page failed".into());
            }
            queries.extend(self.start_next(Instant::now()));
            return Ok((queries, vec![]));
        }
        if let Some(id) = message.get("id").and_then(Value::as_u64)
            && self.active == Some(id)
            && let Some(request) = self.requests.remove(&id)
        {
            self.active = None;
            let now = Instant::now();
            if self.sessions.get(&request.session) != Some(&(request.state.clone(), id)) {
                return Ok((self.start_next(now), vec![]));
            }
            if message.get("error").is_some() {
                // This chat's lookup only, asked again later (`fail`); the watch goes on.
                tracing::debug!(session = %request.session, "pending-input lookup failed");
                self.fail(id, request, now);
                return Ok((self.start_next(now), vec![]));
            }
            let mut pushes = Vec::new();
            for pending in message.pointer("/result/pending").and_then(Value::as_array).into_iter().flatten()
            {
                let Some(mut params) = pending.as_object().cloned() else { continue };
                params.insert("sessionId".into(), Value::String(request.session.clone()));
                let event = json!({"method":"_acpmux/permission_pending","params":params});
                if let Some(push) = classifier.handle(&event) {
                    pushes.push(push);
                }
            }
            return Ok((self.start_next(Instant::now()), pushes));
        }
        if message.get("method").and_then(Value::as_str) == Some("_acpmux/session_changed")
            && let Some(session) = message.pointer("/params/session")
        {
            self.observe(session)?;
        }
        Ok((self.start_next(Instant::now()), classifier.handle(message).into_iter().collect()))
    }

    fn observe(&mut self, session: &Value) -> Result<(), String> {
        let Some(session_id) = session.get("sessionId").and_then(Value::as_str) else { return Ok(()) };
        // Same source as AgentTurnState.of(summary:) on the Mac. Older peers
        // without indicator still expose waiting/pendingPermissions.
        let input = match session.get("indicator") {
            Some(indicator) => indicator.as_str() == Some("input"),
            None => {
                session.get("status").and_then(Value::as_str) == Some("waiting")
                    || session.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0
            }
        };
        if !input {
            self.forget(session_id);
            return Ok(());
        }
        let state = InputState {
            since: session
                .get("inputSince")
                .and_then(Value::as_u64)
                .or_else(|| session.pointer("/lane/since").and_then(Value::as_u64)),
            kind: session.get("waitingOn").and_then(Value::as_str).map(str::to_owned),
            count: session.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0),
        };
        if self.sessions.get(session_id).is_some_and(|(current, _)| current == &state) {
            return Ok(());
        }
        self.forget(session_id);
        if (!self.sessions.contains_key(session_id) && self.sessions.len() >= SESSION_LIMIT)
            || self.requests.len() >= SESSION_LIMIT
        {
            return Err("pending-input watch exceeded session capacity".into());
        }
        self.next_id = self.next_id.checked_add(1).ok_or("pending-input request IDs exhausted")?.max(10);
        let id = self.next_id;
        self.sessions.insert(session_id.to_owned(), (state.clone(), id));
        self.requests.insert(id, Pending::new(session_id.to_owned(), state));
        self.queued.push_back(id);
        Ok(())
    }

    /// The `_acpmux/sessions` for the rest of a list too large for one reply: acpmux
    /// answers the watch with its first rows and a string `nextCursor`, the rest by that
    /// cursor until a page has none (acpmux `Client::whole_list`).
    fn next_page(&mut self, result: &Value) -> Result<Option<Value>, String> {
        self.page = None;
        self.page_deadline = None;
        let cursor = match result.get("nextCursor") {
            None | Some(Value::Null) => return Ok(None),
            Some(Value::String(cursor)) => cursor,
            Some(other) => return Err(format!("acpmux gave the page cursor {other}")),
        };
        if !self.cursors.insert(cursor.clone()) {
            return Err(format!("acpmux gave the page cursor {cursor:?} twice"));
        }
        self.next_id = self.next_id.checked_add(1).ok_or("pending-input request IDs exhausted")?.max(10);
        self.page = Some(self.next_id);
        self.page_deadline = Some(Instant::now() + PAGE_TIMEOUT);
        Ok(Some(json!({"jsonrpc":"2.0","id":self.next_id,"method":"_acpmux/sessions",
            "params":{"cursor":cursor}})))
    }

    /// This dedicated connection has only auth/watch (and its list's next page) plus one
    /// recovery lookup, staying below acpmux's per-connection request limit even for a large snapshot.
    /// A retry whose time came (`fail`) is queued behind the lookups already waiting.
    fn start_next(&mut self, now: Instant) -> Vec<Value> {
        if self.active.is_some() {
            return vec![];
        }
        let requests = &self.requests;
        let (due, later): (Vec<u64>, Vec<u64>) = self
            .delayed
            .iter()
            .partition(|id| requests.get(id).and_then(|request| request.retry_at).is_none_or(|at| at <= now));
        self.delayed = later;
        self.queued.extend(due);
        let Some(id) = self.queued.pop_front() else { return vec![] };
        let Some(request) = self.requests.get_mut(&id) else { return vec![] };
        request.deadline = Some(now + INFO_TIMEOUT);
        self.active = Some(id);
        vec![json!({"jsonrpc":"2.0","id":id,"method":"_acpmux/info",
            "params":{"sessionId":request.session}})]
    }

    fn forget(&mut self, session: &str) {
        if let Some((_, id)) = self.sessions.remove(session)
            && self.active != Some(id)
        {
            self.requests.remove(&id);
            self.queued.retain(|queued| *queued != id);
            self.delayed.retain(|delayed| *delayed != id);
        }
        // A request already sent still occupies the server's slot until its
        // response. Keep its deadline so a lost stale response cannot stall
        // later work; the state check above discards its eventual payload.
    }
}

#[cfg(test)]
#[path = "notify_waiting_tests.rs"]
mod tests;
