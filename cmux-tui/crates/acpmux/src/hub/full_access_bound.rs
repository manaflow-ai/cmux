//! Part of `Hub`; see `hub/mod.rs`. `sessions.allowFullAccess` as MDM or the team policy forces
//! it (#23322). claude-sr2, 2026-10-25: "an MDM-managed value is an upper bound the user can't
//! override. If MDM sets allowFullAccess=false, Full access is unavailable and the mode menu says
//! "Managed by your organization". If MDM is unset, nothing changes."
//!
//! The app pushes the forced value (`_acpmux/chat_settings`), which acpmux keeps in
//! start-mode.json (`start_mode_state.rs`). Only a forced off acts: `full_access_allowed` is the
//! settings file's answer under it, and every check that asks whether full access may run reads it.
//!
//! Whether an agent runs in full access is decided in one place, `runs_full_access`, over a
//! `FullAccessView` of everything acpmux knows that can put it there:
//! - argv: its profile pins full access (`subsession_guard::argv_full_access`, the one parse of
//!   those flags);
//! - mode: its current mode is a full-access one;
//! - undeclared mode: a mode its harness reported without declaring modes
//!   (`RemoteFloor::undeclared_mode`); for a host a restart left, read back from its log first;
//! - option: any config option holds a full-access value, the `mode` one included (a harness can
//!   keep `modes.currentModeId` at an asking mode while its `mode` option says full access);
//! - reported: its harness reported full access while nothing watched it (`StartReports`), or in
//!   a report the inbound loop has not applied yet (`FloorState::unapplied_full_access`).
//!
//! Each form is judged by the shared rule (`start_mode::is_full_access`). A start whose profile
//! pins full access is refused (`refuse_pinned_full_access`), and so is one that comes up in it
//! (`cap_full_access`). An agent that already runs in it ends (below, `end_if_runs_full_access`).

use super::*;

/// The form in which an agent runs in full access (`runs_full_access`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FullAccessForm {
    /// Profile argv pins it (`--yolo`, ...).
    Argv,
    /// Its current mode is a full-access one.
    Mode,
    /// Its harness, declaring no modes, reported a full-access mode.
    UndeclaredMode,
    /// A config option holds a full-access value.
    Option,
    /// Its harness reported full access while nothing watched it (`StartReports`).
    Reported,
}

/// What acpmux knows of one agent that can put it in full access.
#[derive(Default)]
pub(crate) struct FullAccessView {
    pub argv: Vec<String>,
    pub mode: Option<String>,
    pub undeclared_mode: Option<String>,
    /// Its config options, the `mode` one included.
    pub options: Vec<Value>,
    /// Unwatched report (`StartReports`).
    pub reported: bool,
}

impl FullAccessView {
    /// A profile before its agent starts: its argv only.
    pub(crate) fn of_argv(argv: &[String]) -> Self {
        Self { argv: argv.to_vec(), ..Self::default() }
    }

    /// `argv` plus the mode and options `res` (`session/new`) set.
    pub(crate) fn of_session_new(argv: &[String], res: Option<&Value>) -> Self {
        Self {
            argv: argv.to_vec(),
            mode: res.and_then(|r| r["modes"]["currentModeId"].as_str()).map(str::to_owned),
            undeclared_mode: None,
            options: res.and_then(|r| r["configOptions"].as_array()).cloned().unwrap_or_default(),
            reported: false,
        }
    }

    /// A session's agent as acpmux records it.
    pub(crate) fn of_session(session: &Session) -> Self {
        // Meta lock, as `session_tap` counts and `write_mode_state` applies under it:
        // no report is half-seen (#26052).
        let m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        #[cfg(test)]
        between_view_reads(session);
        let reported = session.floor.unapplied_full_access.load(Ordering::SeqCst) > 0;
        let undeclared_mode =
            session.floor.undeclared_mode.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let asked = session.floor.asked_options.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let meta = m.clone();
        drop(m);
        Self {
            mode: crate::web_modes::mode_of(&meta),
            undeclared_mode,
            // Plus `FloorState::asked_options`.
            options: config_options(&meta).cloned().chain(asked).collect(),
            // The argv its agent started with; before any start, the creation's.
            argv: meta.spawn_argv.unwrap_or(meta.harness_argv),
            reported,
        }
    }
}

/// A blank id names no session (#23322). Every `StartReports` id passes here: a
/// report's (`note`) and a `session/new` answer's (`of`, `of_answer`).
pub(crate) fn known_id(id: Option<&str>) -> Option<&str> {
    id.filter(|s| !s.trim().is_empty())
}

/// Sessions reported in full access while unwatched (probe, untaken pooled agent;
/// #23322); any report counts, in any order. Past `CAP`, or with no id, all count.
#[derive(Default)]
pub(crate) struct StartReports {
    sessions: Vec<String>,
    all: bool,
}

impl StartReports {
    const CAP: usize = 16;

    /// A full-access mode (declared or not) or option.
    pub(crate) fn reports_full_access(params: &Value) -> bool {
        use super::start_mode::is_full_access;
        let update = &params["update"];
        match update["sessionUpdate"].as_str() {
            Some("current_mode_update") => {
                update["currentModeId"].as_str().is_some_and(is_full_access)
            }
            Some("config_option_update") => update["configOptions"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|o| o["currentValue"].as_str().is_some_and(is_full_access)),
            _ => false,
        }
    }

    /// Notes one `session/update` notification's `params`.
    pub(crate) fn note(&mut self, params: &Value) {
        if self.all || !Self::reports_full_access(params) {
            return;
        }
        // No known id: counts for all.
        let Some(sid) = known_id(params["sessionId"].as_str()) else {
            self.all = true;
            return;
        };
        if !self.sessions.iter().any(|s| s == sid) {
            if self.sessions.len() == Self::CAP {
                self.all = true;
            } else {
                self.sessions.push(sid.to_owned());
            }
        }
    }

    /// Subagents' sessions are not its own (`on_update`); unknown id: any report.
    pub(crate) fn of(&self, harness_session: Option<&str>) -> bool {
        // A blank id names no session (`known_id`): any report counts for it.
        self.all
            || known_id(harness_session)
                .map_or(!self.sessions.is_empty(), |sid| self.sessions.iter().any(|s| s == sid))
    }

    /// `of` the answer's session.
    pub(crate) fn of_answer(&self, new: Option<&Value>) -> bool {
        self.of(new.and_then(|r| r["sessionId"].as_str()))
    }
}

/// The one predicate every #23322 check reads.
pub(crate) fn runs_full_access(view: &FullAccessView) -> Option<FullAccessForm> {
    use super::start_mode::is_full_access;
    if super::subsession_guard::argv_full_access(&view.argv).is_some() {
        Some(FullAccessForm::Argv)
    } else if view.mode.as_deref().is_some_and(is_full_access) {
        Some(FullAccessForm::Mode)
    } else if view.undeclared_mode.as_deref().is_some_and(is_full_access) {
        Some(FullAccessForm::UndeclaredMode)
    } else if view.options.iter().any(|o| o["currentValue"].as_str().is_some_and(is_full_access)) {
        Some(FullAccessForm::Option)
    } else if view.reported {
        Some(FullAccessForm::Reported)
    } else {
        None
    }
}

/// Session `meta`'s config options, the `mode` one included.
fn config_options(meta: &crate::store::SessionMeta) -> impl Iterator<Item = &Value> {
    meta.config_options.as_deref().and_then(Value::as_array).into_iter().flatten()
}

/// MDM/team off wins; a forced on can't override the person's own off.
pub(crate) fn full_access_allowed_by(managed: Option<bool>, file_allows: bool) -> bool {
    managed != Some(false) && file_allows
}

/// Policy form of full access (`yolo` too): refused or capped while off.
pub(crate) fn policy_is_full_access(policy: PermissionPolicy) -> bool {
    policy == PermissionPolicy::ApproveAll
}

/// Tests: pause before a family write: `arrived` fires, it waits `release`.
/// Empty: none.
#[cfg(test)]
pub(super) type WriteSeam = std::sync::Mutex<
    Option<(tokio::sync::oneshot::Sender<()>, tokio::sync::oneshot::Receiver<()>)>,
>;

/// Off push's wait for old-bound writes before cutting (`hold_until_written`).
#[cfg(not(test))]
pub(super) const FAMILY_WRITE_BUDGET: std::time::Duration = std::time::Duration::from_secs(5);
/// Tests: short, so a test sees a push cut and try again in a few seconds.
#[cfg(test)]
pub(super) const FAMILY_WRITE_BUDGET: std::time::Duration = std::time::Duration::from_secs(1);

/// Read once per operation so its checks agree (review 86, #23322).
/// `generation`: offs pushed (`full_access_off_now`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct MdmSnapshot {
    pub(super) off: bool,
    pub(super) generation: u64,
}

/// Held gate (`Hub::family_gate`), bound read under it, and cuts since.
pub(super) struct FamilyHold {
    pub(super) gate: tokio::sync::OwnedRwLockReadGuard<()>,
    pub(super) bound: MdmSnapshot,
    pub(super) cut: tokio::sync::watch::Receiver<u64>,
}

impl Hub {
    /// Tests only: waits at the pause a test set (`WriteSeam`), once.
    #[cfg(test)]
    pub(super) async fn pause_at_family_write(&self) {
        let seam = self.family_write_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some((arrived, release)) = seam {
            let _ = arrived.send(());
            let _ = release.await;
        }
    }

    /// Rechecks a family message (prompt, sub-session retry, continuation; else
    /// Ok(None)) under the gate (`family_dispatch_check`), held to the write
    /// (`hold_until_written`). Off pushes wait on it (`full_access_turned_off`).
    pub(super) async fn family_gate(
        &self,
        session: &Session,
        provenance: Option<&Value>,
    ) -> Result<Option<FamilyHold>, RpcError> {
        if !super::subsession_guard::is_family(provenance) {
            return Ok(None);
        }
        let hold = self.family_hold().await;
        self.family_dispatch_check(session, provenance, hold.bound).await?;
        Ok(Some(hold))
    }

    /// MDM's bound now, read once for one operation (`MdmSnapshot`).
    pub(super) fn mdm_snapshot(&self) -> MdmSnapshot {
        let (_, generation, off) = self.full_access_off_now();
        MdmSnapshot { off, generation }
    }

    /// Gate for a family message or answer; bound read under it.
    pub(super) async fn family_hold(&self) -> FamilyHold {
        let gate = self.family_gate.clone().read_owned().await;
        let mut cut = self.family_cut.subscribe();
        cut.borrow_and_update();
        FamilyHold { gate, bound: self.mdm_snapshot(), cut }
    }

    /// Past `FAMILY_WRITE_BUDGET` an off push cuts `hold`: a queued message is never
    /// written, one in the writer ends its agent first (`Fence::cut_or_end`, reviews
    /// 81, 82 of #23322). Unproven in time: retries, gate held (review 84).
    pub(super) fn hold_until_written(
        self: &Arc<Self>,
        session: &Arc<Session>,
        hold: FamilyHold,
    ) -> crate::agent::Fence {
        let fence = crate::agent::Fence::default();
        Self::hold_fences(&session.id, hold, vec![fence.clone()]);
        fence
    }

    /// The settings file under MDM/team's forced value (`full_access_allowed_by`).
    pub fn full_access_allowed(&self) -> bool {
        full_access_allowed_by(
            self.full_access_managed(),
            super::start_mode::file_allows_full_access(),
        )
    }

    /// Unless MDM/team forces it off; the person's off never capped a policy
    /// (#23322). One read; repeated reads take an `OffLatch`.
    pub(crate) fn approve_all_allowed(&self) -> bool {
        !self.full_access_managed_off()
    }

    /// Mode menu then says "Managed by your organization" (`_acpmux/start_mode`).
    pub(crate) fn full_access_managed_off(&self) -> bool {
        self.full_access_managed() == Some(false)
    }

    /// Off per `off` and the agent in full access or ending: `child_for` then
    /// hands it out only via `ensure_child`, which ends it (#26034).
    pub(super) fn managed_off_runs_full_access(&self, off: &OffLatch, session: &Session) -> bool {
        off.off()
            && (session.floor.full_access_end_pending.load(Ordering::SeqCst)
                || runs_full_access(&FullAccessView::of_session(session)).is_some())
    }

    /// Refuses an argv-pinned full-access profile under MDM's off (per `off`);
    /// without MDM it runs.
    pub(super) fn refuse_pinned_full_access(
        &self,
        off: &OffLatch,
        profile: &HarnessProfile,
    ) -> Result<(), RpcError> {
        if off.off() && runs_full_access(&FullAccessView::of_argv(&profile.argv)).is_some() {
            return Err(super::start_mode::full_access_off());
        }
        Ok(())
    }

    /// For a start awaiting past `refuse_pinned_full_access` (cold Claude; no
    /// `cap_full_access`): under `off`, an agent in it by `view` stops, chat idle.
    pub(super) async fn refuse_started_in_full_access(
        &self,
        session: &Arc<Session>,
        off: &OffLatch,
        view: &FullAccessView,
    ) -> Result<(), RpcError> {
        if off.off() && runs_full_access(view).is_some() {
            self.stop_full_access_agent(session, true).await;
            return Err(super::start_mode::full_access_off());
        }
        Ok(())
    }

    /// A model probe under `latch`: refused if off and `argv` pins it, else what
    /// `full_access_forced_off` waits on (none if unpinned), from before its start,
    /// so a later off ends it (reviews 25, 46 of #23322).
    pub(super) fn probe_bound(
        &self,
        latch: &OffLatch,
        argv: &[String],
    ) -> anyhow::Result<Option<OffWatch>> {
        if runs_full_access(&FullAccessView::of_argv(argv)).is_none() {
            return Ok(None);
        }
        // One read (review 77): an off as it began, or since gone, refuses it.
        if latch.off() {
            anyhow::bail!("its profile pins full access, which MDM forces off");
        }
        Ok(Some(OffWatch { offs: latch.offs.clone(), seen: latch.seen }))
    }

    /// One read of the off per operation, taken at entry and passed down (reviews
    /// 73, 75, 77 of #23322).
    pub(super) fn off_latch(&self) -> OffLatch {
        // Read together (review 75).
        let (offs, seen, was_off) = self.full_access_off_now();
        #[cfg(test)]
        after_off_count(self);
        OffLatch { offs, seen, was_off }
    }

    /// Waits out asks that read the policy earlier (`policy_for`) and family writes under
    /// the old bound (`family_gate`), cut past `FAMILY_WRITE_BUDGET` (`hold_until_written`).
    /// Every off push runs it (an agent may have entered since); the pool drains only if
    /// `changed`.
    pub(super) async fn full_access_turned_off(&self, changed: bool) {
        // Also wait for adoption's re-held unwritten lines (`hosts.rs` `hold_unwritten`).
        let _ = self.adoption_ready.subscribe().wait_for(|ready| *ready).await;
        while tokio::time::timeout(FAMILY_WRITE_BUDGET, self.family_gate.write()).await.is_err() {
            self.family_cut.send_modify(|n| *n += 1);
        }
        for session in self.sessions() {
            drop(session.permissions.lock().unwrap_or_else(|e| e.into_inner()));
        }
        // Old-bound pooled agents end; the pool refills under the new.
        if changed {
            self.drain_pool();
        }
        // Also end agents already in it.
        self.end_every_managed_full_access(true).await;
    }
}

/// Managed off: full-access agents end (`end_if_runs_full_access`, #23322) at the
/// push (`full_access_turned_off`), a mode/option write (`write_mode_state`
/// wakes `idle.rs`), a switch racing it (`Hub::forward`), adoption
/// (`adopt_agent_hosts`) and the next start (`ensure_child`; `child_for` won't hand out).
impl Hub {
    /// Ends the agent if `counts_as_full_access`, saying what it ended (child, left
    /// hosts). Under the spawn lock; `off` is the caller's one read, not reread.
    pub(super) async fn end_if_runs_full_access(
        &self,
        session: &Session,
        off: bool,
    ) -> FullAccessEnd {
        if !off || !self.counts_as_full_access(session).await {
            return FullAccessEnd::NotInFullAccess;
        }
        self.end_managed_full_access(session).await
    }

    /// Full access under MDM's off by records (`runs_full_access_by_records`), a failed
    /// end (`FloorState::full_access_end_pending`, #23322), an unlogged replay
    /// (`host_replaying`), unreadable records (`host_unknown`), a left host of another
    /// build (`unjudged_host`, #26337) or an unheard host (`host_unheard`).
    async fn counts_as_full_access(&self, session: &Session) -> bool {
        if session.floor.full_access_end_pending.load(Ordering::SeqCst) {
            return true;
        }
        let unjudged = session.floor.unjudged_host.load(Ordering::SeqCst);
        if unjudged && !Self::host_record_gone(&session.id) {
            return true;
        }
        if Self::host_replaying(session).await {
            return true;
        }
        let records = Self::read_host_records();
        Self::host_unknown(session, records.as_ref()).await
            || self.runs_full_access_by_records(session, records.as_ref())
            || Self::host_unheard(session).await
    }

    /// Unreadable records and no heard agent: a left host may run unadopted, its buffer
    /// in no log, so it counts until read and ended (review 3, #26055).
    async fn host_unknown(session: &Session, records: Option<&super::hosts::HostRecords>) -> bool {
        if records.is_some() {
            return false;
        }
        let child = session.child.lock().await.clone();
        match child {
            Some(child) => !child.is_alive().await,
            None => true,
        }
    }

    /// Unseen reports possible: link broke, reader stopped (`ChildAgent::is_stopped`),
    /// or closed, host live; counts under the off (#23322), no reattach awaited.
    /// Unreadable records don't prove it gone (`host_record_gone`); a slot held past
    /// its bound counts too.
    async fn host_unheard(session: &Session) -> bool {
        let wait = super::shutdown::SHUTDOWN_GRACE;
        let Ok(slot) = tokio::time::timeout(wait, session.child.lock()).await else { return true };
        let child = (*slot).clone();
        drop(slot);
        let Some(child) = child.filter(|c| c.host_record().is_some()) else { return false };
        child.is_broken()
            || child.is_stopped()
            || (!child.is_alive().await && !Self::host_record_gone(&session.id))
    }

    /// Reattached host whose replay isn't all logged: unknown, so it counts under the
    /// off, and its log isn't read back (nor `left_host_read` kept) yet (review 1,
    /// #26057). The slot wait is bounded (review 81, #23322): held past it, the agent
    /// counts and the end marks itself pending (`end_managed_full_access`).
    async fn host_replaying(session: &Session) -> bool {
        let wait = super::shutdown::SHUTDOWN_GRACE;
        match tokio::time::timeout(wait, session.child.lock()).await {
            Ok(slot) => slot.as_ref().is_some_and(|c| c.replay_pending()),
            Err(_) => true,
        }
    }

    /// By acpmux's records, or for a left host its reports since start
    /// (`reported_by_left_host`); `records` from `read_host_records`, None if unreadable.
    /// A clean read makes the local view complete, so the log is read once per host
    /// (`FloorState::left_host_read`, cleared at `host_started`) while records are
    /// readable; else each check (unreadable records don't prove it gone,
    /// `host_record_gone`). Under MDM's off, a host whose record this build can't read
    /// (never adopted, #26055) and an unreadable log count as full access.
    fn runs_full_access_by_records(
        &self,
        session: &Session,
        records: Option<&super::hosts::HostRecords>,
    ) -> bool {
        if runs_full_access(&FullAccessView::of_session(session)).is_some() {
            return true;
        }
        if records.is_some_and(|r| !r.live.contains(&session.id)) {
            return false;
        }
        if records.is_some_and(|r| r.unreadable.contains(&session.id)) {
            return true;
        }
        // A kept read holds only while the records can be read (review 2 of #26055).
        if records.is_some() && session.floor.left_host_read.load(Ordering::SeqCst) {
            return false;
        }
        let reported = self
            .reported_by_left_host(session)
            .is_none_or(|view| runs_full_access(&view).is_some());
        if !reported && records.is_some() {
            session.floor.left_host_read.store(true, Ordering::SeqCst);
        }
        reported
    }

    /// A left host's last reported modes and options, from the log since `host_started`:
    /// start answers (`session/new`, `load`, `resume`, `fork`), `set_mode` and
    /// `set_config_option` answers, `current_mode_update` and `config_option_update`.
    /// Saved meta can be older (review 51 of #23322). Subagent updates are skipped
    /// (`SubagentTree::annotate`, as `on_update`); `.replay` ones count, fork answers don't.
    ///
    /// Strict: every record from the newest `host_started` in `seq` order (`Hub::append`),
    /// each whole (`Store::scan_strict`; a torn last record leaves no gap). None if unreadable,
    /// lacking `host_started`, or a record lost.
    fn reported_by_left_host(&self, session: &Session) -> Option<FullAccessView> {
        use crate::rpc::method;
        let own = session.read_meta(|m| m.agent_session_id.clone());
        let own = known_id(own.as_deref());
        let mut modes: Option<Value> = None;
        let mut mode: Option<String> = None;
        let mut options: Option<Value> = None;
        // The session's own requests that change modes, by id, until their answer.
        let mut asked: HashMap<String, (String, Value)> = HashMap::new();
        let requests = [
            method::SESSION_NEW,
            method::SESSION_LOAD,
            method::SESSION_RESUME,
            method::SESSION_SET_MODE,
            method::SESSION_SET_CONFIG_OPTION,
        ];
        let mut start = None;
        let found = self.store.scan_kinds(&session.id, &["host_started"], &mut |e| {
            if e.dir == "mux" {
                start = Some(e.seq);
            }
            true
        });
        let Some(start) = start.filter(|_| found.is_ok()) else {
            tracing::warn!(session = %session.id, "its left host's start is not in its log");
            return None;
        };
        // Debug-only test seams: `ACPMUX_TEST_LEFT_HOST_SCAN_FAILS` fails the read (unreadable
        // log); `ACPMUX_TEST_LEFT_HOST_SCAN_EMPTY` reads no record (unlistable segments).
        #[cfg(debug_assertions)]
        let (fails, empty) = (
            std::env::var_os("ACPMUX_TEST_LEFT_HOST_SCAN_FAILS").is_some(),
            std::env::var_os("ACPMUX_TEST_LEFT_HOST_SCAN_EMPTY").is_some(),
        );
        #[cfg(not(debug_assertions))]
        let (fails, empty) = (false, false);
        let scan = |visit: &mut dyn FnMut(crate::store::EventRecord) -> bool| {
            if fails {
                return Err(anyhow::anyhow!("the log could not be read"));
            }
            if empty {
                return Ok(());
            }
            self.store.scan_strict(&session.id, start.saturating_sub(1), visit)
        };
        let mut next = start;
        let mut lost = false;
        let scanned = scan(&mut |e: crate::store::EventRecord| {
            if e.seq != next {
                lost = true;
                return false;
            }
            next += 1;
            let its_own = || {
                e.msg.pointer("/params/_meta/acpmux/subagent").is_none()
                    || own.is_some_and(|own| {
                        known_id(e.msg.pointer("/params/sessionId").and_then(Value::as_str))
                            == Some(own)
                    })
            };
            let text = |v: Option<&Value>| v.and_then(Value::as_str).map(str::to_owned);
            let kind = match e.kind.as_str() {
                "current_mode_update.replay" => "current_mode_update",
                "config_option_update.replay" => "config_option_update",
                kind => kind,
            };
            match (e.dir.as_str(), kind) {
                ("mux", "host_started") => {
                    (modes, mode, options) = (None, None, None);
                    asked.clear();
                }
                ("in", "current_mode_update") if its_own() => {
                    mode = text(e.msg.pointer("/params/update/currentModeId")).or(mode.take());
                }
                ("in", "config_option_update") if its_own() => {
                    if let Some(o) =
                        e.msg.pointer("/params/update/configOptions").filter(|o| !o.is_null())
                    {
                        options = Some(o.clone());
                    }
                }
                ("out", m) if requests.contains(&m) => {
                    if let Some(id) = e.msg.get("id") {
                        let params = e.msg.get("params").cloned().unwrap_or(Value::Null);
                        asked.insert(id.to_string(), (m.to_owned(), params));
                    }
                }
                ("in", "response") => {
                    let Some((m, params)) =
                        e.msg.get("id").and_then(|id| asked.remove(&id.to_string()))
                    else {
                        return true;
                    };
                    let Some(res) = e.msg.get("result") else { return true };
                    match m.as_str() {
                        method::SESSION_SET_MODE => {
                            mode = text(res.get("currentModeId"))
                                .or_else(|| text(res.get("modeId")))
                                .or_else(|| text(params.get("modeId")))
                                .or(mode.take());
                        }
                        method::SESSION_SET_CONFIG_OPTION => {
                            // An answer without its options took the value asked (review 60).
                            match res.get("configOptions").filter(|o| !o.is_null()) {
                                Some(o) => options = Some(o.clone()),
                                None => {
                                    if let Some(asked) = asked_option(&params) {
                                        let mut all = options
                                            .as_ref()
                                            .and_then(Value::as_array)
                                            .cloned()
                                            .unwrap_or_default();
                                        merge_asked_option(&mut all, asked);
                                        options = Some(Value::Array(all));
                                    }
                                }
                            }
                            if params.get("configId").and_then(Value::as_str) == Some("mode") {
                                mode = text(res.get("currentModeId")).or(mode.take());
                            }
                        }
                        _ => {
                            if let Some(m) = res.get("modes").filter(|m| m.is_object()) {
                                modes = Some(m.clone());
                                mode = None;
                            }
                            if let Some(o) = res.get("configOptions").filter(|o| !o.is_null()) {
                                options = Some(o.clone());
                            }
                        }
                    }
                }
                _ => {}
            }
            true
        });
        if let Err(e) = scanned {
            tracing::warn!(session = %session.id, "its left host's log could not be read back: {e:#}");
            return None;
        }
        if lost {
            tracing::warn!(session = %session.id, seq = next, "its left host's log lost a record");
            return None;
        }
        // Read none of the host (review 2 of #26054).
        if next == start {
            tracing::warn!(session = %session.id, "its left host's log read back no record");
            return None;
        }
        Some(FullAccessView {
            argv: Vec::new(),
            mode: mode.or_else(|| text_at(modes.as_ref(), "currentModeId")),
            undeclared_mode: None,
            options: options.as_ref().and_then(Value::as_array).cloned().unwrap_or_default(),
            reported: false,
        })
    }

    /// Ends every agent still in full access under the managed off, under its session's spawn
    /// lock, rechecked there. `off`: the caller's one read (`end_if_runs_full_access`). Lock waits
    /// are bounded (review 1 of #26034); a timed-out end stays pending
    /// (`full_access_end_pending`) for the next start and the background check.
    pub(super) async fn end_every_managed_full_access(&self, off: bool) {
        if !off {
            return;
        }
        let wait = super::shutdown::SHUTDOWN_GRACE * 2;
        for session in self.sessions() {
            if !self.counts_as_full_access(&session).await {
                continue;
            }
            // First fail waiters on an unheard agent: a start awaiting `initialize` holds the spawn lock
            // and its link may have broken while MDM was unset (review 3 of #26059). Bounded slot wait.
            let held = tokio::time::timeout(super::shutdown::SHUTDOWN_GRACE, session.child.lock());
            let child = held.await.ok().and_then(|slot| (*slot).clone());
            if let Some(child) = child.filter(|c| c.host_record().is_some()) {
                child.fail_pending_if_unheard().await;
            }
            let Ok(_spawning) = tokio::time::timeout(wait, session.spawn_lock.lock()).await else {
                tracing::warn!(session = %session.id, "MDM forces full access off: its agent is busy starting or stopping; its end is tried again");
                session.floor.full_access_end_pending.store(true, Ordering::SeqCst);
                self.idle_wake.notify_one();
                continue;
            };
            self.end_if_runs_full_access(&session, off).await;
        }
    }

    /// Ends a full-access session's agent (live child and restart-left hosts) under MDM's off;
    /// the next start asks or refuses (`refuse_pinned_full_access`). An unproven nonce end
    /// (`FullAccessEnd::StillRunning`, review 51 of #23322) or unreadable host records
    /// (`host_record_gone`, review 66) stay marked and are retried.
    pub(super) async fn end_managed_full_access(&self, session: &Session) -> FullAccessEnd {
        // Bounded (review 2 of #26034) so a slow stop blocks no push; retried.
        let wait = super::shutdown::SHUTDOWN_GRACE * 2;
        let Ok(mut slot) = tokio::time::timeout(wait, session.child.lock()).await else {
            tracing::warn!(session = %session.id, "MDM forces full access off: its agent is busy stopping; its end is tried again");
            session.floor.full_access_end_pending.store(true, Ordering::SeqCst);
            self.idle_wake.notify_one();
            return FullAccessEnd::StillRunning;
        };
        let child = slot.take();
        // Inbound-loop reports: earlier ones apply, later drop (`permissions.rs`, reviews 3, 5, 6 of #26052).
        if let Some(child) = &child {
            session.floor.retired_through.fetch_max(child.generation, Ordering::SeqCst);
        }
        drop(slot);
        let ended = child.is_some() || !Self::host_record_gone(&session.id);
        if let Some(child) = &child {
            // Ended on purpose like a stop (reviews 1-3 of #26034): no continuation, failover or open
            // asks; chat goes idle. Marked under `finish_turn`'s lock so a turn end sees it or idles.
            {
                let _held = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
                child.end_on_purpose();
            }
            self.stop_auto_resume(session);
            self.cancel_pending_permissions(session);
            self.idle_unless_closed(session);
        }
        if let Some(child) = child {
            // Dead link: nonce end below (review 27 of #23322).
            let grace = super::shutdown::SHUTDOWN_GRACE;
            if tokio::time::timeout(grace * 2, child.terminate(grace)).await.is_err() {
                tracing::warn!(session = %session.id, "its full-access agent did not end in time; its host is ended");
            }
            // Stopped readers see no exit (review 65 of #23322).
            child.fail_pending().await;
            self.cancel_pending_permissions(session);
        }
        if !Self::host_record_gone(&session.id) {
            self.end_unadopted_host(session).await;
            if !Self::host_record_gone(&session.id) {
                tracing::warn!(session = %session.id, "MDM forces full access off: its full-access agent host did not end; it is not reached until it does");
                self.append(session, "mux", "full_access_end_failed", json!({"reason": "managed"}));
                session.floor.full_access_end_pending.store(true, Ordering::SeqCst);
                return FullAccessEnd::StillRunning;
            }
        }
        session.floor.full_access_end_pending.store(false, Ordering::SeqCst);
        session.floor.unjudged_host.store(false, Ordering::SeqCst);
        // Drop unapplied reports; stale epoch (review 4 of #26052).
        {
            let _m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            session.floor.report_epoch.fetch_add(1, Ordering::SeqCst);
            session.floor.unapplied_full_access.store(0, Ordering::SeqCst);
        }
        // Drop ended agent's undeclared mode, bare answers, full-access values (`replay_config` skips null).
        *session.floor.undeclared_mode.lock().unwrap_or_else(|e| e.into_inner()) = None;
        session.floor.asked_options.lock().unwrap_or_else(|e| e.into_inner()).clear();
        let scrubbed = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            m.config_options.as_mut().is_some_and(|options| {
                options.update_matching(
                    |o| o["currentValue"].as_str().is_some_and(super::start_mode::is_full_access),
                    |o| o["currentValue"] = Value::Null,
                )
            })
        };
        if scrubbed {
            self.save_meta(session);
        }
        if ended {
            // Its turn's end may have set another state meanwhile.
            self.idle_unless_closed(session);
            tracing::info!(session = %session.id, "MDM forces full access off: its full-access agent ended");
            self.append(session, "mux", "full_access_ended", json!({"reason": "managed"}));
        }
        FullAccessEnd::Ended
    }
}

/// As `{"id": configId, "currentValue": value}`.
pub(super) fn asked_option(params: &Value) -> Option<Value> {
    let id = params.get("configId").and_then(Value::as_str)?;
    let value = params.get("value").filter(|v| !v.is_null())?;
    Some(json!({"id": id, "currentValue": value}))
}

/// Upserts `asked` (`asked_option`) by id.
pub(super) fn merge_asked_option(options: &mut Vec<Value>, asked: Value) {
    match options.iter_mut().find(|o| o.get("id") == asked.get("id")) {
        Some(o) => o["currentValue"] = asked["currentValue"].clone(),
        None => options.push(asked),
    }
}

/// Records a `set_config_option` answer (`turns.rs` switch or `replay_config`). A bare answer
/// took the asked value, read by the full-access bound (reviews 60, 61 of #23322); one with
/// options is current. Harness reports never clear it (review 1 of #26058).
pub(super) fn record_option_answer(session: &Session, res: &Value, asked: Option<Value>) {
    let mut kept = session.floor.asked_options.lock().unwrap_or_else(|e| e.into_inner());
    match res.get("configOptions").and_then(Value::as_array) {
        Some(reported) => kept.retain(|o| !reported.iter().any(|r| r.get("id") == o.get("id"))),
        None => {
            if let Some(asked) = asked {
                merge_asked_option(&mut kept, asked);
            }
        }
    }
}

impl Hub {
    /// `session` is idle unless it was closed.
    fn idle_unless_closed(&self, session: &Session) {
        if session.status() != SessionStatus::Closed {
            self.set_status(session, NotWaiting::Idle);
        }
    }
}

/// The string at `key` of an object, if any.
fn text_at(v: Option<&Value>, key: &str) -> Option<String> {
    v.and_then(|v| v.get(key)).and_then(Value::as_str).map(str::to_owned)
}

/// Whether a harness `session/update` reports the session's own (not a subagent's) full access;
/// tap counts it, applying uncounts (`FloorState::unapplied_full_access`).
pub(super) fn own_full_access_report(session: &Session, params: &Value) -> bool {
    StartReports::reports_full_access(params)
        && !params["sessionId"].as_str().is_some_and(|sid| {
            session.subagents.lock().unwrap_or_else(|e| e.into_inner()).owns(sid)
        })
}

/// What `end_if_runs_full_access` did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum FullAccessEnd {
    /// The agent does not run in full access (or MDM does not force it off).
    NotInFullAccess,
    /// It ran in full access and has ended.
    Ended,
    /// Nonce end failed; host may still run. Retried.
    StillRunning,
}

#[cfg(test)]
thread_local! {
    /// Test seam (review 75): runs right after a start read MDM's off.
    pub(super) static AFTER_OFF_COUNT: std::cell::Cell<Option<fn(&Hub)>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
thread_local! {
    /// Mid-read seam (review 3 of #26052).
    pub(super) static BETWEEN_VIEW_READS: std::cell::Cell<Option<fn(&Session)>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
fn between_view_reads(session: &Session) {
    if let Some(f) = BETWEEN_VIEW_READS.take() {
        f(session);
    }
}

#[cfg(test)]
fn after_off_count(hub: &Hub) {
    if let Some(f) = AFTER_OFF_COUNT.take() {
        f(hub);
    }
}

#[cfg(test)]
thread_local! {
    /// Entry of `ensure_child`/`handle_permission_for` (review 123).
    pub(super) static AT_OPERATION_ENTRY: std::cell::Cell<Option<fn(&Hub)>> = const { std::cell::Cell::new(None) };
}

/// Runs the `AT_OPERATION_ENTRY` seam, once.
#[cfg(test)]
pub(super) fn operation_entry(hub: &Hub) {
    if let Some(f) = AT_OPERATION_ENTRY.take() {
        f(hub);
    }
}

/// Pool starts, for `Hub::claim_blip_seam`.
#[cfg(debug_assertions)]
pub(super) static POOL_STARTS: std::sync::LazyLock<tokio::sync::watch::Sender<u64>> =
    std::sync::LazyLock::new(|| tokio::sync::watch::channel(0).0);

impl Hub {
    /// After a claim reads MDM's off: `ACPMUX_TEST_OFF_BLIP_FILE` blips it once; "then-start"
    /// waits ≤10 s for a pooled start (reviews 121, 122 and 124 of #23322).
    #[cfg(debug_assertions)]
    pub(super) async fn claim_blip_seam(&self) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_OFF_BLIP_FILE") else { return };
        let Ok(what) = std::fs::read_to_string(&file) else { return };
        let mut starts = POOL_STARTS.subscribe();
        let seen = *starts.borrow_and_update();
        if std::fs::remove_file(file).is_err() {
            return;
        }
        self.update_start_mode_state(None, |s| s.full_access_managed = Some(false));
        self.update_start_mode_state(None, |s| s.full_access_managed = None);
        if what.trim() == "then-start" {
            let begun = starts.wait_for(|n| *n > seen);
            let _ = tokio::time::timeout(std::time::Duration::from_secs(10), begun).await;
        }
    }

    /// `ACPMUX_TEST_OFF_BLIP_FILE` blips MDM's off once after the next pooled start reads it
    /// (reviews 73, 75 and 77 of #23322).
    #[cfg(debug_assertions)]
    pub(super) fn off_blip_seam(&self) {
        let Some(file) = std::env::var_os("ACPMUX_TEST_OFF_BLIP_FILE") else { return };
        if std::fs::remove_file(file).is_ok() {
            self.update_start_mode_state(None, |s| s.full_access_managed = Some(false));
            self.update_start_mode_state(None, |s| s.full_access_managed = None);
        }
    }
}

/// An operation's one read of MDM's off: on if off at start or begun since, even if unset
/// (reviews 71, 73, 75, 77 of #23322). Pooled entries keep `Pooled::started`'s.
#[derive(Clone)]
pub(super) struct OffLatch {
    offs: tokio::sync::watch::Receiver<u64>,
    seen: u64,
    was_off: bool,
}

impl OffLatch {
    /// Takes no start-mode lock; pool-lock safe (review 76).
    pub(super) fn off(&self) -> bool {
        self.was_off || self.began()
    }

    /// Off began since read, even if unset after. Lock-free.
    pub(super) fn began(&self) -> bool {
        *self.offs.borrow() != self.seen
    }

    /// Earlier of two reads, on if either is (counts only grow). Joins pooled and chat reads
    /// (review 122 of #23322).
    pub(super) fn merge(&self, other: &OffLatch) -> OffLatch {
        let seen = self.seen.min(other.seen);
        let was_off = (self.seen == seen && self.was_off) || (other.seen == seen && other.was_off);
        OffLatch { offs: self.offs.clone(), seen, was_off }
    }

    /// Settings file under MDM's off as seen (`Hub::full_access_allowed`).
    pub(super) fn allows_full_access(&self) -> bool {
        full_access_allowed_by(
            self.off().then_some(false),
            super::start_mode::file_allows_full_access(),
        )
    }

    /// Resolves on a full-access report (`any`) under `off`; else the start's timeout ends it.
    pub(super) async fn reported_under_off(
        &self,
        reported: &tokio::sync::Notify,
        any: impl Fn() -> bool,
    ) {
        let mut offs = self.offs.clone();
        loop {
            let began = *offs.borrow_and_update() != self.seen;
            if (self.was_off || began) && any() {
                return;
            }
            tokio::select! {
                changed = offs.changed() => if changed.is_err() { break },
                () = reported.notified() => {}
            }
        }
        std::future::pending().await
    }
}

/// Off count (`Hub::full_access_off_now`) since `probe_bound`.
pub(super) struct OffWatch {
    offs: tokio::sync::watch::Receiver<u64>,
    seen: u64,
}

/// Resolves on MDM's off for a `bound` probe (`probe_bound`), including earlier offs; never
/// unbound.
pub(super) async fn full_access_forced_off(bound: Option<&mut OffWatch>) {
    if let Some(OffWatch { offs, seen }) = bound
        && offs.wait_for(|n| *n != *seen).await.is_ok()
    {
        return;
    }
    std::future::pending().await
}

#[cfg(test)]
#[path = "full_access_bound_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "one_read_tests.rs"]
mod one_read_tests;
