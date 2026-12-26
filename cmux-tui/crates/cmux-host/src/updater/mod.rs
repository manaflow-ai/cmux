//! A Cloud machine keeps its machine software (cmux-tui: the session host,
//! acpmux, the Cloud receiver and `cmux host` itself, plus cmux-tui-hook)
//! on the newest feat-cmux-next build by itself, with no image bake in the
//! way (plans/cmux-next/vm-image.md 4.5). The image is a cache: a machine
//! from a stale image takes the channel's build before it first reports ready
//! ([`first_ready`]), within a bound; past it, one update later.
//!
//! The `updater` role ([`role`]) checks the signed channel ([`channel`]) 30 s
//! after `cmux host run` starts (a boot, or the restart of an update), on
//! every resume, and every 15 s. When the channel names another
//! build than the current profile links, it:
//!
//! 1. waits until no acpmux session runs a turn or waits on a permission,
//!    and no carrier session is attached to the session host (for at most
//!    [`carrier::CARRIER_MAX_HOLD`]; checked again right before the flip),
//!    never mid-turn;
//! 2. downloads both binaries into the store, each checked against the
//!    signed sha256 and size ([`store::add_entry`]);
//! 3. builds the next profile and flips `/opt/cmux/current` to it with one
//!    rename, after it wrote [`PENDING_FILE`] and armed a guard timer that
//!    runs the previous build's `cmux host update guard` 15 minutes later;
//! 4. restarts what runs the old binary: the work user's `acpmux.service`
//!    (its agents keep running and the new daemon adopts them), other
//!    system services, and last `cmux-host.service` (terminal hosts live in
//!    their own scopes and the new session host adopts them,
//!    docs/cloud-guest-upgrades.md).
//!
//! The new `cmux host run` finds [`PENDING_FILE`] and checks the new build
//! serves: the session host's `identify` and acpmux's `daemon status` both
//! report the channel's commit within five minutes. Then it records the
//! update and disarms the guard; otherwise it flips back and restarts the
//! same services. A build that never starts is rolled back by the guard. A
//! rolled-back build is never tried again; the next one the channel names
//! is. The channel only moves forward (`committed_at`), and a machine never
//! installs a build older than the last one it applied.
//!
//! Off: [`OFF_FILE`] exists (the bake writes it while it runs and removes
//! it before the snapshot; the image smoke writes it on its clones), or the
//! work user's `~/.cmux/bin/cmux-tui` is not the store link (the Mac app's
//! in-place `cmux link machine update` replaced it).
//! `cmux host update status|check|guard` are the operator verbs ([`role::verb`]).
//! `cmux host update adopt` is the one update from outside for a machine this
//! does not run on (an image from before it, or a replaced work link): a Mac's
//! carrier dial runs it over the exec route when the machine never registers
//! on the relay ([`role::adopt`], cmuxterm-hq#7086).

pub mod carrier;
pub mod channel;
pub mod credential_wake;
#[cfg(target_os = "linux")]
pub mod first_ready;
#[cfg(unix)]
pub mod gate;
pub mod install_wait;
pub mod look;
#[cfg(all(test, unix))]
#[path = "requests_in_flight_tests.rs"]
mod requests_in_flight_tests;
#[cfg(target_os = "linux")]
mod resolve;
#[cfg(all(test, target_os = "linux"))]
mod resolve_tests;
#[cfg(target_os = "linux")]
pub mod role;
pub mod stop_turns;
pub mod store;
#[cfg(all(test, unix))]
mod tests;
pub mod unread;

use std::fs;
use std::io;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::config::Paths;
use channel::{Binary, CMUX_TUI, CMUX_TUI_HOOK, Payload, lower_hex};

/// While this file exists the machine does not update itself.
pub const OFF_FILE: &str = "/etc/cmux/no-self-update";
pub const STATE_DIR: &str = "/var/lib/cmux/self-update";
pub const STATE_FILE: &str = "/var/lib/cmux/self-update/state.json";
/// The pause watch's record ([`crate::agent::PauseWatch::persist_to`]): its
/// last look and the last pause it found, for the processes outside the service.
pub const PAUSE_FILE: &str = "/var/lib/cmux/self-update/pauses.json";
/// An update between its flip and its health check.
pub const PENDING_FILE: &str = "/var/lib/cmux/self-update/pending.json";
pub const DOWNLOAD_DIR: &str = "/var/lib/cmux/self-update/download";
/// The work user's link the session host runs (bake.ts links it into `current`).
pub const WORK_CMUX_TUI_LINK: &str = "/home/cmux/.cmux/bin/cmux-tui";
pub const CURRENT_CMUX_TUI: &str = "/opt/cmux/current/bin/cmux-tui";

/// What the updater keeps between runs.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct State {
    /// The last build this machine applied and kept.
    #[serde(default)]
    pub applied_commit: Option<String>,
    #[serde(default)]
    pub applied_committed_at: u64,
    /// cmux-tui sha256s rolled back here; never installed again.
    #[serde(default)]
    pub rolled_back: Vec<String>,
    /// Store entries updates added (the only ones gc may remove).
    #[serde(default)]
    pub installed: Vec<String>,
    /// The last check's outcome, for `cmux host update status`.
    #[serde(default)]
    pub last: Option<String>,
    #[serde(default)]
    pub last_at: u64,
    /// The last check and update run as codes, for the Cloud status report
    /// ([`look`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub look: Option<look::Look>,
    /// The pre-ready check survives the exec into the channel build. Absent on older images.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_ready: Option<look::FirstReady>,
}

/// An update whose new build has not proved itself yet.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pending {
    pub from: u64,
    pub to: u64,
    pub commit: String,
    pub committed_at: u64,
    pub cmux_tui: String,
    pub cmux_tui_hook: String,
    /// The store entry of the cmux-tui being replaced.
    pub old_cmux_tui: String,
    pub started_at: u64,
    /// The acpmux sessions mid-turn, waiting on a permission or starting when the
    /// flip queued its restarts ([`busy_sessions_in`], read right before them; empty
    /// is the expected case: the flip waited for idle). The new build counts the ones
    /// its acpmux did not keep ([`turns_lost_in`]) into the swap's `turns_lost`.
    /// None: not read (a pending file from an older build, or acpmux did not answer).
    /// The names stay on the machine; only the count is reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turns_at_restart: Option<Vec<String>>,
}

/// What a check found, before anything changed.
#[derive(Debug, PartialEq, Eq)]
pub enum Decision {
    /// The current profile links the channel's build.
    Current,
    /// The channel's build is older than the last one applied here.
    Older,
    /// The channel's build was rolled back here before.
    RolledBack,
    /// The channel's staged rollout does not cover this machine yet (why).
    Staged(String),
    Update(Box<Plan>),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plan {
    pub commit: String,
    pub committed_at: u64,
    pub cmux_tui: Binary,
    pub cmux_tui_hook: Binary,
    pub old_cmux_tui: String,
    pub old_cmux_tui_hook: String,
    pub from: u64,
    pub to: u64,
}

impl Plan {
    pub fn pending(&self, now: u64) -> Pending {
        Pending {
            from: self.from,
            to: self.to,
            commit: self.commit.clone(),
            committed_at: self.committed_at,
            cmux_tui: self.cmux_tui.sha256.clone(),
            cmux_tui_hook: self.cmux_tui_hook.sha256.clone(),
            old_cmux_tui: self.old_cmux_tui.clone(),
            started_at: now,
            turns_at_restart: None,
        }
    }

    /// The profile links to move: `(old entry, new entry)`.
    pub fn replacements(&self) -> Vec<(String, String)> {
        let mut out = Vec::new();
        if self.old_cmux_tui != self.cmux_tui.sha256 {
            out.push((self.old_cmux_tui.clone(), self.cmux_tui.sha256.clone()));
        }
        if self.old_cmux_tui_hook != self.cmux_tui_hook.sha256 {
            out.push((self.old_cmux_tui_hook.clone(), self.cmux_tui_hook.sha256.clone()));
        }
        out
    }
}

/// Whether this machine still runs its image's build `old_tui` and that build is newer than one
/// committed at `committed_at`. An image records no applied build, so its program's own commit
/// time says it ([`crate::commit_stamp`]). Commit times only, never this machine's clock. A
/// program that cannot be read or carries no time is never newer: such a machine updates.
///
/// Read last, only for a machine that would update otherwise: a scan of the whole program. The
/// answer is kept, since a check comes every 15 s.
fn image_is_newer(paths: &Paths, state: &State, old_tui: &str, committed_at: u64) -> bool {
    static READ: std::sync::Mutex<Option<(std::path::PathBuf, u64)>> = std::sync::Mutex::new(None);
    if state.applied_committed_at != 0 {
        return false;
    }
    let program = paths.at(store::STORE_DIR).join(old_tui).join(CMUX_TUI);
    let mut read = READ.lock().unwrap_or_else(|e| e.into_inner());
    let own = match read.as_ref() {
        Some((of, own)) if *of == program => *own,
        _ => {
            let Ok(own) = crate::commit_stamp::of_file(&program) else { return false };
            let own = own.unwrap_or(0);
            *read = Some((program, own));
            own
        }
    };
    committed_at < own
}

/// Compares the channel's build for `target` with the current profile.
pub fn decide(
    paths: &Paths,
    state: &State,
    payload: &Payload,
    target: &str,
) -> Result<Decision, String> {
    let (tui, hook) = payload.binaries_for(target)?;
    let from = store::current_generation(paths).map_err(|e| e.to_string())?;
    let old_tui = store::linked_package(paths, from, CMUX_TUI)
        .map_err(|e| format!("current profile: {e}"))?;
    let old_hook = store::linked_package(paths, from, CMUX_TUI_HOOK)
        .map_err(|e| format!("current profile: {e}"))?;
    if old_tui == tui.sha256 && old_hook == hook.sha256 {
        return Ok(Decision::Current);
    }
    // A machine on a revoked build leaves it for the channel's, older or not, staged or not.
    let revoked =
        [Some(old_tui.as_str()), Some(old_hook.as_str()), state.applied_commit.as_deref()]
            .into_iter()
            .flatten()
            .any(|have| !have.is_empty() && payload.revoked.iter().any(|r| r == have));
    if !revoked && payload.committed_at < state.applied_committed_at {
        return Ok(Decision::Older);
    }
    if state.rolled_back.contains(&tui.sha256) {
        return Ok(Decision::RolledBack);
    }
    if !revoked
        && let Some(why) = payload
            .rollout
            .for_ring(rollout_ring(paths))
            .held_back(host_id(paths).as_deref(), &payload.commit)
    {
        return Ok(Decision::Staged(why));
    }
    if !revoked && image_is_newer(paths, state, &old_tui, payload.committed_at) {
        return Ok(Decision::Older);
    }
    let to = store::generations(paths).last().copied().unwrap_or(from).max(from) + 1;
    Ok(Decision::Update(Box::new(Plan {
        commit: payload.commit.clone(),
        committed_at: payload.committed_at,
        cmux_tui: tui.clone(),
        cmux_tui_hook: hook.clone(),
        old_cmux_tui: old_tui,
        old_cmux_tui_hook: old_hook,
        from,
        to,
    })))
}

/// The rollout ring the platform wrote for this machine ([`cmux_rollout::RING_FILE`]):
/// internal machines read the channel's internal-first share; no file reads as customer.
pub fn rollout_ring(paths: &Paths) -> cmux_rollout::Ring {
    cmux_rollout::Ring::read(&paths.at(cmux_rollout::RING_FILE))
}

/// The id a staged rollout buckets this machine by: its bound instance id, else its
/// machine id; `None` when neither file names one (the machine waits for 100%).
pub fn host_id(paths: &Paths) -> Option<String> {
    [crate::config::BOUND_INSTANCE_FILE, crate::config::MACHINE_ID_FILE].iter().find_map(|file| {
        let text = fs::read_to_string(paths.at(file)).ok()?;
        let id = text.trim();
        (!id.is_empty()).then(|| id.to_owned())
    })
}

/// A build a client hands the machine itself (`cmux host update install`, the cmux NEXT
/// app's own pinned build): its cmux-tui SHA-256 and size, the commit that built it and
/// that commit's time (the order the channel keeps too).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pinned {
    pub sha256: String,
    pub size: u64,
    pub commit: String,
    pub committed_at: u64,
}

/// What `cmux host update install` does with `pinned`, the profile's cmux-tui being
/// `old_tui`: nothing when the profile already links it, nothing when it is older than
/// the last build applied here (an app never moves a machine back), nothing for a
/// build rolled back here; otherwise an update. Reads no file.
pub fn pinned_decision(old_tui: &str, state: &State, pinned: &Pinned) -> Option<Decision> {
    if old_tui == pinned.sha256 {
        return Some(Decision::Current);
    }
    if pinned.committed_at < state.applied_committed_at {
        return Some(Decision::Older);
    }
    if state.rolled_back.contains(&pinned.sha256) {
        return Some(Decision::RolledBack);
    }
    None
}

/// [`decide`] for a pinned build instead of the channel's: only cmux-tui changes, the
/// profile keeps its cmux-tui-hook (the app pins no hook build).
pub fn decide_pinned(paths: &Paths, state: &State, pinned: &Pinned) -> Result<Decision, String> {
    if !lower_hex(&pinned.sha256, 64) || !lower_hex(&pinned.commit, 40) {
        return Err("the pinned build names no sha256 or commit".to_owned());
    }
    let from = store::current_generation(paths).map_err(|e| e.to_string())?;
    let old_tui = store::linked_package(paths, from, CMUX_TUI)
        .map_err(|e| format!("current profile: {e}"))?;
    let old_hook = store::linked_package(paths, from, CMUX_TUI_HOOK)
        .map_err(|e| format!("current profile: {e}"))?;
    if let Some(decision) = pinned_decision(&old_tui, state, pinned) {
        return Ok(decision);
    }
    if image_is_newer(paths, state, &old_tui, pinned.committed_at) {
        return Ok(Decision::Older);
    }
    let to = store::generations(paths).last().copied().unwrap_or(from).max(from) + 1;
    let binary =
        |sha256: &str, size: u64| Binary { url: String::new(), sha256: sha256.to_owned(), size };
    Ok(Decision::Update(Box::new(Plan {
        commit: pinned.commit.clone(),
        committed_at: pinned.committed_at,
        cmux_tui: binary(&pinned.sha256, pinned.size),
        cmux_tui_hook: binary(&old_hook, 0),
        old_cmux_tui: old_tui,
        old_cmux_tui_hook: old_hook,
        from,
        to,
    })))
}

/// Why the machine does not update itself now, if it does not.
pub fn off_reason(paths: &Paths) -> Option<String> {
    if paths.at(OFF_FILE).exists() {
        return Some(format!("{OFF_FILE} exists"));
    }
    let link = paths.at(WORK_CMUX_TUI_LINK);
    match fs::read_link(&link) {
        Ok(target) if target == Path::new(CURRENT_CMUX_TUI) => None,
        Ok(target) => Some(format!("{WORK_CMUX_TUI_LINK} points at {}", target.display())),
        Err(_) => Some(format!("{WORK_CMUX_TUI_LINK} is not the store link")),
    }
}

/// Where [`relink_work_link`] keeps the file the Mac app's in-place update left at
/// [`WORK_CMUX_TUI_LINK`], beside it.
pub const WORK_CMUX_TUI_KEPT: &str = "/home/cmux/.cmux/bin/cmux-tui.pre-adopt";

/// What [`relink_work_link`] changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Relinked {
    /// The work link already pointed at [`CURRENT_CMUX_TUI`].
    Unchanged,
    /// A link elsewhere, or none, now points at [`CURRENT_CMUX_TUI`].
    Linked,
    /// A regular file there was kept at [`WORK_CMUX_TUI_KEPT`], and the link made.
    KeptFile,
}

/// Points [`WORK_CMUX_TUI_LINK`] at [`CURRENT_CMUX_TUI`] again, so the work user's
/// session daemon follows `/opt/cmux/current` and [`off_reason`] no longer finds the
/// link replaced (`cmux host update adopt`). A regular file there (the Mac app's
/// in-place `cmux link machine update`) is kept at [`WORK_CMUX_TUI_KEPT`]; a link
/// elsewhere is replaced. The new link is made beside it and renamed over it, owned
/// like its folder. When making it fails, a file it kept goes back first, so an error
/// leaves the work link as it was.
#[cfg(unix)]
pub fn relink_work_link(paths: &Paths) -> io::Result<Relinked> {
    use std::os::unix::fs::MetadataExt as _;
    let link = paths.at(WORK_CMUX_TUI_LINK);
    let kept = match fs::symlink_metadata(&link) {
        Ok(meta) if meta.file_type().is_symlink() => {
            if fs::read_link(&link)? == Path::new(CURRENT_CMUX_TUI) {
                return Ok(Relinked::Unchanged);
            }
            false
        }
        Ok(meta) if meta.is_file() => {
            fs::rename(&link, paths.at(WORK_CMUX_TUI_KEPT))?;
            true
        }
        Ok(_) => {
            return Err(io::Error::other(format!("{WORK_CMUX_TUI_LINK} is not a file or a link")));
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => false,
        Err(e) => return Err(e),
    };
    let made = (|| {
        let dir = link.parent().ok_or_else(|| io::Error::other("the work link has no folder"))?;
        fs::create_dir_all(dir)?;
        let owner = fs::metadata(dir)?;
        let part = dir.join(".cmux-tui.adopt-part");
        let _ = fs::remove_file(&part);
        std::os::unix::fs::symlink(CURRENT_CMUX_TUI, &part)?;
        // Only root may give it away; a test's own folder already has its owner.
        let _ = std::os::unix::fs::lchown(&part, Some(owner.uid()), Some(owner.gid()));
        fs::rename(&part, &link)
    })();
    match made {
        Ok(()) if kept => Ok(Relinked::KeptFile),
        Ok(()) => Ok(Relinked::Linked),
        Err(e) => {
            if kept {
                let _ = fs::rename(paths.at(WORK_CMUX_TUI_KEPT), &link);
            }
            Err(e)
        }
    }
}

/// Undoes [`relink_work_link`] when the flip after it failed: the file this run kept
/// goes back (only that one: a `.pre-adopt` file from an earlier adopt stays).
#[cfg(unix)]
pub fn restore_work_link(paths: &Paths, relinked: Relinked) {
    if relinked == Relinked::KeptFile {
        let _ = fs::rename(paths.at(WORK_CMUX_TUI_KEPT), paths.at(WORK_CMUX_TUI_LINK));
    }
}

pub fn load_state(paths: &Paths) -> State {
    fs::read(paths.at(STATE_FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

pub fn save_state(paths: &Paths, state: &State) -> io::Result<()> {
    write_json(&paths.at(STATE_FILE), state)
}

pub fn load_pending(paths: &Paths) -> Option<Pending> {
    fs::read(paths.at(PENDING_FILE)).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok())
}

pub fn save_pending(paths: &Paths, pending: &Pending) -> io::Result<()> {
    write_json(&paths.at(PENDING_FILE), pending)
}

pub fn clear_pending(paths: &Paths) {
    let _ = fs::remove_file(paths.at(PENDING_FILE));
}

/// Written beside and renamed, so a reader never sees half a file.
fn write_json<T: Serialize>(path: &Path, value: &T) -> io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let text = serde_json::to_vec_pretty(value).map_err(io::Error::other)?;
    let part = path.with_extension("json.part");
    fs::write(&part, text)?;
    fs::rename(&part, path)
}

/// Keeps a record of what an update installed and what it rolled back.
pub fn record_rollback(state: &mut State, pending: &Pending) {
    if !state.rolled_back.contains(&pending.cmux_tui) {
        state.rolled_back.push(pending.cmux_tui.clone());
    }
    // Only the newest few matter: a build the channel moved past is never named again.
    let excess = state.rolled_back.len().saturating_sub(20);
    state.rolled_back.drain(..excess);
}

/// The daemon's own sessions (not its peers') that run a turn or wait on a
/// permission, by name, from its `acpmux --json ls` (the rule of acpmux's
/// Whether an `acpmux --json daemon status` reply names a running daemon (a
/// live one's reply carries its `pid`, a stopped one's says `"running":
/// false`); None when it is neither, which the idle check counts as busy.
pub fn daemon_running(status: &str) -> Option<bool> {
    let v: serde_json::Value = serde_json::from_str(status.trim()).ok()?;
    let v = v.as_object()?;
    if v.get("pid").is_some_and(|pid| !pid.is_null()) {
        return Some(true);
    }
    (v.get("running")? == &serde_json::Value::Bool(false)).then_some(false)
}

/// `host update --if-idle`); None when that is not a session list.
pub fn busy_sessions_in(ls: &str) -> Option<Vec<String>> {
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64);
    busy_sessions_at(ls, now_ms)
}

/// The requests acpmux is serving now that its restart would cut (`requestsInFlight` of
/// `acpmux --json daemon status`: an agent's start, a command's read; never a turn, which the
/// session's row holds, nor a long wait), each as an update's reason to wait. An acpmux too old
/// to report them, or a status that is not JSON, names none: the sessions' rules still hold.
/// A Cloud machine's update restarted acpmux under an agent's start and under commands run on
/// the machine, each cut before its answer (cmuxterm-hq findings 2026-12-01).
pub fn requests_in_flight_in(status: &str) -> Vec<String> {
    let Ok(v) = serde_json::from_str::<serde_json::Value>(status.trim()) else {
        return Vec::new();
    };
    let Some(methods) = v.get("requestsInFlight").and_then(serde_json::Value::as_array) else {
        return Vec::new();
    };
    methods.iter().map(|m| format!("acpmux request {}", m.as_str().unwrap_or("?"))).collect()
}

/// How recently a session of an acpmux too old to report `starting` was created or changed for
/// an update to wait on it: an agent start takes well under this, and the update only waits.
pub const UNREPORTED_START_MS: u64 = 120_000;

/// [`busy_sessions_in`] at `now_ms` (Unix ms). A row without `starting` comes from an acpmux older
/// than that field (the one a stale image runs, which the first update replaces): a session it
/// created or changed in the last [`UNREPORTED_START_MS`] counts as busy, as it may be starting.
pub fn busy_sessions_at(ls: &str, now_ms: u64) -> Option<Vec<String>> {
    use serde_json::Value;
    let v: Value = serde_json::from_str(ls.trim()).ok()?;
    let busy = v
        .get("sessions")?
        .as_array()?
        .iter()
        .filter(|s| s.get("peer").is_none())
        .filter(|s| {
            s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0
                || !s.get("turn").unwrap_or(&Value::Null).is_null()
                || matches!(s.get("status").and_then(Value::as_str), Some("running" | "waiting"))
                // An agent start under way: restarting acpmux now ends it (a Cloud chat's first
                // session/new answered daemon_closed when an update restarted the daemon mid-start).
                || match s.get("starting") {
                    Some(starting) => starting.as_bool() == Some(true),
                    None => ["updatedAt", "createdAt"].iter().any(|k| {
                        s.get(*k).and_then(Value::as_u64).is_some_and(|at| {
                            now_ms.saturating_sub(at) < UNREPORTED_START_MS
                        })
                    }),
                }
        })
        .map(|s| s.get("name").and_then(Value::as_str).unwrap_or("?").to_owned())
        .collect();
    Some(busy)
}

/// Of the sessions mid-turn at an update's restart (`at_restart`, by name), how many the new
/// acpmux's `acpmux --json ls` shows it did not keep: gone from the list, or with no live
/// agent (`idle`: none was adopted; `disconnected`: it died). A session still running, waiting,
/// or `ready` (its turn ended under the new daemon), or closed by its user, was kept. A name
/// listed twice counts once. None when `ls` is not a session list.
pub fn turns_lost_in(ls: &str, at_restart: &[String]) -> Option<u32> {
    use serde_json::Value;
    let v: Value = serde_json::from_str(ls.trim()).ok()?;
    let rows = v.get("sessions")?.as_array()?;
    let mut names: Vec<&String> = at_restart.iter().collect();
    names.sort_unstable();
    names.dedup();
    let lost = names
        .into_iter()
        .filter(|name| {
            let row = rows
                .iter()
                .filter(|s| s.get("peer").is_none())
                .find(|s| s.get("name").and_then(Value::as_str) == Some(name.as_str()));
            match row {
                None => true,
                Some(s) => {
                    matches!(s.get("status").and_then(Value::as_str), Some("idle" | "disconnected"))
                }
            }
        })
        .count();
    Some(u32::try_from(lost).unwrap_or(u32::MAX))
}

pub fn record_installed(state: &mut State, plan: &Plan) {
    for sha in [&plan.cmux_tui.sha256, &plan.cmux_tui_hook.sha256] {
        if !state.installed.contains(sha) {
            state.installed.push(sha.clone());
        }
    }
}
