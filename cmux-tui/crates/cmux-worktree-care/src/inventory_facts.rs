//! Worktree fact probing, finish detection, and activity timestamp helpers
//! split from [`crate::inventory`].

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use cmux_git::Repository;
use cmux_git::run::Override;
use serde::{Deserialize, Serialize};

use crate::finished_memo::FinishedMemo;
use crate::git::{self, is_object_id, records};
use crate::inventory::{
    DATA_WALK, Facts, MAX_ARCHIVED_DATA, MAX_STATS, RepoScanCache, Sparse, is_build_output_at,
};
use crate::inventory_fs::{
    data_bytes, deadline_after, linked_git_dir, newest_file_under, reflog_time,
};
use crate::owner::owner;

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
        if record.is_empty() {
            entries.extend(current.take());
            continue;
        }
        if record == b"worktree" || record.starts_with(b"worktree ") {
            entries.extend(current.take());
            let rest = record.strip_prefix(b"worktree ").unwrap_or_default();
            let path = PathBuf::from(String::from_utf8_lossy(rest).into_owned());
            current = Some(ListEntry { path, ..ListEntry::default() });
            continue;
        }
        let Some(entry) = current.as_mut() else { continue };
        if let Some(rest) = record.strip_prefix(b"HEAD ") {
            if let Ok(value) = std::str::from_utf8(rest)
                && is_object_id(value)
            {
                entry.head = Some(value.to_owned());
            }
        } else if let Some(rest) = record.strip_prefix(b"branch refs/heads/") {
            entry.branch = Some(String::from_utf8_lossy(rest).into_owned());
        } else if record == b"branch" || record.starts_with(b"branch ") {
            entry.branch = None;
        } else if record == b"bare" || record.starts_with(b"bare ") {
            entry.bare = true;
        } else if record == b"locked" || record.starts_with(b"locked ") {
            entry.locked = true;
        } else if record == b"prunable" || record.starts_with(b"prunable ") {
            entry.prunable = true;
        }
    }
    entries.extend(current);
    entries
}

fn has_valid_head(entry: &ListEntry) -> bool {
    entry.head.as_deref().is_some_and(|h| !h.bytes().all(|b| b == b'0'))
}

pub(crate) fn facts(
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
    let output_deadline = deadline_after(DATA_WALK);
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
    let deadline = deadline_after(DATA_WALK);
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
pub(crate) fn remote_facts(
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

/// Tracked files `git status` does not show: an `assume-unchanged` entry,
/// or a `skip-worktree` one whose file is on disk (outside a sparse
/// checkout's patterns, it is not). Their edits would go unarchived, so
/// such a worktree is kept.
pub(crate) fn find_hidden_change(root: &Path, listing: &[u8]) -> Option<String> {
    for record in records(listing) {
        // Fast byte check: normal `H ` entries (99.9%+ of a repository) skip UTF-8 validation and
        // splitting completely. Only lowercase tags (assume-unchanged) or `S ` (skip-worktree) match.
        let Some(&first) = record.first() else { continue };
        let assumed = first.is_ascii_lowercase();
        let maybe_skipped = first == b'S' && record.get(1) == Some(&b' ');
        if !assumed && !maybe_skipped {
            continue;
        }
        let Some(space) = record.iter().position(|&b| b == b' ') else { continue };
        let path_bytes = record.get(space + 1..).unwrap_or_default();
        let path = String::from_utf8_lossy(path_bytes);
        if assumed {
            return Some(format!("{path} is marked assume-unchanged"));
        }
        if space == 1 && std::fs::symlink_metadata(root.join(path.as_ref())).is_ok() {
            return Some(format!("{path} is marked skip-worktree"));
        }
    }
    None
}

fn hidden_changes(root: &Path, overrides: &[Override], facts: &mut Facts) -> Result<(), String> {
    let listing = git::read(root, overrides, &["ls-files", "-v", "-z"])?;
    if let Some(reason) = find_hidden_change(root, &listing) {
        facts.unarchivable.get_or_insert(reason);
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
    let deadline = deadline_after(DATA_WALK);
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
    text.splitn(index.saturating_add(1), ' ').nth(index).unwrap_or_default().to_string()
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
    #[cfg(target_os = "linux")]
    {
        if let Some(raw_dir) = crate::disk::open_dir_linux(git_dir) {
            // SAFETY: `raw_dir.0` is a valid open `DIR*`.
            let dirfd = unsafe { libc::dirfd(raw_dir.0) };
            if dirfd >= 0 {
                let markers: &[(&std::ffi::CStr, &str)] = &[
                    (c"rebase-merge", "rebase"),
                    (c"rebase-apply", "rebase"),
                    (c"MERGE_HEAD", "merge"),
                    (c"CHERRY_PICK_HEAD", "cherry-pick"),
                    (c"REVERT_HEAD", "revert"),
                    (c"BISECT_LOG", "bisect"),
                ];
                for &(file, name) in markers {
                    let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
                    // SAFETY: `dirfd` is open and `file` is a valid CStr; flags=0 matches `.exists()`.
                    if unsafe { libc::fstatat(dirfd, file.as_ptr(), st.as_mut_ptr(), 0) } == 0 {
                        return Some(name.to_string());
                    }
                }
                return None;
            }
        }
    }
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
pub(crate) static FINISHED: LazyLock<Arc<FinishedMemo>> =
    LazyLock::new(|| Arc::new(FinishedMemo::memory()));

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
pub(crate) fn merge_tree_claim(dir: Option<&Path>) -> Option<cmux_file_lock::FileLock> {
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
pub(crate) fn rewritten_history(root: &Path, objects: &Path, overrides: &[Override]) -> bool {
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
pub(crate) fn finished(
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
pub(crate) fn finish(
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

pub(crate) fn within_squash_limit(count: &str) -> bool {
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

pub(crate) fn parse_gitlink_paths(out: &[u8]) -> Vec<String> {
    records(out)
        .filter_map(|record| {
            // Fast byte filter: skip all non-gitlink stage entries (100644/100755/120000) without
            // UTF-8 validation or tab scanning.
            if !record.starts_with(b"160000") {
                return None;
            }
            let tab = record.iter().position(|&b| b == b'\t')?;
            let path = record.get(tab + 1..)?;
            Some(String::from_utf8_lossy(path).into_owned())
        })
        .collect()
}

fn populated_submodules(root: &Path, overrides: &[Override]) -> Result<Vec<String>, String> {
    if !root.join(".gitmodules").exists() {
        return Ok(Vec::new());
    }
    // Gitlinks in the index whose folder is a checkout.
    let out = git::read(root, overrides, &["ls-files", "-z", "--stage"])?;
    let mut paths = parse_gitlink_paths(&out);
    paths.retain(|path| root.join(path).join(".git").exists());
    Ok(paths)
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
    let mut seen: HashSet<PathBuf> = HashSet::new();
    for rel in changed.take(MAX_STATS) {
        let path = root.join(rel);
        newest = newest.max(mtime_ms(&path));
        if let Some(parent) = path.parent()
            && !seen.contains(parent)
        {
            newest = newest.max(mtime_ms(parent));
            seen.insert(parent.to_path_buf());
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
    let logs_dir = common_dir.join("logs");
    let head_loose = mtime_ms(&common_dir.join("refs/heads").join(branch));
    let head_log = reflog_time(&logs_dir.join("refs/heads").join(branch)).unwrap_or(0);
    let mut newest = head_loose.max(head_log);
    let remotes_dir = common_dir.join("refs/remotes");
    let logs_remotes_dir = logs_dir.join("refs/remotes");
    if let Ok(remotes) = std::fs::read_dir(&remotes_dir) {
        for remote in remotes.flatten() {
            let name = remote.file_name();
            let loose = mtime_ms(&remotes_dir.join(&name).join(branch));
            let logged = reflog_time(&logs_remotes_dir.join(&name).join(branch)).unwrap_or(0);
            newest = newest.max(loose).max(logged);
        }
    }
    newest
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
