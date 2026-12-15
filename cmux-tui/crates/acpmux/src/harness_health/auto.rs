//! Auto-update (cx-ny85): per harness, on by default (Leo, 2026-11-20: "auto
//! update for ppl"), so people get new agent CLIs, and the models they bring,
//! without updating by hand. A check that finds a harness outdated runs its own updater (the row's update plan, as a
//! program and its arguments, never through a shell), then the daemon checks
//! again. Turning it on runs one at once. A run that leaves the same version
//! and newest version is not repeated until one of them changes or auto-update
//! is turned on again. An update that needs sudo, or whose program raises rights, never
//! runs on its own: the person runs it from Settings > Agents. Sessions already
//! running keep their process; new ones start the new version.
//!
//! The choice is the harnesses the person turned off, `{"off": [ids]}` in
//! `<acpmux home>/harness-auto-update.json`, set with
//! `_acpmux/harness/health {autoUpdate: {id, on}}`. The older file, a list of the
//! ids turned on, recorded no choice to keep one off, so it reads as none off.
//!
//! Update Everything (cx-1mbnu, `_acpmux/harness/update`) runs the same
//! updaters on request (`run_updates`), whatever the choice, under the same
//! no-sudo rule.

use super::{HarnessHealth, HealthService, Settings, now_ms, probe};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::PoisonError;
use std::time::Duration;

/// How long one update may take (a large npm package on a slow link).
// timeout: an explicit updater operation needs a cleanup bound; health refresh
// and agent wake paths run independently and keep their cached state.
const UPDATE_LIMIT: Duration = Duration::from_secs(15 * 60);

/// Programs that raise rights; never run on their own.
const ELEVATING: &[&str] = &["sudo", "doas", "su", "pkexec"];

/// What one auto-update did.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct AutoUpdateResult {
    /// When it ended (ms since the epoch).
    pub at: u64,
    pub ok: bool,
    /// The updater's last output line, or why it did not finish.
    pub detail: String,
    /// The installed and newest version it ran for.
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub latest: Option<String>,
}

impl AutoUpdateResult {
    fn ran_for(&self, row: &HarnessHealth) -> bool {
        self.version == row.version && self.latest == row.latest
    }
}

/// The saved choice: the harnesses turned off.
#[derive(Serialize, Deserialize, Default)]
struct Choice {
    #[serde(default)]
    off: BTreeSet<String>,
}

/// The harnesses the person turned auto-update off for. A missing, unreadable
/// or older (a list of ids turned on) file turns none off.
fn read_off(path: Option<&Path>) -> BTreeSet<String> {
    path.and_then(|p| std::fs::read(p).ok())
        .and_then(|b| serde_json::from_slice::<Choice>(&b).ok())
        .map(|c| c.off)
        .unwrap_or_default()
}

/// Whether auto-update is on for harness `id`: wherever it is available, unless turned off.
fn is_on(path: Option<&Path>, id: &str) -> bool {
    path.is_some() && !read_off(path).contains(id)
}

/// The updater cmux may run for an outdated row, if any: a plan that needs
/// no elevated rights and whose program does not raise them.
pub fn updatable(row: &HarnessHealth) -> Option<Vec<String>> {
    if !probe::compatible_update(
        row.package.as_deref(),
        row.version.as_deref(),
        row.latest.as_deref(),
    ) {
        return None;
    }
    let plan = row.update.as_ref().filter(|p| !p.elevated)?;
    if row.channel == super::channel::Channel::Npm
        && !super::channel::npm_update_matches(plan, row.package.as_deref())
    {
        return None;
    }
    if row.channel == super::channel::Channel::Bun
        && !super::channel::bun::matches(plan, row.package.as_deref(), row.path.as_deref())
    {
        return None;
    }
    let program = plan.argv.first()?;
    let name = Path::new(program).file_name().and_then(|n| n.to_str()).unwrap_or(program);
    (row.outdated && !ELEVATING.contains(&name)).then(|| plan.argv.clone())
}

/// The updater a row runs on its own, if any.
fn runnable(row: &HarnessHealth) -> Option<Vec<String>> {
    row.auto_update.then(|| updatable(row)).flatten()
}

/// A background CLI slot from `gate` for an updater (`asker`; none for a `Person`'s, nor once a
/// person waits, `person`), then `program`'s install guard, in that order. The guard holds every
/// new turn of the program, so it is never held while the updater queues for a slot: an ACP
/// probe can hold the only one for its 60 s bound, and a person's turn waits on no slot.
async fn slot_then_install<'g>(
    gate: &'g crate::background_cli::Gate,
    program: &std::sync::Arc<super::turns::Program>,
    asker: crate::background_cli::Asker,
    person: &crate::background_cli::PersonWaits,
) -> (Option<tokio::sync::SemaphorePermit<'g>>, super::turns::Install) {
    let slot = gate.slot_unless(asker, person).await;
    (slot, program.install().await)
}

/// Runs one updater: whether it succeeded, and its last output line (or why
/// it did not finish). `slot`: the background CLI slot it took (`slot_then_install`), held
/// until it ends; with one it runs at background priority (`background_cli`).
async fn run_updater(
    argv: &[String],
    channel: super::channel::Channel,
    guard: super::turns::Install,
    slot: Option<tokio::sync::SemaphorePermit<'static>>,
) -> (bool, String) {
    use crate::background_cli::{Asker, on_this_thread};
    let run = argv.to_vec();
    let class = if slot.is_some() { Asker::Background } else { Asker::Person };
    let outcome = tokio::task::spawn_blocking(move || {
        // Cancellation of the waiter cannot release the install lock while the subprocess runs.
        let _install = guard;
        let _slot = slot;
        let run = if channel == super::channel::Channel::Bun {
            super::channel::bun::pin_manager(&run, crate::config::which)
                .ok_or_else(|| "harness_update_plan.unavailable".to_owned())?
        } else {
            run
        };
        on_this_thread(class, || probe::run(&run, &BTreeMap::new(), UPDATE_LIMIT))
    })
    .await
    .unwrap_or_else(|e| Err(e.to_string()));
    match outcome {
        Ok((ok, text)) => {
            let last =
                crate::stderr::clean_stderr_lines(&text).into_iter().rev().find(|l| !l.is_empty());
            (ok, last.unwrap_or_default())
        }
        Err(e) => (false, e),
    }
}

/// What a requested update did for one harness (`run_updates`).
#[derive(Clone, Debug, PartialEq)]
pub enum Requested {
    /// The updater ran: whether it succeeded, and its last output line.
    Ran { ok: bool, detail: String },
    /// Nothing to run: the installed version is the newest known.
    Current,
    /// Not run, and why (an update that needs sudo, none known, no such harness).
    Refused(String),
}

impl HealthService {
    /// Turns auto-update on or off for harness `id`, saved for the next start.
    /// Turning it on forgets the last run, so the next one tries again.
    pub fn set_auto_update(&self, id: &str, on: bool) -> Result<Vec<HarnessHealth>, String> {
        // Held to the end: one change to the file at a time.
        let settings = self.settings.lock().unwrap_or_else(PoisonError::into_inner);
        let path = settings.auto_update.clone().ok_or("auto-update is not available here")?;
        let mut off = read_off(Some(&path));
        if on {
            off.remove(id);
        } else {
            off.insert(id.to_owned());
        }
        let body = serde_json::to_vec_pretty(&Choice { off }).map_err(|e| e.to_string())?;
        // Owner-only whatever the umask, through a new temporary file each time.
        crate::config::write_atomic(&path, &body)
            .map_err(|e| format!("auto-update not saved: {e:#}"))?;
        if on {
            self.ran.lock().unwrap_or_else(PoisonError::into_inner).remove(id);
        }
        let mut rows = self.rows.lock().unwrap_or_else(PoisonError::into_inner);
        for row in rows.iter_mut().filter(|r| r.id == id) {
            row.auto_update = on;
            if on {
                row.last_auto_update = None;
            }
        }
        Ok(rows.clone())
    }

    /// Marks each row's auto-update choice and what auto-update last did for it.
    pub(super) fn mark_auto(&self, rows: &mut [HarnessHealth], settings: &Settings) {
        let path = settings.auto_update.as_deref();
        let off = read_off(path);
        let ran = self.ran.lock().unwrap_or_else(PoisonError::into_inner);
        for row in rows {
            row.auto_update = path.is_some() && !off.contains(&row.id);
            row.last_auto_update = ran.get(&row.id).cloned();
        }
    }

    /// Runs the updater of every outdated harness with auto-update on the last check found
    /// (one at a time, each command once, and not again for the same versions),
    /// and returns the ids it ran for. Callers wait for a run already going.
    pub async fn run_auto_updates(&self) -> Vec<String> {
        // A build session with agent launches off changes no installed CLI (cx-9ettq).
        // Nor a capture fixture's harnesses, which name no real install.
        if crate::launch_policy::agent_launch_disabled() || self.fixed() {
            return Vec::new();
        }
        let _one = self.updating.lock().await;
        let mut done: BTreeMap<Vec<String>, AutoUpdateResult> = BTreeMap::new();
        let mut ran = Vec::new();
        for row in self.rows() {
            let path =
                self.settings.lock().unwrap_or_else(PoisonError::into_inner).auto_update.clone();
            let tried = self
                .ran
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(&row.id)
                .is_some_and(|r| r.ran_for(&row));
            // Turned off since the rows were read, or already tried for these versions.
            if tried || !is_on(path.as_deref(), &row.id) {
                continue;
            }
            let Some(argv) = runnable(&row) else { continue };
            let result = match done.get(&argv) {
                Some(result) => result.clone(),
                None => {
                    let program = self.turns.program(&row.program);
                    // The slot first, then the install guard (`slot_then_install`).
                    let (slot, guard) = slot_then_install(
                        &crate::background_cli::GATE,
                        &program,
                        crate::background_cli::Asker::Background,
                        &self.person,
                    )
                    .await;
                    if !is_on(path.as_deref(), &row.id) {
                        continue;
                    }
                    let (ok, detail) = run_updater(&argv, row.channel, guard, slot).await;
                    tracing::info!(harness = %row.id, ok, "auto-update ran");
                    let result = AutoUpdateResult {
                        at: now_ms(),
                        ok,
                        detail,
                        version: row.version.clone(),
                        latest: row.latest.clone(),
                    };
                    done.insert(argv, result.clone());
                    result
                }
            };
            self.ran.lock().unwrap_or_else(PoisonError::into_inner).insert(row.id.clone(), result);
            ran.push(row.id);
        }
        ran
    }

    /// Runs now, for the person (Update Everything, cx-1mbnu), the updater of
    /// each row named in `ids` (every outdated row when None), whatever its
    /// auto-update choice and earlier runs, under the same rule: never one
    /// that needs sudo or whose program raises rights. One at a time, shared
    /// with auto-update, and each command once. `check` runs once the
    /// updates are this caller's (after any auto-update ends), so a version
    /// an auto-update just installed is not installed again; its rows are
    /// returned with the outcomes.
    pub async fn run_updates(
        &self,
        check: impl std::future::Future<Output = Vec<HarnessHealth>>,
        ids: Option<&BTreeSet<String>>,
    ) -> (Vec<HarnessHealth>, Vec<(String, Requested)>) {
        // The person waits behind an auto-update that may hold the lock: its updaters stop
        // queueing for background CLI slots meanwhile (`background_cli`).
        let waiting = self.person.wait();
        let _one = self.updating.lock().await;
        drop(waiting);
        if self.fixed() {
            // A capture fixture's commands describe no install on this machine.
            let rows = self.rows();
            let asked: Vec<String> = match ids {
                Some(ids) => ids.iter().cloned().collect(),
                None => rows.iter().filter(|r| r.outdated).map(|r| r.id.clone()).collect(),
            };
            let refused = asked
                .into_iter()
                .map(|id| (id, Requested::Refused(crate::harness_fixture::REFUSAL.into())))
                .collect();
            return (rows, refused);
        }
        let rows = check.await;
        let rows = &rows[..];
        let asked: Vec<String> = match ids {
            Some(ids) => ids.iter().cloned().collect(),
            None => rows.iter().filter(|r| r.outdated).map(|r| r.id.clone()).collect(),
        };
        let mut done: BTreeMap<Vec<String>, (bool, String)> = BTreeMap::new();
        let mut out = Vec::new();
        for id in asked {
            let Some(row) = rows.iter().find(|r| r.id == id) else {
                out.push((id, Requested::Refused("no such harness on this machine".into())));
                continue;
            };
            if !row.outdated {
                let unknown = || row.problem.clone().unwrap_or("its version is unknown".into());
                let known_current = row.latest.as_deref().zip(row.version.as_deref()).is_some_and(
                    |(latest, installed)| {
                        matches!(
                            probe::compare_versions(latest, installed),
                            Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
                        )
                    },
                );
                let answer =
                    if known_current { Requested::Current } else { Requested::Refused(unknown()) };
                out.push((id, answer));
                continue;
            }
            let Some(argv) = updatable(row) else {
                let why = match &row.update {
                    Some(plan) => {
                        format!("its update needs elevated rights: run `{}`", plan.command)
                    }
                    None => "cmux cannot update it: update it the way it was installed".to_owned(),
                };
                out.push((id, Requested::Refused(why)));
                continue;
            };
            let (ok, detail) = match done.get(&argv) {
                Some(result) => result.clone(),
                None => {
                    let program = self.turns.program(&row.program);
                    let guard = program.install().await;
                    // The person's own: no slot.
                    let result = run_updater(&argv, row.channel, guard, None).await;
                    tracing::info!(harness = %id, ok = result.0, "requested update ran");
                    done.insert(argv, result.clone());
                    result
                }
            };
            out.push((id, Requested::Ran { ok, detail }));
        }
        (rows.to_vec(), out)
    }
}

#[cfg(all(test, acpmux_tests_harness, unix))]
mod owner_only_tests {
    use super::*;

    /// With the background CLI gate full, a queued auto-update has not taken its program's
    /// install guard: a person's turn on that program starts at once. It takes the guard once
    /// a slot frees, and then holds new turns, as before.
    #[tokio::test]
    async fn a_queued_background_updater_does_not_hold_its_programs_install_guard() {
        use crate::background_cli::{Asker, Gate, PersonWaits};
        use futures::FutureExt as _;
        let gate = Gate::new(1);
        let person = PersonWaits::default();
        let turns = super::super::turns::InstallTurns::default();
        let program = turns.program("/usr/local/bin/codex");
        let held = gate.slot(Asker::Background).await;
        assert!(held.is_some());
        let mut queued = Box::pin(slot_then_install(&gate, &program, Asker::Background, &person));
        assert!((&mut queued).now_or_never().is_none(), "the gate is full: the updater queues");
        let turn = program.clone().turn().now_or_never();
        assert!(turn.is_some(), "a turn on the program is not held behind the queued updater");
        drop(turn);
        drop(held);
        let (slot, install) = queued.await;
        assert!(slot.is_some());
        assert!(program.clone().turn().now_or_never().is_none(), "the install now holds turns");
        drop(install);
        assert!(program.clone().turn().now_or_never().is_some());
    }

    /// `harness-auto-update.json` is owner-only whatever the umask, like the rest of the acpmux
    /// home (ergo-walk2, 2026-10-25), and a temporary file a crashed run left changes nothing.
    #[test]
    fn the_auto_update_list_is_saved_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("acpmux-auto-mode-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("harness-auto-update.json");
        let stale = path.with_extension("json.tmp");
        std::fs::write(&stale, "[]").unwrap();
        std::fs::set_permissions(&stale, std::fs::Permissions::from_mode(0o666)).unwrap();
        let service = HealthService::new();
        service.attach(super::super::Settings {
            auto_update: Some(path.clone()),
            home: dir.clone(),
            ..Default::default()
        });
        service.set_auto_update("codex", false).unwrap();
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert!(std::fs::read_to_string(&path).unwrap().contains("codex"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// On by default (Leo: "auto update for ppl"): no file, or the older list of ids turned on,
    /// leaves every harness on; only an id the person turned off is off; and nowhere to keep the
    /// choice (no acpmux home) is off.
    #[test]
    fn auto_update_is_on_unless_turned_off() {
        let dir = std::env::temp_dir().join(format!("acpmux-auto-on-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("harness-auto-update.json");
        assert!(is_on(Some(&path), "codex"), "no file");
        std::fs::write(&path, r#"["claude"]"#).unwrap();
        assert!(is_on(Some(&path), "codex") && is_on(Some(&path), "claude"), "older file");
        std::fs::write(&path, r#"{"off": ["codex"]}"#).unwrap();
        assert!(!is_on(Some(&path), "codex") && is_on(Some(&path), "claude"), "turned off");
        assert!(!is_on(None, "claude"), "not available");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
