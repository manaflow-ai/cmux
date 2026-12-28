//! One pass over a machine's worktrees: inventory, a verdict for each, and
//! (with `apply`) the actions. A pass reads what works where (`uses`: the
//! registries of programs outside acpmux) once up front and refuses to act
//! without it; every action reads it again.

use std::path::PathBuf;
use std::sync::Arc;

use serde::Serialize;

use crate::archive;
use crate::disk::{self, Usage};
use crate::inventory::{self, Guarded, now_ms};
use crate::made::MadeIn;
use crate::policy::{self, Action, Pressure, Session, Settings, Verdict};
use crate::procs::{Open, Process, Uses};
use crate::store::Store;

/// How long measuring one worktree may take.
const MEASURE: std::time::Duration = std::time::Duration::from_secs(10);
/// How long one pass may act. Past it the pass acts on nothing more (the
/// action under way finishes) and reads no further repository; the next
/// pass picks up where it stopped. A pass over hundreds of worktrees with
/// an archive each kept git busy beside the person at the machine for as
/// long as it took.
pub const BUDGET: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// What a pass looks at and may do.
#[derive(Clone)]
pub struct Options {
    /// Folders whose repositories (the folder and its children) are read.
    pub roots: Vec<PathBuf>,
    /// The agent sessions on this machine.
    pub sessions: Vec<Session>,
    /// What else works where (`procs::claude_sessions`, ...).
    pub uses: Arc<Uses>,
    /// Whether a program has a folder open, checked right before it goes
    /// (`procs::open_inside`).
    pub open: Arc<Open>,
    pub settings: Settings,
    /// Act; otherwise only report.
    pub apply: bool,
    /// Decide as if the disk were this full.
    pub pressure: Option<Pressure>,
    /// Only these worktrees (folders); all when empty.
    pub only: Vec<PathBuf>,
    /// Measure the bytes each worktree a pass would act on takes.
    pub measure: bool,
    /// Folders a pass never reads or acts on (`inventory::Guarded`): the
    /// privacy-protected ones, where a git run raises a prompt nobody asked for.
    pub guarded: Arc<Guarded>,
    /// A pass nobody asked for: act only on worktrees cmux made in these
    /// folders ([`MadeIn`]) and keep every other. `None` only when a person
    /// or an agent asked for this pass: it considers them all.
    pub made: Option<MadeIn>,
}

/// One worktree's line in a report.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub path: PathBuf,
    pub repository: PathBuf,
    pub branch: Option<String>,
    pub verdict: Verdict,
    /// Facts the verdict came from, when readable.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub facts: Option<inventory::Facts>,
    /// With `measure`: the bytes acting on it would free (a lower bound
    /// when the walk ran out of time).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
    /// With `apply`: what happened.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outcome: Option<Outcome>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Outcome {
    pub ok: bool,
    pub freed: u64,
    /// The archive id, for a reclaimed worktree.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub archive: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub disk: Option<Usage>,
    pub pressure: Pressure,
    pub applied: bool,
    pub items: Vec<Item>,
    pub freed: u64,
    /// With `measure`: the bytes all actions would free.
    pub reclaimable: u64,
    /// Repositories that could not be read, with why.
    pub errors: Vec<String>,
    /// Archives dropped for their age (git has everything they held).
    pub expired: Vec<String>,
}

impl Report {
    pub fn count(&self, action: Action) -> usize {
        self.items.iter().filter(|item| item.verdict.action == action).count()
    }
}

/// A pass's scan: its report with every verdict (nothing acted on yet, but
/// a prunable worktree's record pruned with `apply`) and what acting on an
/// item needs.
pub struct Scan {
    pub report: Report,
    repos: Vec<inventory::Repo>,
    /// Per report item: the repository it belongs to.
    slots: Vec<usize>,
    pressure: Pressure,
    finished: Arc<inventory::FinishedMemo>,
    now: u64,
    /// When the scan began: the pass's [`BUDGET`] counts from here.
    started: std::time::Instant,
}

/// Runs one pass.
pub fn run(options: &Options, store: &Store) -> Result<Report, String> {
    // Housekeeping: every git the pass starts yields to the person at the
    // machine (background CPU and disk priority), on this thread only.
    let _background = cmux_git::run::background();
    let mut scan = scan(options, store)?;
    for index in 0..scan.report.items.len() {
        if options.apply
            && scan.report.items.get(index).is_some_and(|i| i.verdict.action != Action::Keep)
        {
            act_on(&mut scan, index, options, store);
        }
    }
    finish(scan, options, store)
}

/// Reads every worktree and decides; acts on nothing.
pub fn scan(options: &Options, store: &Store) -> Result<Scan, String> {
    let _background = cmux_git::run::background();
    // No process list, no action: a worktree some program uses could go.
    let processes = (options.uses)()?;
    let session_dirs: Vec<PathBuf> = options.sessions.iter().map(|s| s.cwd.clone()).collect();
    // Only some folders: their own repositories, each with the folders in
    // it, and no other repository or worktree read. A folder with no
    // repository (gone, or never one) reads them all, as a whole pass does,
    // so its leftover registration is still pruned.
    let grouped = (!options.only.is_empty()).then(|| {
        let mut grouped: Vec<(PathBuf, Vec<PathBuf>)> = Vec::new();
        for path in &options.only {
            let common = inventory::common_dir(path)?;
            match grouped.iter_mut().find(|(c, _)| *c == common) {
                Some((_, paths)) => paths.push(path.clone()),
                None => grouped.push((common, vec![path.clone()])),
            }
        }
        Some(grouped)
    });
    let repositories: Vec<(PathBuf, Vec<PathBuf>)> = match grouped.flatten() {
        Some(grouped) => grouped,
        None => inventory::repositories(&options.roots, &session_dirs, &*options.guarded)
            .into_iter()
            .map(|common| (common, Vec::new()))
            .collect(),
    };
    let disk = options.roots.first().and_then(|root| disk::usage(root));
    let pressure = options
        .pressure
        .unwrap_or_else(|| options.settings.pressure(disk.map_or(0.0, |d| d.used_fraction())));
    let mut report = Report {
        disk,
        pressure,
        applied: options.apply,
        items: Vec::new(),
        freed: 0,
        reclaimable: 0,
        errors: Vec::new(),
        expired: Vec::new(),
    };
    let mut repos = Vec::new();
    let mut slots = Vec::new();
    let now = now_ms();
    let finished = Arc::new(inventory::FinishedMemo::load(store.finished_path()));
    let started = std::time::Instant::now();
    let deadline = started.checked_add(BUDGET).unwrap_or(started);
    let scanned_repos =
        inventory::scan_repos(&repositories, &finished, &*options.guarded, deadline);
    for ((common, _), scanned) in repositories.into_iter().zip(scanned_repos) {
        let repo = match scanned {
            inventory::RepoScanOutcome::Ready(repo) => repo,
            inventory::RepoScanOutcome::Error(error) => {
                report.errors.push(format!("{}: {error}", common.display()));
                continue;
            }
            inventory::RepoScanOutcome::TimedOut => {
                report.errors.push(format!(
                    "{}: not read, the pass spent its {} s",
                    common.display(),
                    BUDGET.as_secs()
                ));
                continue;
            }
        };
        let mut pruned = false;
        for worktree in &repo.worktrees {
            if !options.only.is_empty()
                && !options.only.iter().any(|p| inventory::same_path(p, &worktree.path))
            {
                continue;
            }
            // A parked checkout can contain writes made during or after its move.
            if worktree.path.starts_with(store.dir.join("parked")) {
                continue;
            }
            if worktree.prunable {
                if options.apply && !pruned {
                    pruned = true;
                    let _ = crate::git::user_git(
                        repo.main_root.as_deref().unwrap_or(&repo.common_dir),
                        // git gc's own wait: a folder on an unmounted
                        // volume, or moved by hand, keeps its HEAD,
                        // index and reflog.
                        &["worktree", "prune", "--expire=3.months.ago"],
                        crate::git::READ,
                    );
                }
                continue;
            }
            let verdict = judge(&repo, worktree, options, &processes, pressure, now);
            let facts = worktree.facts.as_ref().ok();
            let bytes = (options.measure && verdict.action != Action::Keep)
                .then(|| measure(worktree, verdict.action, facts));
            report.reclaimable = report.reclaimable.saturating_add(bytes.unwrap_or(0));
            slots.push(repos.len());
            report.items.push(Item {
                path: worktree.path.clone(),
                repository: repo.main_root.clone().unwrap_or_else(|| repo.common_dir.clone()),
                branch: worktree.branch.clone(),
                verdict,
                facts: facts.cloned(),
                bytes,
                outcome: None,
            });
        }
        repos.push(repo);
    }
    Ok(Scan { report, repos, slots, pressure, finished, now, started })
}

/// The policy's verdict, except that a pass nobody asked for keeps what cmux
/// is not known to have made, whatever the disk's pressure. The scan and the
/// check right before an action both decide here.
fn judge(
    repo: &inventory::Repo,
    worktree: &inventory::Worktree,
    options: &Options,
    processes: &[Process],
    pressure: Pressure,
    now: u64,
) -> Verdict {
    let mut verdict = policy::decide(
        worktree,
        repo.main_root.as_deref(),
        &options.sessions,
        processes,
        pressure,
        &options.settings,
        now,
    );
    if verdict.action != Action::Keep
        && options.made.as_ref().is_some_and(|made| !made.made(repo, worktree))
    {
        verdict.reason = format!("not known to be made by cmux ({})", verdict.reason);
        verdict.action = Action::Keep;
    }
    verdict
}

/// Acts on item `index` of a scan (see [`act`]), recording its outcome.
pub fn act_on(scan: &mut Scan, index: usize, options: &Options, store: &Store) {
    act_on_guarded(scan, index, options, store, &|_| Ok(()));
}

/// Acts on a scanned item, checking preservation immediately before each deletion.
pub fn act_on_guarded(
    scan: &mut Scan,
    index: usize,
    options: &Options,
    store: &Store,
    preserve: &archive::Preservation<'_>,
) {
    let Some(item) = scan.report.items.get(index) else { return };
    let Some(repo) = scan.slots.get(index).and_then(|slot| scan.repos.get(*slot)) else { return };
    let result = if scan.started.elapsed() >= BUDGET {
        Err(format!("the pass spent its {} s; the next pass acts on it", BUDGET.as_secs()))
    } else {
        act(repo, &item.path, &item.verdict, options, scan.pressure, store, preserve)
    };
    let done = outcome(result);
    scan.report.freed = scan.report.freed.saturating_add(done.freed);
    if let Some(item) = scan.report.items.get_mut(index) {
        item.outcome = Some(done);
    }
}

/// Ends a scan: remembers what it learned and, for a pass over every
/// worktree that acted, drops the archives past their age that git has
/// everything of ([`archive::expire`]).
pub fn finish(scan: Scan, options: &Options, store: &Store) -> Result<Report, String> {
    let Scan { mut report, finished, now, .. } = scan;
    finished.flush();
    if options.apply && options.only.is_empty() {
        let keep = options.settings.keep_archive_days.saturating_mul(24 * 60 * 60 * 1000);
        match archive::expire(store, now, keep, &*options.guarded) {
            Ok(ids) => report.expired = ids,
            Err(error) => report.errors.push(format!("archive expiry: {error}")),
        }
    }
    Ok(report)
}

/// Acts on a verdict with the worktree's facts and what works where read
/// again now, and the verdict decided again from them: the scan may be
/// minutes old, and a worktree whose verdict changed meanwhile stays.
fn act(
    repo: &inventory::Repo,
    path: &std::path::Path,
    planned: &Verdict,
    options: &Options,
    pressure: Pressure,
    store: &Store,
    preserve: &archive::Preservation<'_>,
) -> Result<(u64, Option<String>), String> {
    let processes = (options.uses)()?;
    let fresh = inventory::rescan(repo, path)?;
    let verdict = judge(repo, &fresh, options, &processes, pressure, now_ms());
    if verdict.action != planned.action {
        return Err(format!("it changed since the scan ({}); it stays", verdict.reason));
    }
    let facts = fresh.facts.as_ref().map_err(Clone::clone)?;
    match verdict.action {
        Action::Keep => Ok((0, None)),
        Action::Trim => archive::trim_guarded(&fresh, facts, &*options.uses, preserve)
            .map(|freed| (freed, None)),
        Action::Reclaim | Action::Archive | Action::Park => archive::reclaim_guarded(
            repo,
            &fresh,
            facts,
            verdict.action,
            &verdict.reason,
            store,
            &*options.uses,
            &*options.open,
            preserve,
        )
        .map(|manifest| (manifest.freed, Some(manifest.id))),
    }
}

/// What acting on a worktree frees: its whole folder, or its build output
/// for a trim.
fn measure(
    worktree: &inventory::Worktree,
    action: Action,
    facts: Option<&inventory::Facts>,
) -> u64 {
    if action == Action::Park {
        return 0;
    }
    let deadline = crate::inventory_fs::deadline_after(MEASURE);
    let parts: Vec<PathBuf> = facts
        .map(|f| f.build_output.iter().map(|p| PathBuf::from(p.trim_end_matches('/'))).collect())
        .unwrap_or_default();
    let sizes = disk::sizes_memo(&worktree.path, &parts, deadline);
    match action {
        Action::Trim => sizes.parts.values().sum(),
        _ => sizes.total,
    }
}

fn outcome(result: Result<(u64, Option<String>), String>) -> Outcome {
    match result {
        Ok((freed, archive)) => Outcome { ok: true, freed, archive, error: None },
        Err(error) => Outcome { ok: false, freed: 0, archive: None, error: Some(error) },
    }
}
