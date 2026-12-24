//! Every linked worktree of the repositories under some folders, and what
//! is in it. Read only: git reads run confined (`cmux-git`) and never take
//! an optional lock, so a scan never rewrites an index and never makes a
//! worktree look used.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_git::Repository;
use cmux_git::run::Override;
use serde::{Deserialize, Serialize};

pub use crate::finished_memo::FinishedMemo;
use crate::git::{self, is_object_id, records};
pub use crate::owner::{OWNER_FILE, Owner, owner};

/// Ignored folders that only hold what a build or an install made, by name
/// at any depth, with the files one of which must sit beside it (none: the
/// name alone says it): removed without being archived. Anything else
/// ignored (a `.env`, a notes folder, a `target/` with no `Cargo.toml`
/// beside it, generated sources) is ignored data and is archived.
pub const BUILD_OUTPUT: &[(&str, &[&str])] = &[
    ("node_modules", &["package.json"]),
    ("target", &["Cargo.toml"]),
    (".build", &["Package.swift"]),
    ("DerivedData", &[]),
    (".next", &["package.json"]),
    (".turbo", &["package.json", "turbo.json"]),
    (".nuxt", &["package.json"]),
    (".svelte-kit", &["package.json"]),
    (".parcel-cache", &["package.json"]),
    (".vite", &["package.json"]),
    (".zig-cache", &["build.zig"]),
    ("zig-cache", &["build.zig"]),
    ("zig-out", &["build.zig"]),
    ("__pycache__", &[]),
    (".pytest_cache", &[]),
    (".mypy_cache", &[]),
    (".ruff_cache", &[]),
    (".gradle", &["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"]),
    ("Pods", &["Podfile"]),
];

/// The most bytes of untracked and ignored data an archive takes into git;
/// a worktree with more is kept, with that as its reason.
pub const MAX_ARCHIVED_DATA: u64 = 512 << 20;
/// The most changed files whose times are read for the last activity.
const MAX_STATS: usize = 4000;
/// How long the walk of one worktree's ignored data may take.
pub(crate) const DATA_WALK: Duration = Duration::from_secs(15);

/// A repository and its linked worktrees.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Repo {
    /// The common git folder every worktree shares.
    pub common_dir: PathBuf,
    /// The main checkout; `None` for a bare repository.
    pub main_root: Option<PathBuf>,
    pub worktrees: Vec<Worktree>,
    #[serde(skip)]
    pub(crate) overrides: Vec<Override>,
    /// The bases `finished` compares with.
    #[serde(skip)]
    pub(crate) bases: Vec<String>,
    #[serde(skip)]
    pub(crate) finished: Arc<FinishedMemo>,
}

/// One linked worktree.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Worktree {
    pub path: PathBuf,
    pub branch: Option<String>,
    pub head: Option<String>,
    /// `git worktree lock`ed: never touched.
    pub locked: bool,
    /// Its folder is gone; `git worktree prune` forgets it.
    pub prunable: bool,
    /// What is in it, or why it could not be read.
    pub facts: Result<Facts, String>,
}

/// What a worktree holds and when it was last used.
#[derive(Debug, Clone, Default, Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Facts {
    /// Its private git folder (`<common>/worktrees/<name>`).
    pub git_dir: PathBuf,
    /// A rebase, merge, cherry-pick, revert, am or bisect is under way.
    pub operation: Option<String>,
    /// Tracked paths that differ from HEAD (staged or not).
    pub changed: u32,
    /// Untracked files, relative to the worktree.
    pub untracked: Vec<String>,
    /// Commits on HEAD that no remote-tracking ref has.
    pub unpushed: u32,
    /// The repository has remote-tracking refs at all.
    pub has_remotes: bool,
    /// Why HEAD's work is already on a base branch, if it is.
    pub finished: Option<String>,
    /// Milliseconds since the epoch of the last sign of use: HEAD's newest
    /// reflog entry, the index, the top folder, a changed file, anything in
    /// its private git folder, and the branch's refs (local and
    /// remote-tracking) in the common folder. An owner that works through
    /// `git -C` from elsewhere changes only the last two.
    pub last_activity_ms: u64,
    /// The session that made it, as `wt new` recorded it (`wt-owner.json`
    /// in its private git folder).
    pub owner: Option<Owner>,
    /// Ignored folders and files that are build output (relative).
    pub build_output: Vec<String>,
    /// Ignored entries that are not build output (relative): archived.
    pub ignored_data: Vec<String>,
    /// Bytes of the untracked files and ignored data an archive would take.
    pub archived_bytes: u64,
    /// A reason no archive can keep everything (a nested repository, a
    /// changed submodule, too much data): the worktree is kept.
    pub unarchivable: Option<String>,
    /// Sparse-checkout patterns, when the worktree checks out sparsely.
    pub sparse: Option<Sparse>,
    /// Populated submodules (relative paths).
    pub submodules: Vec<String>,
}

/// A worktree's sparse checkout.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Sparse {
    pub cone: bool,
    pub patterns: Vec<String>,
}

impl Facts {
    /// Nothing lives only here: no change, no untracked file, no ignored
    /// data and no commit a remote lacks.
    pub fn is_clean_and_pushed(&self) -> bool {
        self.changed == 0
            && self.untracked.is_empty()
            && self.ignored_data.is_empty()
            && self.unpushed == 0
            && self.has_remotes
    }
}

/// Whether a folder is one no git may run in unasked: on macOS a read inside
/// a privacy-protected folder (Desktop, Documents, iCloud Drive, another
/// volume, ...) raises a prompt naming the app, on a screen that may have
/// nobody at it (LAUNCH-NO-TCC-PROMPTS). acpmux passes
/// `protected_folders::in_protected_location`; the crate keeps no list of its own.
pub type Guarded = dyn Fn(&Path) -> bool + Send + Sync;

/// The repositories at or one level under each of `roots`, plus those of
/// `extra` folders (session folders), each once. A folder `guarded` names,
/// and a repository whose git folder or main checkout it names, is skipped
/// before any git runs there: a session someone once ran on the Desktop is
/// no reason to read the Desktop at every daemon start.
pub fn repositories(roots: &[PathBuf], extra: &[PathBuf], guarded: &Guarded) -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    for root in roots {
        candidates.push(root.clone());
        if let Ok(entries) = std::fs::read_dir(root) {
            let mut children: Vec<PathBuf> = entries
                .flatten()
                .filter(|e| e.file_type().is_ok_and(|t| t.is_dir() || t.is_symlink()))
                .map(|e| e.path())
                .collect();
            children.sort();
            candidates.extend(children);
        }
    }
    candidates.extend(extra.iter().cloned());
    let mut seen = HashSet::new();
    let mut found = Vec::new();
    for folder in candidates {
        // A stat raises no prompt; a git run in the folder reads inside it.
        if guarded(&folder) {
            continue;
        }
        if !folder.join(".git").exists() && !extra.contains(&folder) {
            continue;
        }
        // A linked worktree's `.git` file names its repository's git folder,
        // which git reads first: one in a guarded folder is skipped unread.
        if linked_git_dir(&folder).is_some_and(|dir| guarded(&dir)) {
            continue;
        }
        let Some(common) = common_dir(&folder) else { continue };
        if guarded(&common) || cmux_git::main_root(&common).is_some_and(guarded) {
            continue;
        }
        if seen.insert(common.clone()) {
            found.push(common);
        }
    }
    found
}

/// The git folder a linked worktree's `.git` file names (`gitdir: <path>`),
/// read in the process: no git run.
fn linked_git_dir(folder: &Path) -> Option<PathBuf> {
    use std::io::Read as _;
    let path = folder.join(".git");
    if !std::fs::symlink_metadata(&path).ok()?.is_file() {
        return None;
    }
    let mut text = String::new();
    std::fs::File::open(&path).ok()?.take(4096).read_to_string(&mut text).ok()?;
    let named = PathBuf::from(text.lines().next()?.strip_prefix("gitdir:")?.trim());
    Some(if named.is_absolute() { named } else { folder.join(named) })
}

/// The common git folder of a checkout whose `.git` is a folder or a linked worktree's `.git`
/// file, read from the files git itself reads (`.git`, a `gitdir:` line, the git folder's
/// `commondir`): no process. `None` when the layout is anything else (a bare repository, a
/// `.git` that is neither), which [`common_dir`] hands to git. A fork of the daemon takes every
/// allocator lock in it, so one run of git per candidate folder of a scan stalled every thread
/// that allocated meanwhile.
pub(crate) fn common_dir_from_files(folder: &Path) -> Option<PathBuf> {
    use std::io::Read as _;
    let dot_git = folder.join(".git");
    let meta = std::fs::symlink_metadata(&dot_git).ok()?;
    let git_dir = if meta.is_dir() {
        dot_git
    } else if meta.is_file() {
        linked_git_dir(folder)?
    } else {
        return None;
    };
    let git_dir = std::fs::canonicalize(git_dir).ok()?;
    // A linked worktree's git folder names the common one (relative to itself); the main one has
    // no such file.
    let mut text = String::new();
    match std::fs::File::open(git_dir.join("commondir")) {
        Ok(file) => {
            file.take(4096).read_to_string(&mut text).ok()?;
            let named = PathBuf::from(text.lines().next()?.trim());
            let common = if named.is_absolute() { named } else { git_dir.join(named) };
            std::fs::canonicalize(common).ok()
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            // The common folder holds the object store; anything else is not one to guess at.
            git_dir.join("objects").is_dir().then_some(git_dir)
        }
        Err(_) => None,
    }
}

/// The common git folder of the repository `folder` is in.
pub(crate) fn common_dir(folder: &Path) -> Option<PathBuf> {
    if !folder.is_dir() {
        return None;
    }
    if let Some(common) = common_dir_from_files(folder) {
        return Some(common);
    }
    let out =
        git::try_line(folder, &[], &["rev-parse", "--path-format=absolute", "--git-common-dir"])?;
    std::fs::canonicalize(out).ok()
}

/// Reads a repository's linked worktrees and their facts.
pub fn scan(common_dir: &Path, bases: &[String]) -> Result<Repo, String> {
    scan_with_memo(common_dir, bases, Arc::clone(&FINISHED))
}

/// Reads a repository using the supplied finished-answer memo. The memo is
/// shared by all repositories in one cleanup pass and may persist answers.
pub fn scan_with_memo(
    common_dir: &Path,
    bases: &[String],
    finished: Arc<FinishedMemo>,
) -> Result<Repo, String> {
    scan_guarded(common_dir, bases, finished, &|_| false)
}

/// `scan_with_memo` without the linked worktrees `guarded` names: no git
/// runs in them and the pass never acts on them (a worktree someone put on
/// the Desktop stays as it is).
pub fn scan_guarded(
    common_dir: &Path,
    bases: &[String],
    finished: Arc<FinishedMemo>,
    guarded: &Guarded,
) -> Result<Repo, String> {
    let prep = prepare_repo(common_dir, bases, guarded, &[])?;
    let worktrees = scan_entries(
        prep.entries,
        &prep.common_dir,
        &prep.overrides,
        &prep.bases,
        &finished,
        &prep.cache,
        true,
    );
    Ok(Repo {
        common_dir: prep.common_dir,
        main_root: prep.main_root,
        worktrees,
        overrides: prep.overrides,
        bases: prep.bases,
        finished,
    })
}

/// [`scan_guarded`] for only the linked worktrees `paths` names, all of
/// `common_dir`: each read from its own files ([`entry_of`]), the rest of
/// the repository's worktrees neither listed nor read, so cleaning up one
/// folder costs the same with 10 linked worktrees or 1,300. Paths whose
/// files say anything unusual come from one listing; a path that is no
/// linked worktree is left out.
pub fn scan_paths(
    common_dir: &Path,
    bases: &[String],
    finished: Arc<FinishedMemo>,
    guarded: &Guarded,
    paths: &[PathBuf],
) -> Result<Repo, String> {
    let prep = prepare_repo(common_dir, bases, guarded, paths)?;
    let worktrees = scan_entries(
        prep.entries,
        &prep.common_dir,
        &prep.overrides,
        &prep.bases,
        &finished,
        &prep.cache,
        true,
    );
    Ok(Repo {
        common_dir: prep.common_dir,
        main_root: prep.main_root,
        worktrees,
        overrides: prep.overrides,
        bases: prep.bases,
        finished,
    })
}

/// Outcome of scanning one repository in a multi-repository pass.
pub(crate) enum RepoScanOutcome {
    Ready(Repo),
    Error(String),
    TimedOut,
}

struct PreparedRepo {
    common_dir: PathBuf,
    main_root: Option<PathBuf>,
    overrides: Vec<Override>,
    bases: Vec<String>,
    entries: Vec<ListEntry>,
    cache: RepoScanCache,
}

fn prepare_repo(
    common_dir: &Path,
    bases: &[String],
    guarded: &Guarded,
    paths: &[PathBuf],
) -> Result<PreparedRepo, String> {
    let main_root = cmux_git::main_root(common_dir).map(Path::to_path_buf);
    let anchor = main_root.clone().unwrap_or_else(|| common_dir.to_path_buf());
    let overrides = cmux_git::filter_overrides(&anchor).map_err(|f| f.reason())?;
    let mut all_bases = bases.to_vec();
    if let Ok(out) = git::read(&anchor, &overrides, &["config", "--get-all", "worktreeCare.base"]) {
        all_bases.extend(String::from_utf8_lossy(&out).lines().map(str::to_string));
    }
    let mut entries = Vec::new();
    if paths.is_empty() {
        let listing = git::read(&anchor, &overrides, &["worktree", "list", "--porcelain", "-z"])?;
        for (index, entry) in parse_worktree_list(&listing).into_iter().enumerate() {
            if index == 0
                || main_root.as_deref().is_some_and(|main| same_path(main, &entry.path))
                || entry.bare
                || same_path(common_dir, &entry.path)
                || guarded(&entry.path)
            {
                continue;
            }
            entries.push(entry);
        }
    } else {
        let mut unusual = Vec::new();
        for path in paths.iter().filter(|path| !guarded(path)) {
            match entry_of(common_dir, &overrides, path) {
                Some(entry) => entries.push(entry),
                None => unusual.push(path),
            }
        }
        if !unusual.is_empty() {
            let listing =
                git::read(&anchor, &overrides, &["worktree", "list", "--porcelain", "-z"])?;
            entries.extend(parse_worktree_list(&listing).into_iter().skip(1).filter(|entry| {
                !entry.bare
                    && !main_root.as_deref().is_some_and(|main| same_path(main, &entry.path))
                    && !guarded(&entry.path)
                    && unusual.iter().any(|path| same_path(path, &entry.path))
            }));
        }
    }
    Ok(PreparedRepo {
        common_dir: common_dir.to_path_buf(),
        main_root,
        overrides,
        bases: all_bases,
        entries,
        cache: RepoScanCache::default(),
    })
}

/// Scans multiple repositories in one pass using a bounded git worker pool
/// across both repositories and their linked worktrees, preserving
/// deterministic output order, `walk_memo` reuse on the calling thread, and
/// `deadline`.
pub(crate) fn scan_repos(
    repositories: &[(PathBuf, Vec<PathBuf>)],
    finished: &Arc<FinishedMemo>,
    guarded: &Guarded,
    deadline: Instant,
) -> Vec<RepoScanOutcome> {
    if repositories.is_empty() {
        return Vec::new();
    }
    let workers = git_worker_count(repositories.len());
    type PreparedSlot = Mutex<Option<Result<PreparedRepo, Option<String>>>>;
    let prepared: Vec<PreparedSlot> = (0..repositories.len()).map(|_| Mutex::new(None)).collect();
    if workers <= 1 {
        for ((common, paths), slot) in repositories.iter().zip(&prepared) {
            let res = if Instant::now() >= deadline {
                Err(None)
            } else {
                prepare_repo(common, &[], guarded, paths).map_err(Some)
            };
            *slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(res);
        }
    } else {
        let next = AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(|| {
                    loop {
                        let idx = next.fetch_add(1, Ordering::Relaxed);
                        let (Some((common, paths)), Some(slot)) =
                            (repositories.get(idx), prepared.get(idx))
                        else {
                            break;
                        };
                        let res = if Instant::now() >= deadline {
                            Err(None)
                        } else {
                            prepare_repo(common, &[], guarded, paths).map_err(Some)
                        };
                        *slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(res);
                    }
                });
            }
        });
    }

    let mut repos_state: Vec<Result<PreparedRepo, Option<String>>> = prepared
        .into_iter()
        .map(|slot| slot.into_inner().unwrap_or_else(|e| e.into_inner()).unwrap_or(Err(None)))
        .collect();

    // Classify every worktree against `walk_memo` on the calling thread (thread-local).
    let now = now_ms();
    let use_memo = crate::walk_memo::is_open();
    let mut plans: Vec<Vec<WorktreePlan>> = Vec::with_capacity(repos_state.len());
    let mut pending: Vec<(usize, usize)> = Vec::new();
    for (r_idx, state) in repos_state.iter().enumerate() {
        let Ok(prep) = state else {
            plans.push(Vec::new());
            continue;
        };
        let mut repo_plans = Vec::with_capacity(prep.entries.len());
        for (w_idx, entry) in prep.entries.iter().enumerate() {
            let plan = classify_entry(entry, &prep.common_dir, use_memo, now);
            if matches!(plan, WorktreePlan::MemoHit(_) | WorktreePlan::ReadFresh) {
                pending.push((r_idx, w_idx));
            }
            repo_plans.push(plan);
        }
        plans.push(repo_plans);
    }

    // Run all git inspection tasks across repos in one bounded worker pool.
    type TaskFactsSlot = Mutex<Option<Option<Result<Facts, String>>>>;
    let task_results: Vec<TaskFactsSlot> = (0..pending.len()).map(|_| Mutex::new(None)).collect();
    let git_workers = git_worker_count(pending.len());
    let run_one = |task_idx: usize| {
        let Some(slot) = task_results.get(task_idx) else { return };
        if Instant::now() >= deadline {
            *slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(None);
            return;
        }
        let Some(&(r_idx, w_idx)) = pending.get(task_idx) else { return };
        let Some(Ok(prep)) = repos_state.get(r_idx) else { return };
        let Some(entry) = prep.entries.get(w_idx) else { return };
        let Some(plan) = plans.get(r_idx).and_then(|repo_plans| repo_plans.get(w_idx)) else {
            return;
        };
        let res = match plan {
            WorktreePlan::MemoHit(cached) => {
                let mut facts = Facts { owner: owner(&cached.git_dir), ..cached.as_ref().clone() };
                remote_facts(
                    entry,
                    &prep.common_dir,
                    &prep.overrides,
                    &prep.bases,
                    finished,
                    &prep.cache,
                    &mut facts,
                )
                .map(|()| facts)
            }
            WorktreePlan::ReadFresh => {
                facts(entry, &prep.common_dir, &prep.overrides, &prep.bases, finished, &prep.cache)
            }
            WorktreePlan::Gone => Err("its folder is gone".to_string()),
        };
        *slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(Some(res));
    };

    if git_workers <= 1 {
        for i in 0..pending.len() {
            run_one(i);
        }
    } else {
        let next = AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..git_workers {
                scope.spawn(|| {
                    loop {
                        let idx = next.fetch_add(1, Ordering::Relaxed);
                        if idx >= pending.len() {
                            break;
                        }
                        run_one(idx);
                    }
                });
            }
        });
    }

    // Map task outputs back to (r_idx, w_idx) and update `walk_memo` on the calling thread.
    let mut by_slot: HashMap<(usize, usize), Option<Result<Facts, String>>> =
        HashMap::with_capacity(pending.len());
    for (key, slot) in pending.into_iter().zip(&task_results) {
        let val = slot.lock().unwrap_or_else(|e| e.into_inner()).take().flatten();
        by_slot.insert(key, val);
    }

    let mut outcomes = Vec::with_capacity(repos_state.len());
    // `plans` has one row per repository and one plan per entry (built from the same lists above).
    for (r_idx, (state, repo_plans)) in repos_state.drain(..).zip(&plans).enumerate() {
        let prep = match state {
            Ok(prep) => prep,
            Err(Some(err)) => {
                outcomes.push(RepoScanOutcome::Error(err));
                continue;
            }
            Err(None) => {
                outcomes.push(RepoScanOutcome::TimedOut);
                continue;
            }
        };
        let mut timed_out = false;
        let mut worktrees = Vec::with_capacity(prep.entries.len());
        for (w_idx, (entry, plan)) in prep.entries.into_iter().zip(repo_plans).enumerate() {
            let facts_res = match plan {
                WorktreePlan::Gone => Err("its folder is gone".to_string()),
                WorktreePlan::MemoHit(_) | WorktreePlan::ReadFresh => {
                    match by_slot.remove(&(r_idx, w_idx)).flatten() {
                        Some(res) => {
                            if matches!(plan, WorktreePlan::ReadFresh)
                                && use_memo
                                && let Ok(read) = &res
                            {
                                let sig = signature(&entry, &prep.common_dir, &read.git_dir);
                                crate::walk_memo::keep_facts(&entry.path, now, sig, read);
                            }
                            res
                        }
                        None => {
                            timed_out = true;
                            break;
                        }
                    }
                }
            };
            worktrees.push(Worktree {
                path: entry.path,
                branch: entry.branch,
                head: entry.head,
                locked: entry.locked,
                prunable: entry.prunable,
                facts: facts_res,
            });
        }
        if timed_out {
            outcomes.push(RepoScanOutcome::TimedOut);
        } else {
            outcomes.push(RepoScanOutcome::Ready(Repo {
                common_dir: prep.common_dir,
                main_root: prep.main_root,
                worktrees,
                overrides: prep.overrides,
                bases: prep.bases,
                finished: Arc::clone(finished),
            }));
        }
    }
    outcomes
}

/// One worktree of `repo` read again now, for a decision about to act.
///
/// Its entry comes from its own files ([`entry_of`]), so the cost is the
/// same with 10 linked worktrees or 1,300: listing them all (`git worktree
/// list`) for each one acted on made a pass quadratic in their count, and
/// a pass acts on each worktree it reclaims twice (the act, the archive's
/// check). The listing is the fallback when its files say anything unusual.
pub fn rescan(repo: &Repo, path: &Path) -> Result<Worktree, String> {
    let entry = match entry_of(&repo.common_dir, &repo.overrides, path) {
        Some(entry) => entry,
        None => {
            let anchor = repo.main_root.clone().unwrap_or_else(|| repo.common_dir.clone());
            let listing =
                git::read(&anchor, &repo.overrides, &["worktree", "list", "--porcelain", "-z"])?;
            parse_worktree_list(&listing)
                .into_iter()
                .skip(1)
                .find(|entry| same_path(&entry.path, path))
                .ok_or_else(|| format!("{} is no longer a worktree", path.display()))?
        }
    };
    // Afresh: what a pass acts on is never what a memo remembers.
    let cache = RepoScanCache::default();
    Ok(worktree(
        entry,
        &repo.common_dir,
        &repo.overrides,
        &repo.bases,
        &repo.finished,
        &cache,
        false,
    ))
}

/// A linked worktree's listing entry as `git worktree list` gives it, read
/// from the worktree's own files: its `.git` file, the folder that names
/// under `<common>/worktrees/`, that folder's pointer back, its HEAD and its
/// lock. One git run (the commit a branch names), whatever the count of
/// worktrees. `None` when anything differs from an ordinary, present linked
/// worktree of `common_dir` (gone, moved, another repository's, a HEAD that
/// is no branch and no commit, a branch with no commit yet): the caller
/// lists them all and reads git's own answer.
fn entry_of(common_dir: &Path, overrides: &[Override], path: &Path) -> Option<ListEntry> {
    let admin = std::fs::canonicalize(linked_git_dir(path)?).ok()?;
    let worktrees = std::fs::canonicalize(common_dir).ok()?.join("worktrees");
    if admin.parent()? != worktrees {
        return None;
    }
    let read = |name: &str| -> Option<String> {
        use std::io::Read as _;
        let mut text = String::new();
        std::fs::File::open(admin.join(name)).ok()?.take(4096).read_to_string(&mut text).ok()?;
        Some(text.trim_end_matches(['\n', '\r']).to_string())
    };
    // The listing names the folder its pointer back names, `.git` taken off.
    let back = PathBuf::from(read("gitdir")?);
    let back = if back.is_absolute() { back } else { admin.join(back) };
    if back.file_name()? != ".git" || !same_path(&back, &path.join(".git")) {
        return None;
    }
    let listed = back.parent()?.to_path_buf();
    let head = read("HEAD")?;
    let mut entry =
        ListEntry { path: listed, locked: admin.join("locked").exists(), ..ListEntry::default() };
    if let Some(branch) = head.strip_prefix("ref: refs/heads/") {
        let commit = git::try_line(path, overrides, &["rev-parse", "--verify", "--quiet", "HEAD"])?;
        if !is_object_id(&commit) {
            return None;
        }
        entry.branch = Some(branch.to_string());
        entry.head = Some(commit);
    } else if is_object_id(&head) {
        entry.head = Some(head);
    } else {
        return None;
    }
    Some(entry)
}

/// Per-repository memo shared across all worktrees during a single scan pass,
/// eliminating redundant repo-wide git calls (`for-each-ref refs/remotes/`,
/// `for-each-ref refs/replace/`, base-ref resolution, and duplicate `rev-list`
/// walks for worktrees sharing the same HEAD commit).
#[derive(Default)]
struct RepoScanCache {
    has_remotes: Mutex<Option<Result<bool, String>>>,
    rewritten_history: Mutex<Option<bool>>,
    base_commits: Mutex<HashMap<String, Option<String>>>,
    unpushed_by_head: Mutex<HashMap<String, Result<u32, String>>>,
}

impl RepoScanCache {
    fn has_remotes(&self, root: &Path, overrides: &[Override]) -> Result<bool, String> {
        if let Some(cached) = self.has_remotes.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            return cached;
        }
        let res = git::read(root, overrides, &["for-each-ref", "--count=1", "refs/remotes/"])
            .map(|out| !out.is_empty());
        *self.has_remotes.lock().unwrap_or_else(|e| e.into_inner()) = Some(res.clone());
        res
    }

    fn rewritten_history(&self, root: &Path, objects: &Path, overrides: &[Override]) -> bool {
        if let Some(cached) = *self.rewritten_history.lock().unwrap_or_else(|e| e.into_inner()) {
            return cached;
        }
        let val = rewritten_history(root, objects, overrides);
        *self.rewritten_history.lock().unwrap_or_else(|e| e.into_inner()) = Some(val);
        val
    }

    fn base_commit(&self, root: &Path, overrides: &[Override], base: &str) -> Option<String> {
        if let Some(cached) =
            self.base_commits.lock().unwrap_or_else(|e| e.into_inner()).get(base).cloned()
        {
            return cached;
        }
        let commit = git::try_line(
            root,
            overrides,
            &["rev-parse", "--verify", "--quiet", &format!("{base}^{{commit}}")],
        );
        self.base_commits
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(base.to_string(), commit.clone());
        commit
    }

    fn unpushed_for_head(
        &self,
        root: &Path,
        overrides: &[Override],
        head: &str,
    ) -> Result<u32, String> {
        if let Some(cached) =
            self.unpushed_by_head.lock().unwrap_or_else(|e| e.into_inner()).get(head).cloned()
        {
            return cached;
        }
        let res = git::line(root, overrides, &["rev-list", "--count", head, "--not", "--remotes"])
            .map(|count| count.parse().unwrap_or(u32::MAX));
        self.unpushed_by_head
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(head.to_string(), res.clone());
        res
    }
}

const MAX_GIT_WORKERS: usize = 6;

fn git_worker_count(tasks: usize) -> usize {
    if tasks <= 1 {
        return 1;
    }
    let cpus = std::thread::available_parallelism().map_or(4, |n| n.get());
    tasks.min(cpus.clamp(1, MAX_GIT_WORKERS))
}

enum WorktreePlan {
    Gone,
    MemoHit(Box<Facts>),
    ReadFresh,
}

fn classify_entry(entry: &ListEntry, common_dir: &Path, use_memo: bool, now: u64) -> WorktreePlan {
    if entry.prunable || !entry.path.is_dir() {
        return WorktreePlan::Gone;
    }
    if use_memo
        && let Some(cached) =
            crate::walk_memo::facts(&entry.path, now, |f| signature(entry, common_dir, &f.git_dir))
    {
        return WorktreePlan::MemoHit(Box::new(cached));
    }
    WorktreePlan::ReadFresh
}

fn scan_entries(
    entries: Vec<ListEntry>,
    common_dir: &Path,
    overrides: &[Override],
    bases: &[String],
    finished_memo: &FinishedMemo,
    cache: &RepoScanCache,
    memo: bool,
) -> Vec<Worktree> {
    if entries.len() <= 1 {
        return entries
            .into_iter()
            .map(|entry| worktree(entry, common_dir, overrides, bases, finished_memo, cache, memo))
            .collect();
    }
    let now = now_ms();
    let use_memo = memo && crate::walk_memo::is_open();
    let plans: Vec<WorktreePlan> =
        entries.iter().map(|e| classify_entry(e, common_dir, use_memo, now)).collect();
    let pending: Vec<usize> = plans
        .iter()
        .enumerate()
        .filter_map(|(i, p)| {
            matches!(p, WorktreePlan::MemoHit(_) | WorktreePlan::ReadFresh).then_some(i)
        })
        .collect();

    let results: Vec<Mutex<Option<Result<Facts, String>>>> =
        (0..entries.len()).map(|_| Mutex::new(None)).collect();
    let workers = git_worker_count(pending.len());
    let run_idx = |entry_idx: usize| {
        let (Some(entry), Some(plan), Some(slot)) =
            (entries.get(entry_idx), plans.get(entry_idx), results.get(entry_idx))
        else {
            return;
        };
        let res = match plan {
            WorktreePlan::MemoHit(cached) => {
                let mut facts = Facts { owner: owner(&cached.git_dir), ..cached.as_ref().clone() };
                remote_facts(entry, common_dir, overrides, bases, finished_memo, cache, &mut facts)
                    .map(|()| facts)
            }
            WorktreePlan::ReadFresh => {
                facts(entry, common_dir, overrides, bases, finished_memo, cache)
            }
            WorktreePlan::Gone => Err("its folder is gone".to_string()),
        };
        *slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(res);
    };

    if workers <= 1 {
        for &idx in &pending {
            run_idx(idx);
        }
    } else {
        let next = AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(|| {
                    loop {
                        let p = next.fetch_add(1, Ordering::Relaxed);
                        let Some(&idx) = pending.get(p) else { break };
                        run_idx(idx);
                    }
                });
            }
        });
    }

    // `plans` and `results` have one row per entry (built from `entries` above).
    entries
        .into_iter()
        .zip(plans.iter().zip(results))
        .map(|(entry, (plan, slot))| {
            let facts_res = match plan {
                WorktreePlan::Gone => Err("its folder is gone".to_string()),
                WorktreePlan::MemoHit(_) | WorktreePlan::ReadFresh => {
                    let res = slot
                        .into_inner()
                        .unwrap_or_else(|e| e.into_inner())
                        .unwrap_or_else(|| Err("scan worker produced no result".to_string()));
                    if matches!(plan, WorktreePlan::ReadFresh)
                        && use_memo
                        && let Ok(read) = &res
                    {
                        let sig = signature(&entry, common_dir, &read.git_dir);
                        crate::walk_memo::keep_facts(&entry.path, now, sig, read);
                    }
                    res
                }
            };
            Worktree {
                path: entry.path,
                branch: entry.branch,
                head: entry.head,
                locked: entry.locked,
                prunable: entry.prunable,
                facts: facts_res,
            }
        })
        .collect()
}

fn worktree(
    entry: ListEntry,
    common_dir: &Path,
    overrides: &[Override],
    bases: &[String],
    finished_memo: &FinishedMemo,
    cache: &RepoScanCache,
    memo: bool,
) -> Worktree {
    let facts = if entry.prunable || !entry.path.is_dir() {
        Err("its folder is gone".to_string())
    } else if memo && crate::walk_memo::is_open() {
        let now = now_ms();
        match crate::walk_memo::facts(&entry.path, now, |f| {
            signature(&entry, common_dir, &f.git_dir)
        }) {
            // Whether its owner still runs, and what a fetch moved, are asked every time.
            Some(facts) => {
                let mut facts = Facts { owner: owner(&facts.git_dir), ..facts };
                remote_facts(&entry, common_dir, overrides, bases, finished_memo, cache, &mut facts)
                    .map(|()| facts)
            }
            None => {
                let facts = facts(&entry, common_dir, overrides, bases, finished_memo, cache);
                if let Ok(read) = &facts {
                    let sig = signature(&entry, common_dir, &read.git_dir);
                    crate::walk_memo::keep_facts(&entry.path, now, sig, read);
                }
                facts
            }
        }
    } else {
        facts(&entry, common_dir, overrides, bases, finished_memo, cache)
    };
    Worktree {
        path: entry.path,
        branch: entry.branch,
        head: entry.head,
        locked: entry.locked,
        prunable: entry.prunable,
        facts,
    }
}

/// What a worktree's facts were read under, from stats alone: HEAD and the
/// branch the listing names, and the times of its folder, its `.git` file,
/// its private git folder's HEAD, index and reflog, and the branch's local
/// ref and reflog. A commit, checkout, stage or new top-level file moves one.
/// A fetch or push does not: the common folder is shared by every lane's
/// worktree and fetched all day, so naming it here kept any facts from being
/// reused; what a fetch moves is read afresh ([`remote_facts`]).
fn signature(entry: &ListEntry, common_dir: &Path, git_dir: &Path) -> crate::walk_memo::Signature {
    let mut paths = vec![
        entry.path.clone(),
        entry.path.join(".git"),
        git_dir.to_path_buf(),
        git_dir.join("HEAD"),
        git_dir.join("index"),
        git_dir.join("logs/HEAD"),
    ];
    if let Some(branch) = entry.branch.as_deref().filter(|b| !b.split('/').any(|p| p == "..")) {
        paths.push(common_dir.join("refs/heads").join(branch));
        paths.push(common_dir.join("logs/refs/heads").join(branch));
    }
    crate::walk_memo::Signature {
        head: entry.head.clone(),
        branch: entry.branch.clone(),
        times: paths.iter().map(|p| change_time_ns(p)).collect(),
    }
}

/// A path's last change (the later of its modification and status change),
/// in nanoseconds; 0 when it is not there.
fn change_time_ns(path: &Path) -> u64 {
    let Ok(meta) = std::fs::symlink_metadata(path) else { return 0 };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let ns = |s: i64, n: i64| (s.max(0) as u64).saturating_mul(1_000_000_000) + n.max(0) as u64;
        ns(meta.mtime(), meta.mtime_nsec()).max(ns(meta.ctime(), meta.ctime_nsec()))
    }
    #[cfg(not(unix))]
    {
        meta.modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map_or(0, |d| d.as_nanos() as u64)
    }
}

pub(crate) fn same_path(a: &Path, b: &Path) -> bool {
    a == b
        || match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
            (Ok(a), Ok(b)) => a == b,
            _ => false,
        }
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct ListEntry {
    pub path: PathBuf,
    pub head: Option<String>,
    pub branch: Option<String>,
    pub bare: bool,
    pub locked: bool,
    pub prunable: bool,
}

/// `git worktree list --porcelain -z`: attribute records, an empty record
/// between worktrees.
pub(crate) fn parse_worktree_list(bytes: &[u8]) -> Vec<ListEntry> {
    let mut entries = Vec::new();
    let mut current: Option<ListEntry> = None;
    for record in bytes.split(|b| *b == 0) {
        let text = String::from_utf8_lossy(record);
        if text.is_empty() {
            entries.extend(current.take());
            continue;
        }
        let (key, value) = text.split_once(' ').unwrap_or((&text, ""));
        if key == "worktree" {
            entries.extend(current.take());
            current = Some(ListEntry { path: PathBuf::from(value), ..ListEntry::default() });
            continue;
        }
        let Some(entry) = current.as_mut() else { continue };
        match key {
            "HEAD" if is_object_id(value) => entry.head = Some(value.to_string()),
            "branch" => entry.branch = value.strip_prefix("refs/heads/").map(str::to_string),
            "bare" => entry.bare = true,
            "locked" => entry.locked = true,
            "prunable" => entry.prunable = true,
            _ => {}
        }
    }
    entries.extend(current);
    entries
}

fn has_valid_head(entry: &ListEntry) -> bool {
    entry.head.as_deref().is_some_and(|h| !h.bytes().all(|b| b == b'0'))
}

fn facts(
    entry: &ListEntry,
    common_dir: &Path,
    overrides: &[Override],
    bases: &[String],
    finished_memo: &FinishedMemo,
    cache: &RepoScanCache,
) -> Result<Facts, String> {
    let root = &entry.path;
    let git_dir = match linked_git_dir(root).and_then(|p| std::fs::canonicalize(p).ok()) {
        Some(dir) => dir,
        None => PathBuf::from(git::line(root, overrides, &["rev-parse", "--absolute-git-dir"])?),
    };
    let mut facts = Facts { git_dir: git_dir.clone(), ..Facts::default() };
    facts.operation = operation(&git_dir);
    if !has_valid_head(entry)
        && git::try_line(root, overrides, &["rev-parse", "--verify", "--quiet", "HEAD"]).is_none()
    {
        // No commit to restore it on.
        facts.unarchivable = Some("it has no commit yet".to_string());
    }

    // Tracked changes and untracked files, every untracked file listed.
    let status = git::read(
        root,
        overrides,
        &["status", "--porcelain=v2", "-z", "--untracked-files=all", "--ignore-submodules=none"],
    )?;
    let mut changed_paths = Vec::new();
    let mut fields = records(&status).peekable();
    while let Some(record) = fields.next() {
        let text = String::from_utf8_lossy(record);
        match text.as_bytes().first() {
            Some(b'1') => {
                changed_paths.push(nth_field(&text, 8));
                submodule_change(&text, 8, &mut facts);
            }
            // A rename or copy is followed by its original path.
            Some(b'2') => {
                changed_paths.push(nth_field(&text, 9));
                submodule_change(&text, 9, &mut facts);
                fields.next();
            }
            Some(b'u') => changed_paths.push(nth_field(&text, 10)),
            Some(b'?') => {
                let path = text.get(2..).unwrap_or_default().to_string();
                if path.ends_with('/') {
                    // `-uall` lists files; a folder is a nested repository,
                    // which `git add` would keep as a bare gitlink.
                    facts.unarchivable.get_or_insert(format!("nested repository {path}"));
                }
                facts.untracked.push(path);
            }
            _ => {}
        }
    }
    facts.changed = u32::try_from(changed_paths.len()).unwrap_or(u32::MAX);
    hidden_changes(root, overrides, &mut facts)?;

    // Ignored entries, a fully ignored folder as one entry.
    let ignored = git::read(
        root,
        overrides,
        &["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"],
    )?;
    let output_deadline = Instant::now() + DATA_WALK;
    for record in records(&ignored) {
        let path = String::from_utf8_lossy(record).into_owned();
        if !is_build_output_at(root, &path) {
            facts.ignored_data.push(path);
            continue;
        }
        let candidate = root.join(path.trim_end_matches('/'));
        match crate::repository_boundary::check(root, &candidate, output_deadline) {
            Ok(()) => facts.build_output.push(path),
            Err(why) => {
                // An unarchivable worktree can still be trimmed. Keep this
                // path out of the trim list as well as blocking reclamation.
                facts.unarchivable.get_or_insert(why);
            }
        }
    }

    remote_facts(entry, common_dir, overrides, bases, finished_memo, cache, &mut facts)?;

    facts.sparse = sparse(root, overrides, &git_dir);
    facts.submodules = match populated_submodules(root, overrides) {
        Ok(submodules) => submodules,
        Err(error) => {
            facts.unarchivable.get_or_insert(format!("its submodules cannot be read ({error})"));
            Vec::new()
        }
    };
    for submodule in &facts.submodules {
        if let Some(why) = submodule_only_here(&root.join(submodule)) {
            facts.unarchivable.get_or_insert(format!("submodule {submodule} {why}"));
        }
    }

    // What an archive would take into git.
    let deadline = Instant::now() + DATA_WALK;
    let (bytes, nested) =
        data_bytes(root, facts.untracked.iter().chain(&facts.ignored_data), deadline);
    facts.archived_bytes = bytes;
    if let Some(nested) = nested {
        facts.unarchivable.get_or_insert(format!("nested repository {nested}"));
    }
    if bytes > MAX_ARCHIVED_DATA {
        facts.unarchivable.get_or_insert(format!(
            "{} MiB of untracked and ignored data (archives take at most {} MiB)",
            bytes >> 20,
            MAX_ARCHIVED_DATA >> 20
        ));
    }

    facts.last_activity_ms =
        last_activity(root, &git_dir, changed_paths.iter().chain(&facts.untracked))
            .max(branch_activity(common_dir, entry.branch.as_deref()));
    facts.owner = owner(&git_dir);
    Ok(facts)
}

/// Commits only here, and whether the work is on a base already: the facts
/// that move with a fetch into the shared common folder. They are read on
/// every pass, memo or not, so the memo's signature need not name the
/// common folder's remote refs (which any lane's fetch touches).
fn remote_facts(
    entry: &ListEntry,
    common_dir: &Path,
    overrides: &[Override],
    bases: &[String],
    finished_memo: &FinishedMemo,
    cache: &RepoScanCache,
    facts: &mut Facts,
) -> Result<(), String> {
    let root = &entry.path;
    facts.has_remotes = cache.has_remotes(root, overrides)?;
    facts.unpushed = 0;
    facts.finished = Default::default();
    if let Some(head) = entry.head.as_deref().filter(|_| has_valid_head(entry)) {
        facts.unpushed = cache.unpushed_for_head(root, overrides, head)?;
        facts.finished = finished(
            root,
            head,
            &common_dir.join("objects"),
            overrides,
            bases,
            finished_memo,
            cache,
        );
    }
    Ok(())
}

pub use crate::repository_boundary::is_build_output_at;

/// Tracked files `git status` does not show: an `assume-unchanged` entry,
/// or a `skip-worktree` one whose file is on disk (outside a sparse
/// checkout's patterns, it is not). Their edits would go unarchived, so
/// such a worktree is kept.
fn hidden_changes(root: &Path, overrides: &[Override], facts: &mut Facts) -> Result<(), String> {
    let listing = git::read(root, overrides, &["ls-files", "-v", "-z"])?;
    for record in records(&listing) {
        let text = String::from_utf8_lossy(record);
        let Some((tag, path)) = text.split_once(' ') else { continue };
        let assumed = tag.chars().next().is_some_and(|c| c.is_ascii_lowercase());
        let skipped = tag == "S" && std::fs::symlink_metadata(root.join(path)).is_ok();
        if assumed || skipped {
            let flag = if assumed { "assume-unchanged" } else { "skip-worktree" };
            facts.unarchivable.get_or_insert(format!("{path} is marked {flag}"));
            return Ok(());
        }
    }
    Ok(())
}

/// What lives only in a populated submodule's own repository, which goes
/// with the worktree's git folder: commits no remote has, stashes, ignored
/// data. `None` when it holds nothing of its own; a submodule that cannot
/// be read holds something, as far as cleanup knows.
fn submodule_only_here(dir: &Path) -> Option<String> {
    let unreadable = |error: String| Some(format!("cannot be read ({error})"));
    match git::line(dir, &[], &["rev-list", "--count", "--all", "--not", "--remotes"]) {
        Ok(count) if count == "0" => {}
        Ok(_) => return Some("has commits no remote has".to_string()),
        Err(error) => return unreadable(error),
    }
    match git::line(dir, &[], &["stash", "list"]) {
        Ok(list) if list.is_empty() => {}
        Ok(_) => return Some("has stashes".to_string()),
        Err(error) => return unreadable(error),
    }
    let ignored = match git::read(
        dir,
        &[],
        &["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"],
    ) {
        Ok(ignored) => ignored,
        Err(error) => return unreadable(error),
    };
    let deadline = Instant::now() + DATA_WALK;
    records(&ignored)
        .map(|r| String::from_utf8_lossy(r).into_owned())
        .find(|path| {
            let candidate = dir.join(path.trim_end_matches('/'));
            !is_build_output_at(dir, path)
                || crate::repository_boundary::check(dir, &candidate, deadline).is_err()
        })
        .map(|path| format!("has ignored data {path}"))
}

/// The path of a `--porcelain=v2` record whose path is field `index`
/// (0-based, space-separated; the path itself may hold spaces).
fn nth_field(text: &str, index: usize) -> String {
    text.splitn(index + 1, ' ').nth(index).unwrap_or_default().to_string()
}

/// A changed submodule (`S` in the record's submodule field) is refused:
/// its own work would go with the worktree.
fn submodule_change(text: &str, path_field: usize, facts: &mut Facts) {
    let submodule = text.split(' ').nth(2).unwrap_or("N...");
    if submodule.starts_with('S') {
        let path = nth_field(text, path_field);
        facts.unarchivable.get_or_insert(format!("submodule {path} has changes"));
    }
}

fn operation(git_dir: &Path) -> Option<String> {
    [
        ("rebase-merge", "rebase"),
        ("rebase-apply", "rebase"),
        ("MERGE_HEAD", "merge"),
        ("CHERRY_PICK_HEAD", "cherry-pick"),
        ("REVERT_HEAD", "revert"),
        ("BISECT_LOG", "bisect"),
    ]
    .into_iter()
    .find(|(file, _)| git_dir.join(file).exists())
    .map(|(_, name)| name.to_string())
}

/// How HEAD's work is on a base: in it, or merged into it changing nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Finish {
    InBase,
    Squashed,
}

/// [`finished`]'s answer for a worktree's (HEAD, base) pair of commits.
/// Both are content-addressed, so in one worktree a pair's answer does not
/// change, and a pass asks again about every worktree while most HEADs and
/// bases have not moved since the last: on a machine with hundreds of
/// worktrees of a big repository, a `merge-tree` each kept git busy for
/// half an hour a pass. Keyed by the worktree too (its config may merge
/// differently), and never used in a repository with replacement refs or
/// grafts, which change history without changing ids.
static FINISHED: LazyLock<Arc<FinishedMemo>> = LazyLock::new(|| Arc::new(FinishedMemo::memory()));

static MERGE_TREE: LazyLock<Mutex<()>> = LazyLock::new(Mutex::default);
/// A branch larger than this is not worth attempting a memory-heavy merge.
pub const MAX_SQUASH_COMMITS: u64 = 128;
/// Linux memory ceiling (`RLIMIT_DATA`) for one merge-tree child. Other
/// platforms retain the deadline and serialization without an unsupported
/// OS limit.
pub const MERGE_TREE_MEMORY: u64 = 768 << 20;

/// Nonblocking host-wide lock shared by daemon and standalone scans. Busy or
/// unreadable means unknown, never a remembered negative answer. The lock is
/// independent of the pass lock, which daemon callers already hold.
/// Its drop unlocks before it closes, so a child the daemon forked meanwhile keeps no lock.
fn merge_tree_claim(dir: Option<&Path>) -> Option<cmux_file_lock::FileLock> {
    let dir = dir.map(Path::to_path_buf).or_else(crate::Store::default_dir)?;
    std::fs::create_dir_all(&dir).ok()?;
    let mut options = std::fs::OpenOptions::new();
    options.create(true).truncate(false).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(dir.join(".merge-tree.lock")).ok()?;
    cmux_file_lock::FileLock::try_take(file, cmux_file_lock::Kind::Exclusive).ok()
}

/// Whether history in this repository can differ from what its ids say:
/// replacement refs or a grafts file. Unreadable counts as yes.
fn rewritten_history(root: &Path, objects: &Path, overrides: &[Override]) -> bool {
    let grafts = objects.parent().map(|common| common.join("info/grafts"));
    // Only a grafts file known to be absent lets the memo in.
    let grafted = grafts.is_none_or(|path| match std::fs::symlink_metadata(path) {
        Err(error) => error.kind() != std::io::ErrorKind::NotFound,
        Ok(_) => true,
    });
    grafted
        || git::read(root, overrides, &["for-each-ref", "--count=1", "refs/replace/"])
            .map_or(true, |out| !out.is_empty())
}

/// Evidence that HEAD's work is on a base branch: HEAD is in it, or merging
/// HEAD into it changes nothing (a squash merge). `objects` is the
/// repository's object folder: the merge's trees go to a scratch folder,
/// never into it.
fn finished(
    root: &Path,
    head: &str,
    objects: &Path,
    overrides: &[Override],
    configured: &[String],
    memo_store: &FinishedMemo,
    cache: &RepoScanCache,
) -> Option<String> {
    let repository = Repository::open(root).ok()?;
    let mut bases: Vec<String> = Vec::new();
    if let Some((reference, _)) = repository.recorded_base() {
        bases.push(reference);
    }
    if let Some((reference, _)) = repository.default_branch() {
        bases.push(reference);
    }
    for base in configured {
        let reference =
            if base.starts_with("refs/") { base.clone() } else { format!("refs/remotes/{base}") };
        bases.push(reference);
    }
    let memo = !cache.rewritten_history(root, objects, overrides);
    let mut seen = HashSet::new();
    for base in bases.into_iter().filter(|b| seen.insert(b.clone())) {
        let Some(base_commit) = cache.base_commit(root, overrides, &base) else {
            continue;
        };
        let answer = match memo.then(|| memo_store.remembered(root, head, &base_commit)).flatten() {
            Some(answer) => answer,
            None => {
                let Some(answer) = finish(
                    root,
                    head,
                    &base_commit,
                    objects,
                    overrides,
                    memo_store.lock_dir().as_deref(),
                ) else {
                    // Unreadable: asked again next time.
                    continue;
                };
                if memo {
                    memo_store.remember(root, head, &base_commit, answer);
                }
                answer
            }
        };
        let short = base.trim_start_matches("refs/remotes/").trim_start_matches("refs/heads/");
        match answer {
            Some(Finish::InBase) => return Some(format!("HEAD is in {short}")),
            Some(Finish::Squashed) => {
                return Some(format!("HEAD's changes are already in {short}"));
            }
            None => {}
        }
    }
    None
}

/// Whether `head`'s work is on `base` (both commit ids); `None` when the
/// trees could not be read.
fn finish(
    root: &Path,
    head: &str,
    base: &str,
    objects: &Path,
    overrides: &[Override],
    lock_dir: Option<&Path>,
) -> Option<Option<Finish>> {
    if git::read(root, overrides, &["merge-base", "--is-ancestor", head, base]).is_ok() {
        return Some(Some(Finish::InBase));
    }
    let base_tree = git::try_line(
        root,
        overrides,
        &["rev-parse", "--verify", "--quiet", &format!("{base}^{{tree}}")],
    )?;
    // A conflict (`Ok(None)`) is never the base's tree. A run that could
    // not finish, or failed saying why, is no answer: not remembered.
    let maximum = format!("--max-count={}", MAX_SQUASH_COMMITS + 1);
    let commits = git::try_line(
        root,
        overrides,
        &["rev-list", "--count", &maximum, &format!("{base}..{head}")],
    )?;
    if !within_squash_limit(&commits) {
        return None;
    }
    let _merge_guard = MERGE_TREE.try_lock().ok()?;
    let _host_guard = merge_tree_claim(lock_dir)?;
    let merged = git::read_scratch_objects(
        root,
        overrides,
        objects,
        &["merge-tree", "--write-tree", "--no-messages", base, head],
        MERGE_TREE_MEMORY,
    )
    .ok()?;
    let merged = merged
        .map(|out| String::from_utf8_lossy(&out).lines().next().unwrap_or_default().to_string());
    Some((merged.as_deref() == Some(base_tree.as_str())).then_some(Finish::Squashed))
}

fn within_squash_limit(count: &str) -> bool {
    count.parse::<u64>().is_ok_and(|count| count <= MAX_SQUASH_COMMITS)
}

fn sparse(root: &Path, overrides: &[Override], git_dir: &Path) -> Option<Sparse> {
    let enabled = git::try_line(root, overrides, &["config", "--type=bool", "core.sparseCheckout"]);
    if enabled.as_deref() != Some("true") {
        return None;
    }
    let cone =
        git::try_line(root, overrides, &["config", "--type=bool", "core.sparseCheckoutCone"])
            .is_none_or(|value| value == "true");
    let text = std::fs::read_to_string(git_dir.join("info/sparse-checkout")).ok()?;
    let patterns = text.lines().map(str::to_string).filter(|line| !line.is_empty()).collect();
    Some(Sparse { cone, patterns })
}

fn populated_submodules(root: &Path, overrides: &[Override]) -> Result<Vec<String>, String> {
    if !root.join(".gitmodules").exists() {
        return Ok(Vec::new());
    }
    // Gitlinks in the index whose folder is a checkout.
    let out = git::read(root, overrides, &["ls-files", "-z", "--stage"])?;
    Ok(records(&out)
        .filter_map(|record| {
            let text = String::from_utf8_lossy(record);
            let (meta, path) = text.split_once('\t')?;
            meta.starts_with("160000").then(|| path.to_string())
        })
        .filter(|path| root.join(path).join(".git").exists())
        .collect())
}

/// The bytes of `entries` (relative files or folders under `root`), and
/// the first nested repository among them.
fn data_bytes<'a>(
    root: &Path,
    entries: impl Iterator<Item = &'a String>,
    deadline: Instant,
) -> (u64, Option<String>) {
    let mut total = 0u64;
    let mut nested = None;
    let mut visited = 0u64;
    let mut dir_stack: Vec<PathBuf> = Vec::new();
    for entry in entries {
        if (visited & 255) == 0 && Instant::now() >= deadline {
            // Unknown is too much: refuse rather than archive blind.
            return (u64::MAX, nested);
        }
        visited += 1;
        let path = root.join(entry.trim_end_matches('/'));
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        if meta.is_dir() {
            dir_stack.push(path);
        } else {
            total = total.saturating_add(meta.len());
        }
    }
    while let Some(dir) = dir_stack.pop() {
        if Instant::now() >= deadline {
            return (u64::MAX, nested);
        }
        let Ok(children) = std::fs::read_dir(&dir) else { continue };
        for child in children.flatten() {
            if (visited & 255) == 0 && Instant::now() >= deadline {
                return (u64::MAX, nested);
            }
            visited += 1;
            if nested.is_none() && child.file_name() == ".git" && dir.join(".git").exists() {
                nested = dir.strip_prefix(root).ok().map(|p| p.display().to_string());
            }
            let Ok(ft) = child.file_type() else { continue };
            if ft.is_dir() {
                dir_stack.push(child.path());
            } else if let Ok(meta) = child.metadata() {
                total = total.saturating_add(meta.len());
            }
        }
    }
    (total, nested)
}

/// The newest of HEAD's last reflog entry, the index, the top folder,
/// anything in the private git folder and the changed files (`git gc`
/// rewrites `logs/HEAD`, so its entry's own time counts, not the file's).
fn last_activity<'a>(
    root: &Path,
    git_dir: &Path,
    changed: impl Iterator<Item = &'a String>,
) -> u64 {
    let mut newest = reflog_time(&git_dir.join("logs/HEAD")).unwrap_or(0);
    newest = newest.max(mtime_ms(&git_dir.join("index"))).max(mtime_ms(root));
    newest = newest.max(newest_file_under(git_dir));
    let mut seen = BTreeSet::new();
    for path in changed.take(MAX_STATS) {
        let path = root.join(path);
        newest = newest.max(mtime_ms(&path));
        if let Some(parent) = path.parent()
            && seen.insert(parent.to_path_buf())
        {
            newest = newest.max(mtime_ms(parent));
        }
    }
    newest
}

/// The most entries of a private git folder whose times are read.
const MAX_GIT_DIR_ENTRIES: usize = 2000;

/// The newest file anywhere in a worktree's private git folder (`HEAD`,
/// `index`, `ORIG_HEAD`, its own refs, the owner record). Files only:
/// folder times move with lock files any git run makes and removes, gc's
/// included. `logs/` is left out for the same reason (gc rewrites reflogs);
/// `logs/HEAD`'s last entry counts by its own time.
fn newest_file_under(git_dir: &Path) -> u64 {
    let mut newest = 0;
    let logs_dir = git_dir.join("logs");
    let mut stack = vec![git_dir.to_path_buf()];
    let mut read = 0;
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            read += 1;
            if read > MAX_GIT_DIR_ENTRIES {
                return newest;
            }
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                let path = entry.path();
                if path != logs_dir {
                    stack.push(path);
                }
            } else if kind.is_file()
                && let Ok(meta) = entry.metadata()
            {
                let ms = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .and_then(|d| u64::try_from(d.as_millis()).ok())
                    .unwrap_or(0);
                newest = newest.max(ms);
            }
        }
    }
    newest
}

/// The newest change to `branch`'s refs in the common folder: the local
/// branch and its remote-tracking refs of the same name, each by its loose
/// file's time and its reflog's last entry. A push from the worktree, or a
/// commit in it, moves them even when nothing in the worktree's folder
/// changes (a bare mirror keeps no reflogs by default). A packed ref has no
/// time of its own and counts for nothing.
fn branch_activity(common_dir: &Path, branch: Option<&str>) -> u64 {
    let Some(branch) = branch.filter(|b| !b.is_empty() && !b.split('/').any(|p| p == "..")) else {
        return 0;
    };
    let mut refs = vec![format!("refs/heads/{branch}")];
    if let Ok(remotes) = std::fs::read_dir(common_dir.join("refs/remotes")) {
        for remote in remotes.flatten() {
            let name = remote.file_name();
            refs.push(format!("refs/remotes/{}/{branch}", name.to_string_lossy()));
        }
    }
    refs.iter()
        .map(|name| {
            let loose = mtime_ms(&common_dir.join(name));
            let logged = reflog_time(&common_dir.join("logs").join(name)).unwrap_or(0);
            loose.max(logged)
        })
        .max()
        .unwrap_or(0)
}

/// The time, in milliseconds, of the last entry of a reflog.
pub(crate) fn reflog_time(path: &Path) -> Option<u64> {
    use std::io::{Read, Seek, SeekFrom};

    const TAIL_BYTES: u64 = 4096;
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let tail_only = len > TAIL_BYTES;
    if tail_only {
        file.seek(SeekFrom::Start(len - TAIL_BYTES)).ok()?;
    }
    let mut buf = Vec::with_capacity(len.min(TAIL_BYTES) as usize);
    file.read_to_end(&mut buf).ok()?;
    let slice = if tail_only {
        // Drop any partial leading line from the tail window; if no newline
        // precedes the last non-empty line, fall back to a full read.
        let trimmed_end = buf.iter().rposition(|&b| !b.is_ascii_whitespace()).map_or(0, |i| i + 1);
        match buf[..trimmed_end].iter().rposition(|&b| b == b'\n') {
            Some(nl) => &buf[nl + 1..trimmed_end],
            None => {
                drop(file);
                let text = std::fs::read_to_string(path).ok()?;
                return parse_reflog_line(text.lines().rev().find(|line| !line.trim().is_empty())?);
            }
        }
    } else {
        &buf[..]
    };
    let text = std::str::from_utf8(slice).ok()?;
    let line = text.lines().rev().find(|line| !line.trim().is_empty())?;
    parse_reflog_line(line)
}

fn parse_reflog_line(line: &str) -> Option<u64> {
    let (identity, _) = line.split_once('\t').unwrap_or((line, ""));
    let mut parts = identity.rsplitn(3, ' ');
    let _zone = parts.next()?;
    let seconds: u64 = parts.next()?.parse().ok()?;
    Some(seconds.saturating_mul(1000))
}

pub(crate) fn mtime_ms(path: &Path) -> u64 {
    std::fs::symlink_metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

/// Milliseconds since the epoch now.
pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

#[cfg(test)]
#[path = "inventory_care_tests.rs"]
mod care_tests;
