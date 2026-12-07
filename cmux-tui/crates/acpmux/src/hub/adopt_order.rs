//! Part of `Hub`; see `hub/mod.rs`. The order a start adopts the agent hosts in: what a person
//! looks at first.
//!
//! A start adopted the hosts a restart left in the order their records came out of the folder,
//! eight at a time (`hosts.rs` `adopt_agent_hosts`). On a Mac with 324 running agents
//! (2026-12-06, an app update's relaunch) the pass took 16 s after 3.6 s of reading their logs,
//! and the chat on screen was adopted wherever the folder put it: until then its stream stood
//! still and a prompt to it waited (`log_load.rs` `wait_adopted`).
//!
//! Now, soonest first:
//!
//! 1. A chat a person's client shows ([`Hub::person_shows`]: a visible `_acpmux/attach`, or an
//!    attached client that starts showing it) is adopted at once, beside the pass and before it
//!    begins: its own log is read, then its host is reached. One adoption per chat shown, so the
//!    count is what is on screen, never the session's size.
//! 2. A chat something waits on ([`Hub::adopt_soon`]: a prompt, a held message) is the pass's
//!    next, within its eight.
//! 3. The rest, in the pass: the chats a person showed last (the last [`SHOWN_KEPT`], kept in
//!    `shown-chats.json` so a start knows them before any client connects), then the chats in a
//!    turn or asking the person (their host holds output nothing acknowledged yet), then by last
//!    use.
//!
//! The work is the same; only its order changed. Nothing is slowed and nothing is skipped: every
//! host is adopted by the end of the pass as before, and the pass ends only once the adoptions
//! asked ahead of it have ended too, so what follows it (`settle_unadopted`) sees them all.
//!
//! Declared in `log_load.rs`, beside the load plan that holds its state.

use super::*;
use crate::agent_host::{self, HostRecord};
use std::collections::{HashSet, VecDeque};

/// How many of the chats a person showed last a start adopts first.
const SHOWN_KEPT: usize = 16;

/// Where the chats a person showed last are kept, most recent first.
fn shown_path() -> std::path::PathBuf {
    crate::config::home().join("shown-chats.json")
}

/// The adoption order's state, in the load plan (`log_load.rs` [`super::log_load::LoadPlan`]).
#[derive(Default)]
pub(crate) struct Order {
    /// Chats a person shows whose adoption has not started, oldest ask first.
    asked: VecDeque<String>,
    /// Chats an ask took out of the pass: each is adopted for that ask once per start.
    ahead: HashSet<String>,
    /// Adoptions asked ahead that still run.
    running: usize,
    /// Chats something waits on, the pass's next, oldest first.
    soon: VecDeque<String>,
    /// The records the pass has yet to take, in its order.
    pending: VecDeque<HostRecord>,
    /// The chats a person showed last, most recent first, at most [`SHOWN_KEPT`].
    shown: VecDeque<String>,
    /// An ask came.
    wake: Arc<Notify>,
    /// An adoption asked ahead ended.
    settled: Arc<Notify>,
}

/// Counts an adoption asked ahead out when it ends, on every path.
struct Asked<'a>(&'a Hub);

impl Drop for Asked<'_> {
    fn drop(&mut self) {
        let settled = {
            let mut plan = self.0.load_plan.lock().unwrap_or_else(|e| e.into_inner());
            plan.order.running = plan.order.running.saturating_sub(1);
            plan.order.settled.clone()
        };
        settled.notify_waiters();
    }
}

impl Hub {
    /// A person's client shows `session`: it is remembered as shown last, and a host of its that
    /// this start has yet to adopt is adopted now, ahead of the pass.
    pub(in crate::hub) fn person_shows(&self, session: &Session) {
        let shown = {
            let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
            let shown = &mut plan.order.shown;
            if shown.front() == Some(&session.id) {
                None
            } else {
                shown.retain(|id| id != &session.id);
                shown.push_front(session.id.clone());
                shown.truncate(SHOWN_KEPT);
                Some(shown.iter().cloned().collect::<Vec<_>>())
            }
        };
        // A stop detaches every client and shows nothing new; the list stays as it was.
        if let Some(shown) = shown
            && !self.shutting_down()
            && let Ok(bytes) = serde_json::to_vec(&json!({ "shown": shown }))
        {
            // The newest list replaces one still waiting; a lost one costs an order, no state.
            crate::config::write_atomic_later(&shown_path(), bytes);
        }
        self.adopt_ahead(&session.id);
    }

    /// Asks for `id`'s host to be adopted now, when this start has yet to adopt it.
    fn adopt_ahead(&self, id: &str) {
        if *self.adoption_ready.borrow() {
            return;
        }
        let wake = {
            let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
            if !plan.adopting.contains(id)
                || plan.adopted.contains(id)
                || !plan.order.ahead.insert(id.to_owned())
            {
                return;
            }
            plan.order.asked.push_back(id.to_owned());
            plan.order.wake.clone()
        };
        wake.notify_one();
    }

    /// Something waits on `id`'s adoption (`wait_chat_adopted`): the pass takes it next. Within
    /// the pass's eight: these come from agents' messages as well as people's prompts, so their
    /// count is not bounded by what is on screen.
    pub(in crate::hub) fn adopt_soon(&self, id: &str) {
        if *self.adoption_ready.borrow() {
            return;
        }
        let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        if plan.adopting.contains(id)
            && !plan.adopted.contains(id)
            && !plan.order.ahead.contains(id)
            && !plan.order.soon.iter().any(|soon| soon == id)
        {
            plan.order.soon.push_back(id.to_owned());
        }
    }

    /// Adopts the chats asked ahead ([`Self::person_shows`]) as they are asked, until this
    /// start's adoption has ended. One task per daemon start (`daemon/startup_work.rs`).
    pub(crate) async fn adopt_asked(self: &Arc<Self>) {
        let wake = self.load_plan.lock().unwrap_or_else(|e| e.into_inner()).order.wake.clone();
        let mut ready = self.adoption_ready.subscribe();
        let mut running = futures_util::stream::FuturesUnordered::new();
        loop {
            for id in self.take_asked() {
                running.push(self.adopt_asked_one(id));
            }
            if running.is_empty() && *ready.borrow_and_update() {
                return;
            }
            tokio::select! {
                () = wake.notified() => {}
                Some(()) = futures_util::StreamExt::next(&mut running) => {}
                changed = ready.changed() => {
                    if changed.is_err() {
                        return;
                    }
                }
            }
        }
    }

    /// The asks not started yet, each counted as running from here ([`Asked`] counts it out).
    fn take_asked(&self) -> Vec<String> {
        let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        let asked: Vec<String> = plan.order.asked.drain(..).collect();
        plan.order.running += asked.len();
        asked
    }

    /// One adoption asked ahead: the chat's own log, then its host, as the pass does for every
    /// live chat. Under [`agent_host::link::ADOPT_HELLO_BUDGET`], not the pass's short one: this
    /// holds no other chat, and a host that is only slow on a loaded Mac is not ended for it.
    async fn adopt_asked_one(self: &Arc<Self>, id: String) {
        let _asked = Asked(self);
        if self.shutting_down() {
            return;
        }
        let Some(session) = self.session_by_id(&id) else { return };
        self.session_log_on_screen(&session).await;
        let dir = agent_host::hosts_dir();
        let record = match self.take_pending_adoption(&id) {
            Some(record) => Some(record),
            // Asked before the pass read the records: this chat's is read here.
            None => {
                let (dir, id) = (dir.clone(), id.clone());
                // bare blocking (daemon): owned startup, loader, probe, timer, or restore work
                tokio::task::spawn_blocking(move || {
                    let (good, _) = agent_host::load_records(&dir).ok()?;
                    good.into_iter().map(|(_, record)| record).find(|r| r.session_id == id)
                })
                .await
                .ok()
                .flatten()
            }
        };
        let Some(record) = record else { return };
        let off = self.off_latch();
        let late = agent_host::link::with_hello_budget(
            agent_host::link::ADOPT_HELLO_BUDGET,
            self.adopt_record(&dir, record, &off),
        )
        .await;
        if late {
            tracing::warn!(session = %id, "the agent host of a chat on screen did not answer hello; a prompt to its chat tries again");
        }
    }

    /// `id`'s record out of the pass's backlog, when the pass has not taken it.
    fn take_pending_adoption(&self, id: &str) -> Option<HostRecord> {
        let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        let at = plan.order.pending.iter().position(|record| record.session_id == id)?;
        plan.order.pending.remove(at)
    }

    /// Hands the pass its records, in its order ([`Self::next_adoption`] takes them): without
    /// the chats an ask took, the chats shown last first, then those in a turn or asking the
    /// person, then by last use. `shown_before` is the last daemon's list (`shown-chats.json`).
    fn queue_adoptions(&self, records: Vec<HostRecord>, shown_before: &[String]) {
        let key = |record: &HostRecord| {
            let shown = shown_before.iter().position(|id| id == &record.session_id);
            let (working, used) = self.session_by_id(&record.session_id).map_or((false, 0), |s| {
                s.read_meta(|m| {
                    let working =
                        matches!(m.status, SessionStatus::Running | SessionStatus::Waiting);
                    (working, m.updated_at)
                })
            });
            (shown.unwrap_or(usize::MAX), !working, std::cmp::Reverse(used))
        };
        let mut keyed: Vec<_> = records.into_iter().map(|record| (key(&record), record)).collect();
        keyed.sort_by(|a, b| a.0.cmp(&b.0));
        let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        let ahead = std::mem::take(&mut plan.order.ahead);
        plan.order.pending =
            keyed.into_iter().map(|(_, r)| r).filter(|r| !ahead.contains(&r.session_id)).collect();
        plan.order.ahead = ahead;
    }

    /// The pass's records, each taken when the pass has room for it, in the order above. The
    /// stream ends once the backlog is empty and no adoption asked ahead runs or waits to start,
    /// so the pass ends only then.
    pub(in crate::hub) fn adoptions_in_order<'a>(
        self: &'a Arc<Self>,
        records: Vec<(std::path::PathBuf, HostRecord)>,
    ) -> impl futures_util::Stream<Item = HostRecord> + 'a {
        let shown_before = self.shown_before();
        self.queue_adoptions(records.into_iter().map(|(_, r)| r).collect(), &shown_before);
        futures_util::stream::unfold((), move |()| async move {
            if let Some(record) = self.next_adoption() {
                return Some((record, ()));
            }
            self.asked_adoptions_end().await;
            None
        })
    }

    /// The pass's next record: a chat something waits on, else the backlog's first.
    fn next_adoption(&self) -> Option<HostRecord> {
        let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        while let Some(id) = plan.order.soon.pop_front() {
            if let Some(at) = plan.order.pending.iter().position(|r| r.session_id == id) {
                return plan.order.pending.remove(at);
            }
        }
        plan.order.pending.pop_front()
    }

    /// Returns once no adoption asked ahead runs or waits to start. The pass ends with it, so
    /// what follows the pass sees every host the start reached. An ask nothing has started (no
    /// [`Self::adopt_asked`] task: a hub built without the daemon's startup) is adopted here.
    async fn asked_adoptions_end(self: &Arc<Self>) {
        loop {
            let asked = self.take_asked();
            futures_util::future::join_all(asked.into_iter().map(|id| self.adopt_asked_one(id)))
                .await;
            let settled =
                self.load_plan.lock().unwrap_or_else(|e| e.into_inner()).order.settled.clone();
            let ended = settled.notified();
            tokio::pin!(ended);
            // Enabled before the count is read, so an end in between is not missed.
            ended.as_mut().enable();
            {
                let plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
                if plan.order.running == 0 && plan.order.asked.is_empty() {
                    return;
                }
                if !plan.order.asked.is_empty() {
                    continue;
                }
            }
            ended.await;
        }
    }

    /// The chats a person showed last under the daemon before this one, most recent first.
    /// Seeds this daemon's own list, so a start no client reaches keeps it for the next.
    fn shown_before(&self) -> Vec<String> {
        let shown: Vec<String> = std::fs::read(shown_path())
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .and_then(|value| {
                Some(
                    value
                        .get("shown")?
                        .as_array()?
                        .iter()
                        .filter_map(|id| id.as_str().map(str::to_owned))
                        .take(SHOWN_KEPT)
                        .collect(),
                )
            })
            .unwrap_or_default();
        let mut plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        for id in &shown {
            if !plan.order.shown.contains(id) && plan.order.shown.len() < SHOWN_KEPT {
                plan.order.shown.push_back(id.clone());
            }
        }
        shown
    }
}
