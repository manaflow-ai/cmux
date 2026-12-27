//! A held chat: it takes no turn until the person asks for it. `acpmux session hold NAME`
//! (`_acpmux/session_hold {sessionId, held: true}`) and `acpmux session release NAME`
//! (`held: false`); `acpmux session hold --fleet --allow A,B` and `acpmux session release
//! --fleet` hold every chat on this machine but the allowlisted ones (`_acpmux/fleet_hold`).
//!
//! Leo, 2026-11-23: "PLEASE make sure the sessions STAY PAUSED IF NONESSENTIAL", "RIGHT NOW I
//! THINK THEY KEEP WAKING". A stopped chat starts again on any prompt: a merge notice, an inbox
//! notice, a background task's end, another agent's relay. 53 of about 860 stopped chats were
//! awake again within 1 to 3 hours.
//!
//! - What a hold keeps: every prompt no connection proved the person's
//!   (`PromptOptions::persons_own`): another agent's message, a tool's notice, its own
//!   background task's end, a workflow step, a loop. Each goes into the chat's inbox, whole and
//!   searchable, as a surge-held message (`inbox_surge.rs`), and no turn starts: the prompt is
//!   answered `end_turn` with `sessionHeld` in its receipt. acpmux's own inbox notice and digest,
//!   which only point at messages already in the inbox, are dropped. A continuation that only
//!   waits out a usage limit (`after_turn`) is refused.
//! - Nor does a daemon start run what a held chat's log left queued (`resume_restored`): it waits
//!   in place, as in a protected folder (`protected_hold.rs`).
//! - A stop holds the chat (`hold_stopped`): a stopped chat stays stopped until its person's
//!   prompt or `session release`; opening a stopped chat in the app keeps its hold.
//! - What wakes it: the person's own prompt, the person opening the chat in the app (a visible
//!   attach or view from the app or a proven person connection), or `session release`. Each lifts
//!   the hold (`release`), so the chat then runs as any other; under a fleet hold it is marked
//!   released, so the fleet hold no longer applies to it, until it is held again.
//! - A fleet hold also refuses `session/new` for a name not on its allowlist, unless the person
//!   asks for the chat (`Hub::fleet_hold_refuses_new`).
//! - An allowlist entry `harness:FAMILY` lets every chat of that harness family run and start,
//!   whatever its name. Leo, 2026-12-08: "let's pause the claudes running on 21/22/23/16/34" /
//!   "the codexes can continue": a hold kept by names alone refused each new Codex lane the
//!   fleet's Codex fill started, as its names were not on the list.
//! - `session hold` also pauses the chat's agent when it is idle (`pause.rs`): a harness still
//!   running could start a turn of its own (a Claude Code task notification) that acpmux cannot
//!   fence. A busy chat is held all the same; its running turn ends as it would.
//!
//! The chat's hold is its tag [`TAG`] (`on`, or `released` to exempt it from a fleet hold), so it
//! outlives a daemon restart. The fleet hold is [`FILE`] in the acpmux home, read again when it
//! changes.

use super::*;
use std::path::PathBuf;
use std::sync::atomic::Ordering;

/// The tag on a held chat: [`HELD`], or [`RELEASED`] for one let go under a fleet hold.
pub const TAG: &str = "acpmux.sessionHold";
const HELD: &str = "on";
/// Held as [`HELD`] since a target-only machine moved the chat here (`mesh_target_only.rs`): reading
/// it does not let it go, only the person's own prompt or release ([`moved_hold_check`]).
pub(super) const HELD_MOVED: &str = "moved";
const RELEASED: &str = "released";
/// The fleet hold, in the acpmux home.
pub const FILE: &str = "fleet-hold.json";
/// The allowlist entry prefix that names a harness family, not a chat: `harness:codex`.
pub const HARNESS_ENTRY: &str = "harness:";

/// A chat's harness family: its profile's declared family, else its harness name.
fn family_of(session: &Session) -> String {
    session.read_meta(|m| m.family.clone().unwrap_or_else(|| m.harness.clone()))
}
/// Listed in `initialize`'s `_meta.acpmux.features`.
pub(crate) const FEATURE: &str = "sessionHold";

/// The fleet hold as its file holds it.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FleetHold {
    pub on: bool,
    /// Chat names (or ids) it lets run: `NAME` exactly, `PREFIX*` a prefix, `*TERM*` any name
    /// containing TERM, in any case (the coordinators' KEEP list is such terms), and
    /// `harness:FAMILY` every chat of that harness family (`harness:codex`), in any case.
    #[serde(default)]
    pub allow: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default)]
    pub at: u64,
    /// When it lifts by itself (ms since the epoch); none: it stays until released. A hold
    /// left behind by a run that ended silently idled every chat on a host (2026-11-25), so
    /// `session hold --fleet` sets one ([`DEFAULT_FOR_MS`] unless `--for` says otherwise).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<u64>,
    /// Who set it: the caller session's name or id, else `person`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub by: Option<String>,
    /// The order its chats thaw in when it lifts (RFD 0177 piece 4, the cgroup freezer's thaw):
    /// entries as in `allow`; a chat thaws at its first matching entry, the rest after, by name.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub thaw_order: Vec<String>,
}

/// How long a fleet hold lasts when `--for` names no time: long enough for a night's triage,
/// short enough that a forgotten one does not hold a host's chats for days.
pub const DEFAULT_FOR_MS: u64 = 12 * 60 * 60 * 1000;

impl FleetHold {
    /// Whether it holds at `now_ms`: on, and not past its `until`. A hold an older acpmux wrote
    /// (no `until`, no `by`) lifts [`DEFAULT_FOR_MS`] after it was set: those are the leftovers
    /// that held hosts' chats silently. `--for never` (no `until`, a `by`) stays.
    pub fn active(&self, now_ms: u64) -> bool {
        self.on && now_ms < self.lifts_at()
    }

    /// When it lifts by itself (ms since the epoch); `u64::MAX`: never.
    pub fn lifts_at(&self) -> u64 {
        match (self.until, &self.by) {
            (Some(until), _) => until,
            (None, Some(_)) => u64::MAX,
            (None, None) => self.at.saturating_add(DEFAULT_FOR_MS),
        }
    }

    /// Whether the allowlist lets chat `name` (id `id`) run.
    pub fn allows(&self, name: &str, id: &str) -> bool {
        self.allow.iter().any(|a| entry_matches(a, name, id))
    }

    /// Whether the allowlist lets chat `name` (id `id`) of harness family `family` run: by its
    /// name, or by a `harness:FAMILY` entry.
    pub fn admits(&self, name: &str, id: &str, family: Option<&str>) -> bool {
        self.allows(name, id) || family.is_some_and(|f| self.allows_family(f))
    }

    /// Whether a `harness:FAMILY` entry names `family`, in any case.
    pub fn allows_family(&self, family: &str) -> bool {
        !family.is_empty()
            && self.allow.iter().any(|a| {
                a.strip_prefix(HARNESS_ENTRY).is_some_and(|f| f.trim().eq_ignore_ascii_case(family))
            })
    }

    /// Where chat `name` (id `id`) thaws: the index of its first `thaw_order` entry, or after
    /// all of them.
    pub fn thaw_rank(&self, name: &str, id: &str) -> usize {
        self.thaw_order
            .iter()
            .position(|a| entry_matches(a, name, id))
            .unwrap_or(self.thaw_order.len())
    }
}

/// An allowlist or thaw-order entry: `NAME` (or id) exactly, `PREFIX*` a prefix, `*TERM*` any
/// name containing TERM, in any case.
fn entry_matches(entry: &str, name: &str, id: &str) -> bool {
    if entry.starts_with(HARNESS_ENTRY) {
        return false;
    }
    match entry.strip_suffix('*') {
        Some(rest) => match rest.strip_prefix('*') {
            Some(term) => !term.is_empty() && name.to_lowercase().contains(&term.to_lowercase()),
            None => name.starts_with(rest) || id.starts_with(rest),
        },
        None => entry == name || entry == id,
    }
}

/// The longest the thaw task sleeps before it reads an active fleet hold again (a hold the host
/// slept through thaws within this), or, with no watch on its file, any hold another tool wrote.
pub const THAW_POLL_MS: u64 = 60_000;

/// How long the thaw task sleeps before it reads the fleet hold again, at `now` (ms since the
/// epoch): to the active hold's lift, within [`THAW_POLL_MS`]. `None`: no timer, until a wake.
/// `file_watched`: a change of the hold's file wakes the task.
pub(crate) fn thaw_sleep_ms(hold: &FleetHold, now: u64, file_watched: bool) -> Option<u64> {
    if hold.active(now) {
        Some(hold.lifts_at().saturating_sub(now).min(THAW_POLL_MS))
    } else {
        (!file_watched).then_some(THAW_POLL_MS)
    }
}

#[cfg(target_os = "macos")]
type FleetHoldWatch = crate::agent_host::record_watch::DirWatch;
#[cfg(not(target_os = "macos"))]
type FleetHoldWatch = ();

/// The fleet hold a daemon read last, by the file's modification time.
#[derive(Default)]
pub(crate) struct FleetHoldCache {
    /// Tests: the file to read instead of the one in the acpmux home.
    pub(crate) path: Option<PathBuf>,
    read: Option<(Option<std::time::SystemTime>, FleetHold)>,
}

impl FleetHoldCache {
    fn path(&self) -> PathBuf {
        self.path.clone().unwrap_or_else(|| crate::config::home().join(FILE))
    }

    fn get(&mut self) -> FleetHold {
        // A test hub never reads the machine's own fleet hold.
        if cfg!(test) && self.path.is_none() {
            return FleetHold::default();
        }
        let path = self.path();
        let mtime = std::fs::metadata(&path).and_then(|m| m.modified()).ok();
        if let Some((at, hold)) = &self.read
            && *at == mtime
        {
            return hold.clone();
        }
        let hold = mtime
            .and_then(|_| std::fs::read(&path).ok())
            .and_then(|b| serde_json::from_slice::<FleetHold>(&b).ok())
            .unwrap_or_default();
        self.read = Some((mtime, hold.clone()));
        hold
    }

    fn put(&mut self, hold: &FleetHold) -> std::io::Result<()> {
        let path = self.path();
        if let Some(dir) = path.parent() {
            crate::home_fs::create_dirs(dir)?;
        }
        let tmp = path.with_extension("json.tmp");
        crate::home_fs::write(&tmp, serde_json::to_vec_pretty(hold).unwrap_or_default())?;
        crate::home_fs::rename(&tmp, &path)?;
        self.read = None;
        Ok(())
    }
}

/// The allowlist `session hold --fleet` sets: `current` plus `add`, in order, each entry once,
/// or `set` (`--set-allow`) plus `add` when it is given. `--allow` only ever adds, so admitting
/// one more session never drops the ones already allowed.
pub fn next_allow(current: &[String], set: Option<&[String]>, add: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for a in set.unwrap_or(current).iter().chain(add) {
        let a = a.trim();
        if !a.is_empty() && !out.iter().any(|o| o == a) {
            out.push(a.to_owned());
        }
    }
    out
}

fn tag_of(session: &Session) -> Option<String> {
    session
        .meta
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .tags
        .get(TAG)
        .map(|t| t.value.clone())
}

/// Refuses request `m` with `params` when it would end the hold of a chat another machine wrote
/// ([`HELD_MOVED`]), or replace it with one a program can end: a release, or a change of its tag.
/// Asked of a connection that is not the person's (`person.rs` `person_check`).
pub(super) fn moved_hold_check(hub: &Hub, m: &str, params: &Value) -> Result<(), RpcError> {
    let asks = match m {
        method::MUX_SESSION_HOLD => params.get("held") == Some(&Value::Bool(false)),
        method::MUX_TAG => {
            params.pointer(&format!("/set/{TAG}")).is_some()
                || params
                    .get("remove")
                    .and_then(Value::as_array)
                    .is_some_and(|a| a.iter().any(|k| k.as_str() == Some(TAG)))
        }
        _ => false,
    };
    let session = || hub.resolve(crate::server::session_key(params).ok()?).ok();
    if asks && session().is_some_and(|s| tag_of(&s).as_deref() == Some(HELD_MOVED)) {
        return Err(person::person_required("continuing a chat that came from another machine"));
    }
    Ok(())
}

/// Whether a prompt only points at messages already in the inbox: acpmux's inbox notice or digest.
fn points_at_inbox(provenance: Option<&Value>) -> bool {
    super::inbox::is_notice(provenance) || super::digest::inbox_digest::is_digest(provenance)
}

/// Whether the prompt is its person's ask to run a held chat. Their own message does not bring an
/// archived chat back: they unarchive it first.
pub(in crate::hub) fn lifts(session: &Session, opts: &PromptOptions) -> bool {
    opts.after_turn.is_none()
        && (opts.human_authenticated
            || (opts.persons_own && !super::inactive_archive::is_archived(session)))
}

/// What a stopped chat answers a message not proven its person's.
fn stopped_error(session: &Session) -> RpcError {
    let closed = super::queue::closed_error(session);
    // A chat that moved, or is moving, still says where to.
    if closed.data.as_ref().and_then(|d| d.get("reason")) != Some(&json!("session.closing")) {
        return closed;
    }
    RpcError::invalid_params("This chat was stopped, so your message was not sent. The person it belongs to can continue it.")
        .with_data(json!({"reason": "session_held", "closing": true, "sessionId": session.id}))
}

/// What a held chat answers its owner's terminal.
fn terminal_error(session: &Session, stopped: bool) -> RpcError {
    if stopped {
        let error = stopped_error(session);
        if error.data.as_ref().and_then(|d| d.get("reason")) != Some(&json!("session_held")) {
            return error;
        }
    }
    if tag_of(session).as_deref() == Some(HELD_MOVED) {
        // `session release` cannot end this one either (`moved_hold_check`).
        return RpcError::invalid_params(
            "This chat came from another machine and waits for you, so your message was not sent. To continue it, send a message in the cmux app.",
        )
        .with_data(json!({"reason": "session_held", "closing": false, "sessionId": session.id}));
    }
    let state = if stopped { "stopped" } else { "on hold" };
    // People copy the command into a shell: a name a shell would read otherwise gives way to the id.
    let plain = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.');
    let name = session.read_meta(|m| m.name.clone());
    let name = if name.starts_with(|c: char| c.is_ascii_alphanumeric()) && name.chars().all(plain) {
        name
    } else {
        session.id.clone()
    };
    RpcError::invalid_params(format!(
        "This chat is {state}, so your message was not sent. To continue it, run `acpmux session release {name}`, then send it again."
    ))
    .with_data(json!({"reason": "session_held", "closing": stopped, "sessionId": session.id}))
}

impl Hub {
    pub(crate) fn fleet_hold(&self) -> FleetHold {
        self.fleet_hold.lock().unwrap_or_else(|e| e.into_inner()).get()
    }

    /// The fleet hold as `daemon status` and `session info` show it, when it holds now: who set
    /// it, why, since and until when, and how many chats it holds. None when off or expired.
    pub(crate) fn fleet_hold_shown(&self) -> Option<Value> {
        let fleet = self.fleet_hold();
        if !fleet.active(now_ms()) {
            return None;
        }
        let held = self.sessions().iter().filter(|s| self.session_held(s)).count();
        let mut shown = json!(fleet);
        shown.set("held", json!(held));
        Some(shown)
    }

    /// Whether `session` is held: its own hold, or the fleet hold when the allowlist does not
    /// name it and it was not released under it.
    pub(crate) fn session_held(&self, session: &Session) -> bool {
        match tag_of(session).as_deref() {
            Some(HELD | HELD_MOVED) => true,
            Some(RELEASED) => false,
            _ => {
                let fleet = self.fleet_hold();
                fleet.active(now_ms())
                    && !fleet.admits(
                        &session.read_meta(|m| m.name.clone()),
                        &session.id,
                        Some(&family_of(session)),
                    )
            }
        }
    }

    /// `_acpmux/session_hold {sessionId, held}`: holds `session` (and pauses its agent when
    /// idle), or releases it, which runs what its log left queued.
    pub(crate) async fn set_session_hold(
        self: &Arc<Self>,
        session: &Arc<Session>,
        held: bool,
    ) -> Result<Value, RpcError> {
        let was = self.session_held(session);
        let mut set = serde_json::Map::new();
        let value = match (held, tag_of(session).as_deref()) {
            (true, Some(HELD_MOVED)) => HELD_MOVED,
            (true, _) => HELD,
            (false, _) => RELEASED,
        };
        set.insert(TAG.to_owned(), json!(value));
        self.set_tags_answered(session, Some(&set), &[], None)?;
        if was != held {
            self.append(session, "mux", "session_hold", json!({"held": held}));
        }
        let mut answer = json!({"sessionId": session.id, "held": held, "was": was});
        if held {
            // Best effort: a busy chat is held all the same.
            let paused = self.pause(session).await.ok();
            answer.set(
                "paused",
                json!(
                    paused.is_some_and(|p| p.get("paused").and_then(Value::as_bool) == Some(true))
                ),
            );
        } else if was {
            self.resume_restored(std::slice::from_ref(session));
        }
        Ok(answer)
    }

    /// A stopped chat stays stopped: `acpmux session stop` (or the app's Stop) holds it, so no
    /// agent's message, tool notice, peer relay or background task's end reopens it. Only the
    /// person's own prompt or `session release` runs it again. Leo: "hmm we may have too many
    /// sessions right now on my machine. im running out of cpu!" Stopped chats ran again within
    /// the hour: a bounce notice, a peer's relayed notice and a background task's end each
    /// reopened one.
    pub(crate) async fn hold_stopped(self: &Arc<Self>, session: &Arc<Session>) {
        if session.status() != SessionStatus::Closed || session.purged.load(Ordering::SeqCst) {
            return;
        }
        let _ = self.set_session_hold(session, true).await;
    }

    /// `stop_why`, then holds the chat. A conditional stop (the idle reaper's `--if-idle`) keeps a
    /// stopped chat's reopen-on-prompt, so a coordinator's later send still lands; any other stop
    /// holds it (`hold_stopped`).
    pub(crate) async fn stop_then_hold(
        self: &Arc<Self>,
        session: &Arc<Session>,
        purge: bool,
        condition: stop_if_idle::StopCondition,
        why: crate::close_why::CloseWhy,
        params: &Value,
    ) -> Result<(), RpcError> {
        let soft = stop_if_idle::StopCondition::asked(params);
        self.stop_why(session, purge, condition, why).await?;
        if !purge && !soft {
            self.hold_stopped(session).await;
        }
        Ok(())
    }

    /// The person opened `session` in the app (an attach or view): an open chat's hold lifts, as
    /// with their prompt. A stopped one keeps it: reading a stopped chat is no ask to run it, and
    /// lifting it let the next notice reopen the chat. Their prompt still lifts it. So does one a
    /// target-only machine moved here ([`HELD_MOVED`]).
    pub(crate) fn release_for_view(self: &Arc<Self>, session: &Arc<Session>) {
        if session.status() == SessionStatus::Closed
            || tag_of(session).as_deref() == Some(HELD_MOVED)
        {
            return;
        }
        self.release_session_hold_for_person(session);
    }

    /// The person asked for `session` (their prompt, or opened it in the app): a hold lifts.
    pub(crate) fn release_session_hold_for_person(self: &Arc<Self>, session: &Arc<Session>) {
        if !self.session_held(session) {
            return;
        }
        let mut set = serde_json::Map::new();
        set.insert(TAG.to_owned(), json!(RELEASED));
        if self.set_tags_answered(session, Some(&set), &[], None).is_ok() {
            tracing::info!(session = %session.id, "the person asked for a held chat: released");
            self.append(session, "mux", "session_hold", json!({"held": false, "by": "person"}));
            self.resume_restored(std::slice::from_ref(session));
        }
    }

    /// `_acpmux/fleet_hold {on, allow?, reason?}` sets the fleet hold; with no `on`, reads it.
    /// A chat's own tag stays as it is when the fleet hold changes.
    pub(crate) fn set_fleet_hold(&self, params: &Value) -> Result<Value, RpcError> {
        let mut cache = self.fleet_hold.lock().unwrap_or_else(|e| e.into_inner());
        let Some(on) = params.get("on").and_then(Value::as_bool) else {
            // A read says what holds now: a hold past its `until` reads `on: false`, as `--status` prints
            // "fleet hold off". 2026-12-09: `--json` kept `on: true` and lane-place refused Claude starts on
            // a host for a hold that had lapsed.
            let mut hold = cache.get();
            hold.on = hold.active(now_ms());
            return Ok(json!({"fleetHold": hold}));
        };
        let allow = params
            .get("allow")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default();
        let reason = params.get("reason").and_then(Value::as_str).map(str::to_owned);
        let by = params.get("by").and_then(Value::as_str).map(str::to_owned);
        let at = now_ms();
        // `thawOrder`: absent, a hold that is on keeps the one it had.
        let thaw_order = match params.get("thawOrder").and_then(Value::as_array) {
            Some(a) => a.iter().filter_map(Value::as_str).map(str::to_owned).collect(),
            None => {
                let was = cache.get();
                if on && was.active(at) { was.thaw_order } else { Vec::new() }
            }
        };
        // `forMs`: 0 keeps it until released; absent, [`DEFAULT_FOR_MS`].
        let for_ms = params.get("forMs").and_then(Value::as_u64).unwrap_or(DEFAULT_FOR_MS);
        let until = (on && for_ms > 0).then(|| at.saturating_add(for_ms));
        let hold = FleetHold { on, allow, reason, at, until, by, thaw_order };
        cache
            .put(&hold)
            .map_err(|e| RpcError::internal(format!("could not write the fleet hold: {e}")))?;
        drop(cache);
        // The thaw task lets go what this no longer holds (`start_fleet_thaw`).
        self.fleet_thaw.notify_one();
        tracing::info!(on, allow = ?hold.allow, "fleet hold set");
        let held =
            if on { self.sessions().iter().filter(|s| self.session_held(s)).count() } else { 0 };
        Ok(json!({"fleetHold": hold, "held": held}))
    }

    /// Wakes the thaw task when the fleet hold's file changes (its identity, size or time): the
    /// folder's entries are watched, as the file is written by rename. None off macOS, or when
    /// the watch cannot start: then the task keeps its bounded look ([`THAW_POLL_MS`]).
    fn watch_fleet_hold_file(self: &Arc<Self>) -> Option<FleetHoldWatch> {
        #[cfg(target_os = "macos")]
        {
            let file = {
                let cache = self.fleet_hold.lock().unwrap_or_else(|e| e.into_inner());
                // A test hub never reads (nor watches) the machine's own fleet hold.
                if cfg!(test) && cache.path.is_none() {
                    return None;
                }
                cache.path()
            };
            let dir = file.parent()?.to_path_buf();
            crate::home_fs::create_dirs(&dir).ok()?;
            let stamp = |file: &std::path::Path| {
                use std::os::unix::fs::MetadataExt;
                let m = std::fs::symlink_metadata(file).ok()?;
                Some((m.dev(), m.ino(), m.size(), m.mtime(), m.mtime_nsec()))
            };
            let mut last = stamp(&file);
            let hub = Arc::downgrade(self);
            crate::agent_host::record_watch::DirWatch::start(&[dir], move || {
                let now = stamp(&file);
                if now != last {
                    last = now;
                    let Some(hub) = hub.upgrade() else { return true };
                    hub.fleet_thaw.notify_one();
                }
                false
            })
        }
        #[cfg(not(target_os = "macos"))]
        None
    }

    /// The chats the fleet hold holds now, by id: no hold of their own, and not allowed.
    pub(crate) fn fleet_held_ids(&self) -> std::collections::HashSet<String> {
        let fleet = self.fleet_hold();
        if !fleet.active(now_ms()) {
            return std::collections::HashSet::new();
        }
        self.session_handles()
            .into_iter()
            .filter(|s| {
                tag_of(s).is_none()
                    && !fleet.admits(&s.read_meta(|m| m.name.clone()), &s.id, Some(&family_of(s)))
            })
            .map(|s| s.id.clone())
            .collect()
    }

    /// The thaw: the chats in `was` (fleet-held then) that nothing holds now and that no
    /// release of their own let go, resumed as `session release` resumes one (what their log
    /// left queued, what their inbox kept), in `order`'s thaw order. Returns their names, in
    /// that order. A hold that froze a host used to need a lane's action to thaw it
    /// (RFD 0177, "a freeze with no thaw").
    pub(crate) fn thaw_fleet(
        self: &Arc<Self>,
        was: &std::collections::HashSet<String>,
        order: &FleetHold,
    ) -> Vec<String> {
        if was.is_empty() {
            return Vec::new();
        }
        let mut thaw: Vec<(usize, String, Arc<Session>)> = self
            .session_handles()
            .into_iter()
            .filter(|s| was.contains(&s.id) && tag_of(s).is_none() && !self.session_held(s))
            .map(|s| {
                let name = s.read_meta(|m| m.name.clone());
                (order.thaw_rank(&name, &s.id), name, s)
            })
            .collect();
        thaw.sort_by(|a, b| (a.0, &a.1, &a.2.id).cmp(&(b.0, &b.1, &b.2.id)));
        for (_, _, s) in &thaw {
            self.append(s, "mux", "session_hold", json!({"held": false, "by": "fleet"}));
        }
        let sessions: Vec<Arc<Session>> = thaw.iter().map(|t| t.2.clone()).collect();
        self.resume_restored(&sessions);
        thaw.into_iter().map(|t| t.1).collect()
    }

    /// One task thaws what the fleet hold lets go: at its `until`, on a release or a narrower
    /// hold (`set_fleet_hold` wakes it), and within [`THAW_POLL_MS`] of a file another tool
    /// wrote. Each lift logs `fleet hold thawed N` with the names in thaw order.
    pub(crate) fn start_fleet_thaw(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        crate::supervise::restarting("fleet-thaw", &self.fatal, move || {
            let weak = weak.clone();
            async move {
                let Some(hub) = weak.upgrade() else { return };
                hub.wait_startup().await;
                // A hold another tool writes to the file wakes the task: with no hold, no timer.
                let watch = hub.watch_fleet_hold_file();
                let watched = watch.is_some();
                let mut was = hub.fleet_held_ids();
                loop {
                    let rearm = hub.fleet_thaw.notified();
                    // The hold as it was: its thaw order is the one that lifts.
                    let hold = hub.fleet_hold();
                    let sleep = async {
                        match thaw_sleep_ms(&hold, now_ms(), watched) {
                            Some(ms) => {
                                tokio::time::sleep(std::time::Duration::from_millis(ms)).await
                            }
                            None => std::future::pending().await,
                        }
                    };
                    tokio::select! {
                        () = hub.shutdown.notified() => break,
                        () = rearm => {}
                        () = sleep => {}
                    }
                    let thawed = hub.thaw_fleet(&was, &hold);
                    if !thawed.is_empty() {
                        tracing::info!("fleet hold thawed {}: {}", thawed.len(), thawed.join(" "));
                    }
                    was = hub.fleet_held_ids();
                }
            }
        });
    }

    /// The refusal of a new chat named `name` (harness family `family`) while the fleet hold is
    /// on and its allowlist names neither. The person's own ask passes.
    pub(crate) fn fleet_hold_refuses_new(
        &self,
        name: Option<&str>,
        family: Option<&str>,
        person: bool,
    ) -> Option<RpcError> {
        if person {
            return None;
        }
        let fleet = self.fleet_hold();
        let name = name.unwrap_or_default();
        if !fleet.active(now_ms())
            || (!name.is_empty() && fleet.allows(name, ""))
            || family.is_some_and(|f| fleet.allows_family(f))
        {
            return None;
        }
        Some(
            RpcError::invalid_params(format!(
                "fleet_hold: this machine's sessions are held{}; `{}` is not on the allowlist. `acpmux session release --fleet` lifts the hold, or `acpmux session hold --fleet --allow NAME` adds it to the allowlist",
                fleet.reason.as_deref().map(|r| format!(" ({r})")).unwrap_or_default(),
                if name.is_empty() { "a session with no name" } else { name },
            ))
            .with_data(json!({"reason": "fleet_hold", "allow": fleet.allow})),
        )
    }

    /// A prompt into a held chat that is not the person's: kept in its inbox, no turn
    /// (module docs). `None` when the prompt goes on as usual.
    pub(in crate::hub) fn hold_for_session_hold(
        &self,
        session: &Arc<Session>,
        prompt_id: &str,
        client: &str,
        blocks: &[Value],
        opts: &PromptOptions,
    ) -> Result<Option<Value>, RpcError> {
        if !self.session_held(session) || lifts(session, opts) {
            return Ok(None);
        }
        if opts.persons_own
            || (opts.unproven_owner && super::inactive_archive::is_archived(session))
        {
            return Err(RpcError::invalid_params(
                "This chat is archived. Unarchive it to continue.",
            )
            .with_data(json!({"reason": "session_archived", "sessionId": session.id})));
        }
        if opts.steer_only && opts.interrupt_turn.is_some() {
            return Err(super::turn_cap::steer_unavailable(false));
        }
        if opts.after_turn.is_some() {
            return Err(RpcError::invalid_params(
                "session_held: a held session takes no continuation; `acpmux session release` lets it run",
            )
            .with_data(json!({"reason": "session_held", "sessionId": session.id})));
        }
        let provenance = opts.provenance.as_ref();
        if points_at_inbox(provenance) {
            return Ok(Some(json!({"sessionId": session.id, "promptId": prompt_id,
                "sessionHeld": true, "dropped": true, "queued": false})));
        }
        let stopped =
            session.status() == SessionStatus::Closed && tag_of(session).as_deref() == Some(HELD);
        // The owner's terminal, which proves no person: in the inbox their words would wait where
        // nobody looks for them.
        if opts.unproven_owner {
            return Err(terminal_error(session, stopped));
        }
        if stopped {
            return Err(stopped_error(session));
        }
        let from = super::digest::agent_sender(provenance, opts.agent.as_deref())
            .or_else(|| {
                provenance
                    .and_then(|p| p.pointer("/notice/sender"))
                    .and_then(Value::as_str)
                    .map(str::to_owned)
            })
            .unwrap_or_else(|| client.to_owned());
        let mut receipt = self.hold_in_inbox(session, prompt_id, client, blocks, opts, from)?;
        receipt.set("sessionHeld", json!(true));
        Ok(Some(receipt))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "session_hold_tests.rs"]
mod tests;
