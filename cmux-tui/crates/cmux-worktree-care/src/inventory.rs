//! Every linked worktree of the repositories under some folders, and what
//! is in it. Read only: git reads run confined (`cmux-git`) and never take
//! an optional lock, so a scan never rewrites an index and never makes a
//! worktree look used.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cmux_git::run::Override;
use serde::Serialize;

pub use crate::finished_memo::FinishedMemo;
use crate::git::{self, is_object_id};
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
pub(crate) const MAX_STATS: usize = 4000;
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
        let mut buf = [0u8; 4096];
        let n = crate::inventory_fs::read_small_file_stack(&admin.join(name), &mut buf)?;
        let text = std::str::from_utf8(buf.get(..n)?).ok()?;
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
        let loose_commit = (!branch.is_empty() && !branch.split('/').any(|p| p == ".."))
            .then(|| {
                let mut buf = [0u8; 128];
                let n = crate::inventory_fs::read_small_file_stack(
                    &common_dir.join("refs/heads").join(branch),
                    &mut buf,
                )?;
                let text = std::str::from_utf8(buf.get(..n)?).ok()?.trim();
                is_object_id(text).then(|| text.to_string())
            })
            .flatten();
        let commit = match loose_commit {
            Some(c) => c,
            None => git::try_line(path, overrides, &["rev-parse", "--verify", "--quiet", "HEAD"])?,
        };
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
pub(crate) struct RepoScanCache {
    has_remotes: Mutex<Option<Result<bool, String>>>,
    rewritten_history: Mutex<Option<bool>>,
    base_commits: Mutex<HashMap<String, Option<String>>>,
    unpushed_by_head: Mutex<HashMap<String, Result<u32, String>>>,
}

impl RepoScanCache {
    pub(crate) fn has_remotes(&self, root: &Path, overrides: &[Override]) -> Result<bool, String> {
        if let Some(cached) = self.has_remotes.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            return cached;
        }
        let res = git::read(root, overrides, &["for-each-ref", "--count=1", "refs/remotes/"])
            .map(|out| !out.is_empty());
        *self.has_remotes.lock().unwrap_or_else(|e| e.into_inner()) = Some(res.clone());
        res
    }

    pub(crate) fn rewritten_history(
        &self,
        root: &Path,
        objects: &Path,
        overrides: &[Override],
    ) -> bool {
        if let Some(cached) = *self.rewritten_history.lock().unwrap_or_else(|e| e.into_inner()) {
            return cached;
        }
        let val = rewritten_history(root, objects, overrides);
        *self.rewritten_history.lock().unwrap_or_else(|e| e.into_inner()) = Some(val);
        val
    }

    pub(crate) fn base_commit(
        &self,
        root: &Path,
        overrides: &[Override],
        base: &str,
    ) -> Option<String> {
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

    pub(crate) fn unpushed_for_head(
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

/// Why a locked worktree has no facts: none are read for it.
pub const LOCKED_UNREAD: &str = "locked: its facts are not read";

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
    } else if entry.locked {
        // A locked worktree is kept before its facts are looked at
        // (`policy::decide`, `archive`), so reading them is a dozen git
        // runs, a full-tree `git status` among them, for nothing.
        Err(LOCKED_UNREAD.to_string())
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
    let mut times = Vec::with_capacity(8);
    times.push(change_time_ns(&entry.path));
    times.push(change_time_ns(&entry.path.join(".git")));
    #[cfg(target_os = "linux")]
    {
        if let Some(raw_dir) = crate::disk::open_dir_linux(git_dir) {
            // SAFETY: `raw_dir.0` is a valid open `DIR*`.
            let dirfd = unsafe { libc::dirfd(raw_dir.0) };
            times.push(change_time_ns_fstat(dirfd));
            times.push(change_time_ns_at(dirfd, c"HEAD"));
            times.push(change_time_ns_at(dirfd, c"index"));
            times.push(change_time_ns_at(dirfd, c"logs/HEAD"));
        } else {
            times.push(change_time_ns(git_dir));
            times.push(change_time_ns(&git_dir.join("HEAD")));
            times.push(change_time_ns(&git_dir.join("index")));
            times.push(change_time_ns(&git_dir.join("logs/HEAD")));
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        times.push(change_time_ns(git_dir));
        times.push(change_time_ns(&git_dir.join("HEAD")));
        times.push(change_time_ns(&git_dir.join("index")));
        times.push(change_time_ns(&git_dir.join("logs/HEAD")));
    }
    if let Some(branch) = entry.branch.as_deref().filter(|b| !b.split('/').any(|p| p == "..")) {
        times.push(change_time_ns(&common_dir.join("refs/heads").join(branch)));
        times.push(change_time_ns(&common_dir.join("logs/refs/heads").join(branch)));
    }
    crate::walk_memo::Signature { head: entry.head.clone(), branch: entry.branch.clone(), times }
}

#[cfg(unix)]
#[inline]
fn timespec_ns(s: i64, n: i64) -> u64 {
    u64::try_from(s)
        .unwrap_or(0)
        .saturating_mul(1_000_000_000)
        .saturating_add(u64::try_from(n).unwrap_or(0))
}

#[cfg(target_os = "linux")]
fn change_time_ns_fstat(fd: libc::c_int) -> u64 {
    if fd < 0 {
        return 0;
    }
    let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: `fd` is an open file descriptor and `st` is written on 0 return.
    if unsafe { libc::fstat(fd, st.as_mut_ptr()) } != 0 {
        return 0;
    }
    // SAFETY: `fstat` returned 0.
    let st = unsafe { st.assume_init() };
    timespec_ns(st.st_mtime, st.st_mtime_nsec).max(timespec_ns(st.st_ctime, st.st_ctime_nsec))
}

#[cfg(target_os = "linux")]
fn change_time_ns_at(dirfd: libc::c_int, rel: &std::ffi::CStr) -> u64 {
    if dirfd < 0 {
        return 0;
    }
    let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: `dirfd` is open and `rel` is a valid NUL-terminated CStr.
    if unsafe { libc::fstatat(dirfd, rel.as_ptr(), st.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) }
        != 0
    {
        return 0;
    }
    // SAFETY: `fstatat` returned 0.
    let st = unsafe { st.assume_init() };
    timespec_ns(st.st_mtime, st.st_mtime_nsec).max(timespec_ns(st.st_ctime, st.st_ctime_nsec))
}

/// A path's last change (the later of its modification and status change),
/// in nanoseconds; 0 when it is not there.
fn change_time_ns(path: &Path) -> u64 {
    let Ok(meta) = std::fs::symlink_metadata(path) else { return 0 };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        timespec_ns(meta.mtime(), meta.mtime_nsec())
            .max(timespec_ns(meta.ctime(), meta.ctime_nsec()))
    }
    #[cfg(not(unix))]
    {
        meta.modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map_or(0, |d| u64::try_from(d.as_nanos()).unwrap_or(u64::MAX))
    }
}

pub(crate) fn same_path(a: &Path, b: &Path) -> bool {
    a == b
        || match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
            (Ok(a), Ok(b)) => a == b,
            _ => false,
        }
}

pub(crate) use crate::inventory_facts::{
    FINISHED, Finish, ListEntry, facts, parse_worktree_list, remote_facts, rewritten_history,
};
pub use crate::inventory_facts::{MAX_SQUASH_COMMITS, MERGE_TREE_MEMORY, now_ms};
pub use crate::inventory_fs::repositories;
pub(crate) use crate::inventory_fs::{common_dir, linked_git_dir};
#[cfg(test)]
pub(crate) use crate::inventory_fs::{common_dir_from_files, reflog_time};
pub use crate::repository_boundary::is_build_output_at;

#[cfg(test)]
#[allow(unused_imports)]
use crate::inventory_facts::{finish, finished, merge_tree_claim, mtime_ms, within_squash_limit};

#[cfg(test)]
#[path = "inventory_care_tests.rs"]
mod care_tests;
