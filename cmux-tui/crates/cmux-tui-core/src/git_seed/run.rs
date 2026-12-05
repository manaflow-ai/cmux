//! The steps of one seed: clone or fetch, make sure of the base, apply the
//! bundle, check out HEAD, stage INDEX, restore WORK and the stash, then
//! submodules and LFS. Every network step tries the machine's GitHub paths
//! in order; a later step keeps the path that worked.
//!
//! A head-first seed ([`HeadFirst`], a fresh clone only) checks WORK out through
//! non-cone sparse patterns first ([`head_patterns`]): the root's files, the harness
//! folders and each folder on the chat's subpath. Its index is WORK, so those files carry
//! the person's uncommitted edits and untracked files. It marks the head on the sync
//! barrier ([`cmux_git::harness_head::head_allowed`]), then fills under the same barrier:
//! the patterns go to `/*` while the index is still WORK, so every new path is WORK's,
//! and only then does the index become INDEX. Until the fill's record is written, a file
//! in the git dir ([`FILLING`]) says the tree is not whole: a delta seed or an export of
//! it is refused (`seed.filling`), since a sparse tree read back would drop the person's
//! files on the Mac.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use cmux_git::sync_barrier::Sync as Barrier;

use super::git::{Credential, Failure, Git};
use super::job::{Failed, Job, Phase};
use super::params::{HeadFirst, StartParams};
use super::snapshot::Snapshot;
use super::{SeedRefusal, place, worktree};
use crate::fs_ops::Roots;

/// The refspec of the Mac's bundle. It lands beside the folder's seed record
/// (`refs/cmux-seed/*`), which moves only once the checkout succeeded, so a
/// failed delta can be retried with the same `since`.
const SEED_REFSPEC: &str = "+refs/cmux-seed/*:refs/cmux-seed-incoming/*";

/// In the git dir from a head-first seed's head until its fill's record is written.
const FILLING: &str = "cmux-seed-filling";

/// How long a step that takes the index lock waits for a reader to let go of it: once the
/// head is marked, a started harness may run `git status`, which holds the lock a moment.
const INDEX_LOCK_WAIT: Duration =
    if cfg!(test) { Duration::from_secs(1) } else { Duration::from_secs(10) };

/// Whether `folder`'s last head-first seed never finished its fill.
pub(super) fn fill_unfinished(folder: &Path) -> bool {
    std::fs::symlink_metadata(folder.join(".git").join(FILLING)).is_ok()
}

/// Writes how full the checkout is, 0..=100, into the [`FILLING`] marker as `{"fill":N}`
/// (RFD 0139 readiness: acpmux reads it and tells a client that asked, `_acpmux/fill`). Only
/// the marker's presence means "not whole"; its text is a hint, written whole by a rename, and
/// nothing fails on it. Never writes once the marker is gone (the fill ended).
pub(super) fn write_fill(folder: &Path, fill: u8) {
    let git_dir = folder.join(".git");
    let marker = git_dir.join(FILLING);
    if std::fs::symlink_metadata(&marker).is_err() {
        return;
    }
    let staged = git_dir.join(format!("{FILLING}.next"));
    let text = format!("{{\"fill\":{}}}\n", fill.min(100));
    if std::fs::write(&staged, text).is_ok() && std::fs::rename(&staged, &marker).is_err() {
        let _ = std::fs::remove_file(&staged);
    }
}

/// The fill after `done` of `total` download chunks: the head and hot files are in place
/// before the first chunk, so the figure starts at 10 and reaches 99 with the last chunk; 100
/// is the marker's removal, once the whole tree is checked out.
pub(super) fn fill_after(done: usize, total: usize) -> u8 {
    if total == 0 {
        return 99;
    }
    let share = done.min(total) * 89 / total;
    10 + u8::try_from(share).unwrap_or(89)
}

/// The head's non-cone patterns: the root's files, then each subpath folder's own files
/// (each re-includes what its parent's `!.../*/` left out), then every head folder's harness
/// folders whole. A folder is judged by the last pattern that matches the folder itself, and
/// `/.claude/` matches only `.claude`: with a subpath inside it (`.claude/skills/task`),
/// `!/.claude/*/` would leave `.claude/rules/` out. So each harness folder also gets
/// `/.claude/**`, which matches every folder below it, after every exclusion.
pub(super) fn head_patterns(head: &HeadFirst) -> String {
    let mut patterns = String::from("/*\n!/*/\n");
    let mut folders = vec![String::new()];
    let mut at = String::new();
    for part in &head.subpath {
        at.push('/');
        at.push_str(part);
        patterns.push_str(&format!("{at}/\n!{at}/*/\n"));
        folders.push(at.clone());
    }
    for folder in &folders {
        for dir in cmux_git::harness_head::HEAD_DIRS {
            patterns.push_str(&format!("{folder}/{dir}/\n{folder}/{dir}/**\n"));
        }
    }
    patterns
}

/// How many of HEAD's last commits name the hot files ([`Seed::hot_files`]).
const HOT_COMMITS: usize = 50;
/// Most hot files a seed checks out before the rest downloads.
const HOT_MAX: usize = 4000;

/// The ledger lines of a marked head ([`head_patterns`]): the root's own files, each
/// subpath folder's own files, and every head folder's harness folders whole.
pub(super) fn head_ledger(head: &HeadFirst) -> Vec<String> {
    let mut lines = vec![String::from("/")];
    let mut folders = vec![String::new()];
    let mut at = String::new();
    for part in &head.subpath {
        at.push_str(part);
        at.push('/');
        lines.push(at.clone());
        folders.push(at.clone());
    }
    for folder in &folders {
        for dir in cmux_git::harness_head::HEAD_DIRS {
            lines.push(format!("{folder}{dir}/**"));
        }
    }
    lines
}

/// What a filling checkout holds past its head, as ledger lines: a file (`a/b.rs`), a
/// folder's own files (`a/`) or a folder whole (`a/**`).
#[derive(Default)]
pub(super) struct Widened {
    pub(super) lines: std::collections::BTreeSet<String>,
}

impl Widened {
    /// The sparse patterns of the head and every line. A folder's own files take an
    /// exclusion of its subfolders (`!/a/*/`), which would take out a file or folder below
    /// it that an earlier line brought in, and a later pattern wins: so every such pair
    /// comes first, parents before children (the set's order), and the lines that only
    /// include (files, whole folders) come last, where nothing excludes them again.
    pub(super) fn patterns(&self, head: &HeadFirst) -> String {
        let mut patterns = head_patterns(head);
        for line in &self.lines {
            if line != "/" && line.ends_with('/') {
                patterns.push_str(&format!("/{line}\n!/{line}*/\n"));
            }
        }
        for line in &self.lines {
            match line.strip_suffix("/**") {
                Some(folder) => patterns.push_str(&format!("/{folder}/\n/{folder}/**\n")),
                None if !line.ends_with('/') => patterns.push_str(&format!("/{line}\n")),
                None => {}
            }
        }
        patterns
    }
}

/// The paths of `in_work` (`ls-tree -z --name-only`) an agent reads first by habit
/// ([`cmux_git::harness_head::habit_file`]), shallowest first (a monorepo's top manifests
/// before its leaves'), `\0`-separated like the listing it came from.
pub(super) fn habit_listing(in_work: &[u8]) -> Vec<u8> {
    let mut habit: Vec<&[u8]> = in_work
        .split(|byte| *byte == 0)
        .filter(|path| std::str::from_utf8(path).is_ok_and(cmux_git::harness_head::habit_file))
        .collect();
    habit.sort_by_key(|path| path.iter().filter(|byte| **byte == b'/').count());
    habit.join(&0u8)
}

/// Whether a non-cone sparse pattern names `path` as it is: no glob, escape or comment
/// character, no leading `!` and no surrounding space.
pub(super) fn literal_path(path: &str) -> bool {
    !path.is_empty()
        && path.trim() == path
        && !path.starts_with('!')
        && !path.starts_with('#')
        && !path.contains(['*', '?', '[', ']', '\\', '\n', '\r'])
        && !path.split('/').any(|part| part.is_empty() || part == "." || part == "..")
}

/// How many blobs one background fetch asks for: each is its own pack, so a kill loses
/// one chunk's download at most.
const DOWNLOAD_CHUNK: usize = 1000;

/// Downloads every blob of `work`'s tree the clone does not have yet, in chunks of
/// [`DOWNLOAD_CHUNK`], into the object store only (no checkout, no index lock), so a
/// chat's tools and the wants' checkouts run beside it. Which blobs are missing comes from
/// one tree walk with no fetch (`rev-list --missing=print`, about 0.5 s on cmux's 60k
/// files), so a seed started again after a kill downloads only what the last one did
/// not. `git backfill` would do it too, but it walks the whole history's trees first:
/// minutes of CPU on cmux before its first blob. False when a fetch failed.
#[cfg(test)]
pub(super) fn download_missing(
    git: &Git,
    credential: &Credential,
    folder: &Path,
    work: &str,
) -> bool {
    download_missing_counted(git, credential, folder, work, &mut |_, _| {})
}

/// [`download_missing`], calling `chunk_done(done, total)` after each chunk lands (and once
/// with `(0, total)` before the first).
pub(super) fn download_missing_counted(
    git: &Git,
    credential: &Credential,
    folder: &Path,
    work: &str,
    chunk_done: &mut dyn FnMut(usize, usize),
) -> bool {
    let tree = format!("{work}^{{tree}}");
    let Ok(listing) =
        git.quiet(Some(folder), credential, &["rev-list", "--objects", "--missing=print", &tree])
    else {
        return false;
    };
    let missing: Vec<String> = String::from_utf8_lossy(&listing)
        .lines()
        .filter_map(|line| line.strip_prefix('?'))
        .filter(|oid| oid.len() >= 40 && oid.bytes().all(|byte| byte.is_ascii_hexdigit()))
        .map(str::to_owned)
        .collect();
    let base = [
        "-c",
        "fetch.negotiationAlgorithm=noop",
        "fetch",
        "-q",
        "origin",
        "--no-tags",
        "--no-write-fetch-head",
        "--recurse-submodules=no",
        "--filter=blob:none",
    ];
    let total = missing.len().div_ceil(DOWNLOAD_CHUNK);
    chunk_done(0, total);
    missing.chunks(DOWNLOAD_CHUNK).enumerate().all(|(at, chunk)| {
        let args: Vec<&str> =
            base.iter().copied().chain(chunk.iter().map(String::as_str)).collect();
        let landed = git.quiet(Some(folder), credential, &args).is_ok();
        if landed {
            chunk_done(at + 1, total);
        }
        landed
    })
}

/// Refuses a folder that holds something other than this repository: a
/// non-empty folder without `.git`, or a clone of another remote.
/// The checkout's github.com helper (`cmux github setup`'s key, local).
const HELPER_KEY: &str = "credential.https://github.com.helper";
const USE_HTTP_PATH_KEY: &str = "credential.https://github.com.useHttpPath";

pub fn check_folder(git: &Git, folder: &Path, url: &str) -> Result<(), SeedRefusal> {
    let not_empty =
        |message: &str| SeedRefusal { code: "seed.folder_not_empty", message: message.into() };
    if std::fs::symlink_metadata(folder.join(".git")).is_ok_and(|meta| meta.is_dir()) {
        return if origin_url(git, folder).as_deref() == Some(url) {
            Ok(())
        } else {
            Err(not_empty("the folder holds another repository"))
        };
    }
    match std::fs::read_dir(folder) {
        Ok(entries) => {
            let mut entries = entries;
            if entries.next().is_some() {
                Err(not_empty("the folder exists and is not empty"))
            } else {
                Ok(())
            }
        }
        Err(_) => Ok(()),
    }
}

/// `remote.origin.url` as configured (never rewritten by `insteadOf`).
fn origin_url(git: &Git, folder: &Path) -> Option<String> {
    let out = git
        .quiet(
            Some(folder),
            &Credential::Anonymous,
            &["config", "--local", "--get", "remote.origin.url"],
        )
        .ok()?;
    Some(String::from_utf8_lossy(&out).trim().to_owned())
}

/// Whether two remote URLs name one GitHub repository: `https://github.com/O/N(.git)`,
/// `git@github.com:O/N(.git)` and `ssh://git@github.com/O/N(.git)` alike, owner and name
/// compared as GitHub does (case aside). Any other URL must be the same string.
pub(super) fn same_github_repo(a: &str, b: &str) -> bool {
    fn repo(url: &str) -> Option<String> {
        let url = url.trim();
        let rest = ["https://github.com/", "ssh://git@github.com/", "git@github.com:"]
            .into_iter()
            .find_map(|prefix| url.strip_prefix(prefix))?;
        let rest = rest.trim_end_matches('/');
        let rest = rest.strip_suffix(".git").unwrap_or(rest);
        let (owner, name) = rest.split_once('/')?;
        let fine = |part: &str| {
            !part.is_empty()
                && part.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        };
        (fine(owner) && fine(name)).then(|| format!("{owner}/{name}").to_ascii_lowercase())
    }
    a == b || matches!((repo(a), repo(b)), (Some(x), Some(y)) if x == y)
}

pub struct Seed {
    job: Arc<Job>,
    params: StartParams,
    folder: PathBuf,
    /// This daemon's copy of the Mac's bundle (`None`: clone only).
    bundle: Option<place::BundleCopy>,
    /// This daemon's copy of the sender's `git-seed-carry-v1` pack, until it is used ([`carry`]).
    carry: Option<place::BundleCopy>,
    roots: Roots,
    git: Git,
    credentials: Vec<Credential>,
    /// The path that worked last (the first one until one has).
    chosen: Credential,
    /// The path the last step on the repository's own remote succeeded
    /// with (never a submodule's or LFS's); None when none reached it (a
    /// delta seed, a fetch that failed).
    reached: Option<Credential>,
    /// The warm mirrors' folder a clone borrows from ([`mirror`]); `None`: clone directly.
    mirrors: Option<PathBuf>,
}

impl Seed {
    pub fn new(
        job: Arc<Job>,
        params: StartParams,
        bundle: Option<place::BundleCopy>,
        carry: Option<place::BundleCopy>,
        roots: Roots,
        git: Git,
        credentials: Vec<Credential>,
    ) -> Self {
        let chosen = credentials.first().cloned().unwrap_or(Credential::Anonymous);
        // The job's folder is where this seed writes: one source, never a second copy to agree.
        let folder = job.folder.clone();
        Self {
            job,
            params,
            folder,
            bundle,
            carry,
            roots,
            git,
            credentials,
            chosen,
            reached: None,
            mirrors: None,
        }
    }

    /// Clones borrow the warm mirror under `mirrors` ([`mirror`]).
    #[must_use]
    pub fn with_mirrors(mut self, mirrors: Option<PathBuf>) -> Self {
        self.mirrors = mirrors;
        self
    }

    /// `barrier`: the sync this seed holds; a head-first seed marks its head on it.
    pub fn run(mut self, barrier: &mut Barrier) -> Result<(), Failed> {
        self.steps(barrier)?;
        self.keep_credential();
        self.report_head();
        Ok(())
    }

    /// The checkout keeps the GitHub path its clone or fetch used, so the
    /// agent's own `git push` and `git pull` there work too: the checkout's
    /// config asks `cmux github credential` (a token minted per git
    /// process, never stored). Only when a network step of this seed went
    /// through that path (a delta seed reaches no remote, so it keeps
    /// nothing): the
    /// lane helper is global already, and anonymous needs none. A checkout
    /// with a github.com helper of its own keeps it. A failure is not the
    /// seed's: the clone is there, its status says
    /// `push_credential_not_kept`, and `cmux github setup` still wires git.
    fn keep_credential(&self) {
        let Some(Credential::CmuxGithub(helper)) = &self.reached else { return };
        if self.git(&["config", "--local", "--get-all", HELPER_KEY]).is_ok() {
            return;
        }
        // The empty value first drops a helper from the person's global
        // config (a stored gh login) for github.com in this checkout only.
        let kept = self
            .git(&["config", "--local", "--add", HELPER_KEY, ""])
            .and_then(|_| self.git(&["config", "--local", "--add", HELPER_KEY, helper]))
            .and_then(|_| self.git(&["config", "--local", USE_HTTP_PATH_KEY, "true"]));
        if kept.is_err() {
            self.job.note("push_credential_not_kept");
        }
    }

    fn steps(&mut self, barrier: &mut Barrier) -> Result<(), Failed> {
        if let Some(git_ref) = self.params.clone_only.clone() {
            self.clone_new()?;
            self.checkout_ref(git_ref.as_deref())?;
            self.submodules(None)?;
            return self.lfs(None);
        }
        let Some(since) = self.params.since.clone() else {
            // Only a fresh clone opens at its head: an existing checkout holds files of
            // the person's that a sparse head would take out of the tree for a while. A
            // head-first seed whose fill was cut short (the daemon restarted, the machine
            // stopped) holds none: past its head only tools that read ran there. It opens at
            // its head again and downloads only what its objects still lack, as a game
            // resumes an interrupted download.
            let fresh = std::fs::symlink_metadata(self.folder.join(".git")).is_err()
                || fill_unfinished(&self.folder);
            let head_first = self.params.head_first.clone().filter(|_| fresh);
            // The sender's pack of the base, when it sent one, instead of a clone ([`carry`]).
            // A warm mirror's objects on this machine before either ([`borrow`]).
            if !self.borrow_in() && !self.carry_in() {
                self.clone_or_fetch()?;
            }
            self.base()?;
            self.apply_bundle()?;
            match head_first {
                Some(head) => {
                    self.checkout_head(&head)?;
                    let marked = self.mark_head(&head, barrier);
                    if marked {
                        self.play_while_filling(&head, barrier)?;
                    }
                    self.fill()?;
                }
                None => self.checkout()?,
            }
            self.submodules(None)?;
            self.lfs(None)?;
            self.remove_bundle();
            return Ok(());
        };
        // A delta seed: no clone and no network for the base.
        self.job.enter(Phase::Bundle);
        self.check_delta(&since)?;
        self.apply_bundle()?;
        self.check_ignored(&since)?;
        self.checkout_delta(&since)?;
        let changed = self.changed_paths(&since)?;
        self.submodules(Some(&changed))?;
        self.lfs(Some(&changed))?;
        self.remove_bundle();
        Ok(())
    }

    /// The bundle has been applied; neither the upload nor this daemon's
    /// copy is needed again.
    fn remove_bundle(&mut self) {
        if self.bundle.take().is_some() {
            place::delete_upload(&self.roots, &self.params.bundle);
        }
    }

    /// The folder is still where it was placed (before every step).
    fn recheck(&self) -> Result<(), Failed> {
        place::recheck(&self.folder).map_err(|refusal| failed(refusal.code, refusal.message))
    }

    /// Records what the folder has checked out, for the status answer.
    fn report_head(&self) {
        let read = |args: &[&str]| {
            self.git(args).ok().map(|out| String::from_utf8_lossy(&out).trim().to_owned())
        };
        if let Some(head) = read(&["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]) {
            let head_ref = read(&["symbolic-ref", "-q", "HEAD"]).filter(|name| !name.is_empty());
            self.job.checked_out(head, head_ref);
        }
    }

    /// Clone only: the folder must not exist or be empty (a clone already
    /// there is refused too: this mode never touches an existing checkout).
    fn clone_new(&mut self) -> Result<(), Failed> {
        self.recheck()?;
        let folder = self.folder.clone();
        let not_empty =
            std::fs::read_dir(&folder).is_ok_and(|mut entries| entries.next().is_some());
        if not_empty {
            return Err(failed("seed.folder_not_empty", "the folder exists and is not empty"));
        }
        if self.borrow_clone() {
            return Ok(());
        }
        self.clone_into(&folder)
    }

    /// Checks out `git_ref` (a remote branch, tracked; a tag or commit,
    /// detached), else the remote's default branch.
    fn checkout_ref(&mut self, git_ref: Option<&str>) -> Result<(), Failed> {
        self.recheck()?;
        self.job.enter(Phase::Checkout);
        let wrap = |failure: Failure| step_failed(&failure, "seed.checkout_failed");
        let Some(git_ref) = git_ref else {
            return self.git(&["checkout", "--quiet", "--force"]).map(drop).map_err(wrap);
        };
        let remote_branch = format!("refs/remotes/origin/{git_ref}");
        let tag = format!("refs/tags/{git_ref}^{{commit}}");
        if self.has_ref(&remote_branch) {
            let upstream = format!("origin/{git_ref}");
            self.git(&[
                "checkout", "--quiet", "--force", "-B", git_ref, "--track", &upstream, "--",
            ])
            .map_err(wrap)?;
            return Ok(());
        }
        if self.has_ref(&tag) {
            self.git(&["checkout", "--quiet", "--force", "--detach", &tag, "--"]).map_err(wrap)?;
            return Ok(());
        }
        let commit = format!("{git_ref}^{{commit}}");
        if !self.has_ref(&commit) && git_ref.len() >= 40 {
            let folder = self.folder.clone();
            let sha = git_ref.to_owned();
            let _ = self.net_origin(
                Some(&folder),
                &["fetch", "--progress", "origin", &sha],
                &mut || {},
            );
        }
        if !self.has_ref(&commit) {
            return Err(failed(
                "seed.checkout_failed",
                format!("no branch, tag or commit {git_ref} in the repository"),
            ));
        }
        self.git(&["checkout", "--quiet", "--force", "--detach", &commit, "--"]).map_err(wrap)?;
        Ok(())
    }

    fn folder_str(&self) -> String {
        self.folder.display().to_string()
    }

    /// `git ARGS` in the folder with the chosen path.
    fn git(&self, args: &[&str]) -> Result<Vec<u8>, Failure> {
        self.git.quiet(Some(&self.folder), &self.chosen, args)
    }

    /// `git ARGS` (in `cwd`) with each GitHub path until one works.
    /// `between` runs after each failed try.
    /// [`Self::net`] for the seeded repository's own remote (not a
    /// submodule's or LFS's): the path that worked is the one the checkout
    /// keeps for push ([`Self::keep_credential`]).
    fn net_origin(
        &mut self,
        cwd: Option<&Path>,
        args: &[&str],
        between: &mut dyn FnMut(),
    ) -> Result<(), Vec<Failure>> {
        let result = self.net(cwd, args, between);
        if result.is_ok() {
            self.reached = Some(self.chosen.clone());
        }
        result
    }

    fn net(
        &mut self,
        cwd: Option<&Path>,
        args: &[&str],
        between: &mut dyn FnMut(),
    ) -> Result<(), Vec<Failure>> {
        let mut failures = Vec::new();
        for credential in self.credentials.clone() {
            let job = self.job.clone();
            match self.git.run(cwd, &credential, args, &mut |line| job.progress(line)) {
                Ok(_) => {
                    self.chosen = credential;
                    return Ok(());
                }
                Err(failure) => {
                    let full = failure.disk_full();
                    failures.push(failure);
                    between();
                    if full {
                        break;
                    }
                }
            }
        }
        Err(failures)
    }

    fn clone_or_fetch(&mut self) -> Result<(), Failed> {
        self.recheck()?;
        let folder = self.folder.clone();
        if std::fs::symlink_metadata(folder.join(".git")).is_ok_and(|meta| meta.is_dir()) {
            check_folder(&self.git, &folder, &self.params.url)
                .map_err(|refusal| failed(refusal.code, refusal.message))?;
            self.job.enter(Phase::Fetch);
            // A fetch that fails is not the end: the base may be here already.
            if let Err(failures) =
                self.net_origin(Some(&folder), &["fetch", "--progress", "origin"], &mut || {})
                && failures.iter().any(Failure::disk_full)
            {
                return Err(classify(&failures, "seed.clone_failed"));
            }
            return Ok(());
        }
        check_folder(&self.git, &folder, &self.params.url)
            .map_err(|refusal| failed(refusal.code, refusal.message))?;
        self.clone_into(&folder)
    }

    /// A blobless clone without a checkout into the (absent or empty) folder: from the
    /// machine's warm mirror of the remote when it can ([`mirror`]), else from the remote.
    fn clone_into(&mut self, folder: &Path) -> Result<(), Failed> {
        self.job.enter(Phase::Clone);
        if folder == self.folder && self.borrow_mirror() {
            return Ok(());
        }
        let folder = folder.to_path_buf();
        let existed = folder.exists();
        let url = self.params.url.clone();
        let target = self.folder_str();
        let args: [&str; 7] =
            ["clone", "--progress", "--filter=blob:none", "--no-checkout", "--", &url, &target];
        // A clone cut short is removed before the next path tries.
        let mut clean = || clean_folder(&folder, existed);
        self.net_origin(None, &args, &mut clean)
            .map_err(|failures| classify(&failures, "seed.clone_failed"))
    }

    /// A delta seed builds on this folder's last seed or last export
    /// ([`super::export`], which the Mac merged back): same remote, its WORK
    /// is `since`, and nothing changed on the machine since (HEAD, the stash,
    /// the index and the working tree with untracked files are still that
    /// record's).
    fn check_delta(&self, since: &str) -> Result<(), Failed> {
        self.recheck()?;
        if fill_unfinished(&self.folder) {
            return Err(failed(
                "seed.filling",
                "the folder's last seed never finished filling it; seed it whole again",
            ));
        }
        let mismatch = |error: &str| failed("seed.since_mismatch", error);
        let is_clone =
            std::fs::symlink_metadata(self.folder.join(".git")).is_ok_and(|meta| meta.is_dir());
        if !is_clone
            || !origin_url(&self.git, &self.folder)
                .is_some_and(|origin| same_github_repo(&origin, &self.params.url))
        {
            return Err(mismatch("the folder is not a seed of this repository"));
        }
        let read = |reference: &str| {
            self.git(&["rev-parse", "--verify", "--quiet", reference])
                .ok()
                .map(|out| String::from_utf8_lossy(&out).trim().to_owned())
        };
        let Some(record) = super::export::DELTA_RECORDS
            .into_iter()
            .find(|record| read(&format!("{record}/work^{{commit}}")).as_deref() == Some(since))
        else {
            return Err(mismatch("the folder's last seed is not `since`"));
        };
        let (Some(head), Some(index)) =
            (read(&format!("{record}/head^{{commit}}")), read(&format!("{record}/index^{{tree}}")))
        else {
            return Err(mismatch("the folder's last seed is incomplete"));
        };
        let changed = |error: &str| failed("seed.machine_changed", error);
        if read("HEAD^{commit}").as_deref() != Some(head.as_str()) {
            return Err(changed("HEAD moved on the machine since the last seed"));
        }
        // The delta sets refs/stash to the Mac's, so a stash made here would be lost.
        if read("refs/stash^{commit}") != read(&format!("{record}/stash^{{commit}}")) {
            return Err(changed("the stash changed on the machine since the last seed"));
        }
        let work = read(&format!("{since}^{{tree}}")).unwrap_or_default();
        let snapshot = Snapshot::take(&self.git, &self.chosen, &self.folder)
            .map_err(|failure| step_failed(&failure, "seed.checkout_failed"))?;
        if snapshot.index != index {
            return Err(changed("the index changed on the machine since the last seed"));
        }
        if snapshot.work != work {
            return Err(changed("files changed on the machine since the last seed"));
        }
        Ok(())
    }

    /// A delta writes every path WORK changed since `since`. `check_delta`'s snapshot covers
    /// every file of the folder but its ignored ones, so a path the delta writes that the folder
    /// has on disk and `since` does not track is an ignored file of the machine's (or one in a
    /// folder the delta puts a file where), which the checkout would overwrite: refused, before
    /// anything is written.
    fn check_ignored(&self, since: &str) -> Result<(), Failed> {
        let wrap = |failure: Failure| step_failed(&failure, "seed.checkout_failed");
        let changed = self
            .git(&[
                "diff-tree",
                "-r",
                "-z",
                "--no-renames",
                "--name-only",
                since,
                &self.params.work,
            ])
            .map_err(wrap)?;
        // Each path, and each folder above it that is a file on disk (a folder there is fine).
        let mut on_disk = Vec::new();
        for path in changed.split(|byte| *byte == 0).filter(|path| !path.is_empty()) {
            let Ok(text) = std::str::from_utf8(path) else { continue };
            if std::fs::symlink_metadata(self.folder.join(text)).is_ok() {
                on_disk.push(text.to_owned());
            }
            let mut above = Path::new(text).parent();
            while let Some(dir) = above.filter(|dir| !dir.as_os_str().is_empty()) {
                if std::fs::symlink_metadata(self.folder.join(dir)).is_ok_and(|meta| !meta.is_dir())
                {
                    on_disk.push(dir.to_string_lossy().into_owned());
                }
                above = dir.parent();
            }
        }
        if on_disk.is_empty() {
            return Ok(());
        }
        let tracked =
            self.git(&["ls-tree", "-r", "-t", "-z", "--name-only", since]).map_err(wrap)?;
        let tracked: std::collections::HashSet<&[u8]> =
            tracked.split(|byte| *byte == 0).filter(|path| !path.is_empty()).collect();
        if let Some(path) = on_disk.iter().find(|path| !tracked.contains(path.as_bytes())) {
            return Err(failed(
                "seed.machine_changed",
                format!("{path} is on the machine and not in the last seed (an ignored file)"),
            ));
        }
        Ok(())
    }

    /// The paths WORK changed since `since`.
    fn changed_paths(&self, since: &str) -> Result<Vec<u8>, Failed> {
        self.git(&["diff-tree", "-r", "-z", "--no-renames", since, &self.params.work])
            .map_err(|failure| step_failed(&failure, "seed.checkout_failed"))
    }

    fn has_ref(&self, reference: &str) -> bool {
        self.git(&["rev-parse", "--verify", "--quiet", reference]).is_ok()
    }

    fn has_commit(&self, sha: &str) -> bool {
        self.git(&["cat-file", "-e", &format!("{sha}^{{commit}}")]).is_ok()
    }

    fn base(&mut self) -> Result<(), Failed> {
        self.recheck()?;
        self.job.enter(Phase::Fetch);
        if self.has_commit(&self.params.base) {
            return Ok(());
        }
        let folder = self.folder.clone();
        let base = self.params.base.clone();
        let fetched =
            self.net_origin(Some(&folder), &["fetch", "--progress", "origin", &base], &mut || {});
        if self.has_commit(&base) {
            return Ok(());
        }
        match fetched {
            Err(failures) if failures.iter().any(Failure::disk_full) => {
                Err(classify(&failures, "seed.base_missing"))
            }
            _ => Err(failed("seed.base_missing", "the remote does not have the base commit")),
        }
    }

    fn apply_bundle(&mut self) -> Result<(), Failed> {
        self.job.enter(Phase::Bundle);
        self.recheck()?;
        let Some(bundle) = &self.bundle else {
            return Err(failed("seed.bundle_invalid", "no bundle"));
        };
        let bundle = bundle.path.display().to_string();
        let invalid = |failure: Failure| step_failed(&failure, "seed.bundle_invalid");
        self.git(&["bundle", "verify", &bundle]).map_err(invalid)?;
        // A bundle is a local file: the one place a seed reads the file
        // transport.
        self.git(&[
            "-c",
            "protocol.file.allow=always",
            "-c",
            "transfer.fsckObjects=true",
            "fetch",
            "--no-tags",
            "--no-write-fetch-head",
            &bundle,
            SEED_REFSPEC,
        ])
        .map_err(invalid)?;
        let heads = self.git(&["bundle", "list-heads", &bundle]).map_err(invalid)?;
        let heads = String::from_utf8_lossy(&heads).into_owned();
        // Every commit the seed names is here now, and a seed ref the
        // bundle carried names the same commit as the request.
        let mut named = vec![
            ("head", self.params.head.clone()),
            ("index", self.params.index.clone()),
            ("work", self.params.work.clone()),
        ];
        if let Some(stash) = &self.params.stash {
            named.push(("stash", stash.clone()));
        }
        for (name, sha) in named {
            if !self.has_commit(&sha) {
                return Err(failed(
                    "seed.bundle_invalid",
                    format!("the bundle lacks the {name} commit"),
                ));
            }
            let reference = format!("refs/cmux-seed/{name}");
            let carried = heads.lines().find_map(|line| {
                line.split_once(' ').filter(|(_, name)| *name == reference).map(|(sha, _)| sha)
            });
            if carried.is_some_and(|carried| carried != sha) {
                return Err(failed(
                    "seed.bundle_invalid",
                    format!("the bundle's {name} is not the requested commit"),
                ));
            }
        }
        Ok(())
    }

    /// The record a later delta seed checks, written once the checkout
    /// succeeded: exactly this seed's commits. The fetched refs go.
    fn record_seed(&self) -> Result<(), Failure> {
        let mut named = vec![
            ("head", Some(self.params.head.as_str())),
            ("index", Some(self.params.index.as_str())),
            ("work", Some(self.params.work.as_str())),
            ("stash", self.params.stash.as_deref()),
        ];
        for (name, sha) in named.drain(..) {
            let reference = format!("refs/cmux-seed/{name}");
            match sha {
                Some(sha) => {
                    self.git(&["update-ref", &reference, sha])?;
                }
                None => {
                    if self.git(&["rev-parse", "--verify", "--quiet", &reference]).is_ok() {
                        self.git(&["update-ref", "-d", &reference])?;
                    }
                }
            }
            let incoming = format!("refs/cmux-seed-incoming/{name}");
            if self.git(&["rev-parse", "--verify", "--quiet", &incoming]).is_ok() {
                self.git(&["update-ref", "-d", &incoming])?;
            }
        }
        // The optional deletion marker carries a stash-only delta through Git's
        // bundle format. It has no semantic ref in the seeded working copy.
        let marker = "refs/cmux-seed-incoming/stash-cleared";
        if self.git(&["rev-parse", "--verify", "--quiet", marker]).is_ok() {
            self.git(&["update-ref", "-d", marker])?;
        }
        Ok(())
    }

    fn checkout(&mut self) -> Result<(), Failed> {
        let sparse = self.params.sparse.clone();
        self.check_out_work(sparse.as_deref())?;
        self.finish_checkout()
    }

    /// The head: WORK through [`head_patterns`], the index left at WORK for the fill.
    fn checkout_head(&mut self, head: &HeadFirst) -> Result<(), Failed> {
        let marker = self.folder.join(".git").join(FILLING);
        std::fs::write(&marker, b"{\"fill\":0}\n")
            .map_err(|error| failed("seed.checkout_failed", format!("fatal: {error}")))?;
        self.check_out_work(Some(&head_patterns(head)))
    }

    /// HEAD checked out under `patterns` (none: the whole tree), then the working tree and
    /// the index become WORK.
    fn check_out_work(&mut self, patterns: Option<&str>) -> Result<(), Failed> {
        self.recheck()?;
        self.job.enter(Phase::Checkout);
        let wrap = |failure: Failure| step_failed(&failure, "seed.checkout_failed");
        // An index an earlier head (or the Mac's patterns) left sparse keeps its
        // skip-worktree bits through a checkout with sparse off: those files would stay out
        // of the tree while `git status` reads clean. `/*` clears them; then sparse goes off.
        let whole_again = patterns.is_none() && self.has_skipped_paths().map_err(wrap)?;
        let patterns = if whole_again { Some("/*") } else { patterns };
        worktree::configure(&self.git, &self.chosen, &self.folder, patterns).map_err(wrap)?;
        let head = self.params.head.clone();
        match self.params.branch.clone() {
            Some(branch) => {
                self.git(&["checkout", "--quiet", "--force", "-B", &branch, &head, "--"])
                    .map_err(wrap)?;
            }
            None => {
                self.git(&["checkout", "--quiet", "--force", "--detach", &head, "--"])
                    .map_err(wrap)?;
            }
        }
        self.track_upstream().map_err(wrap)?;
        // Untracked files a previous seed of this folder left (ignored ones,
        // such as a rebuilt node_modules, stay).
        self.git(&["clean", "-f", "-d", "-q"]).map_err(wrap)?;
        // The working tree becomes WORK (tracked files WORK lacks go).
        let work = self.params.work.clone();
        self.git(&["read-tree", "--reset", "-u", &work]).map_err(wrap)?;
        if whole_again {
            worktree::configure(&self.git, &self.chosen, &self.folder, None).map_err(wrap)?;
        }
        Ok(())
    }

    /// Whether the index marks a path skip-worktree (none in a clone not checked out yet).
    fn has_skipped_paths(&self) -> Result<bool, Failure> {
        if std::fs::symlink_metadata(self.folder.join(".git/index")).is_err() {
            return Ok(false);
        }
        let listing = self.git(&["ls-files", "-t", "-z"])?;
        Ok(listing.split(|byte| *byte == 0).any(|entry| entry.starts_with(b"S ")))
    }

    /// Marks the head on the barrier unless a start there would run a command or miss its
    /// instructions ([`cmux_git::harness_head::head_allowed`]); the job's status says so.
    /// Whether it marked the head.
    fn mark_head(&self, head: &HeadFirst, barrier: &mut Barrier) -> bool {
        let folders = head.folders();
        let folders: Vec<&Path> = folders.iter().map(Path::new).collect();
        let marked = cmux_git::harness_head::head_allowed(&self.folder, &folders)
            && !self.head_has_submodule(head);
        if marked {
            barrier.head_ready();
            let _ = barrier.filled(&head_ledger(head));
            self.job.reached_head();
        }
        #[cfg(test)]
        hold::at_head(&self.folder);
        marked
    }

    /// Past a marked head, before [`Self::fill`]: the chat plays while the checkout
    /// downloads. First the files the agent is likeliest to read first (what the person
    /// changed, then what the last [`HOT_COMMITS`] commits changed: cmuxterm-hq
    /// docs/cloud/hybrid-warm-worktrees-and-partial-start.md), then every other blob
    /// downloads in the background ([`download_missing`], which an interrupted seed resumes
    /// from the objects it already has) while each path a waiting tool asks for
    /// ([`Barrier::wants`]) is checked out at once. Each part in place goes on the
    /// barrier's ledger ([`Barrier::filled`]), so a tool that only reads it runs now
    /// (`cmux_git::native_hook`). Nothing here fails the seed: whatever did not land, the
    /// whole checkout in [`Self::fill`] fetches, as before.
    fn play_while_filling(
        &mut self,
        head: &HeadFirst,
        barrier: &mut Barrier,
    ) -> Result<(), Failed> {
        self.recheck()?;
        let mut wide = Widened::default();
        let hot = self.hot_files();
        if !hot.is_empty() {
            wide.lines.extend(hot.iter().cloned());
            if self.widen(&wide.patterns(head)) {
                let _ = barrier.filled(&hot);
            }
        }
        let (git, credential, folder, work) =
            (self.git.clone(), self.chosen.clone(), self.folder.clone(), self.params.work.clone());
        // A scoped thread: it ends before this step returns, with the seed that owns it.
        let downloaded = std::thread::scope(|scope| {
            let download = scope.spawn(|| {
                download_missing_counted(&git, &credential, &folder, &work, &mut |done, total| {
                    write_fill(&folder, fill_after(done, total));
                })
            });
            while !download.is_finished() {
                let mut lines = Vec::new();
                for want in barrier.wants() {
                    let Some(line) = self.want_line(&want) else { continue };
                    if wide.lines.insert(line.clone()) {
                        lines.push(line);
                    }
                }
                if !lines.is_empty() && self.widen(&wide.patterns(head)) {
                    let _ = barrier.filled(&lines);
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            download.join().unwrap_or(false)
        });
        if !downloaded {
            self.job.note("download_failed");
        }
        Ok(())
    }

    /// The tree checked out under `patterns` (WORK, the index left as it is); false when
    /// it did not happen.
    fn widen(&self, patterns: &str) -> bool {
        worktree::configure(&self.git, &self.chosen, &self.folder, Some(patterns)).is_ok()
            && self.git_index(&["sparse-checkout", "reapply"]).is_ok()
    }

    /// The files an agent reads first by habit below the head (nested instructions,
    /// manifests and lockfiles: [`habit_listing`], RFD 0206), then what WORK changed against
    /// HEAD (the person's own edits), then what the last [`HOT_COMMITS`] commits of HEAD changed: paths that are in WORK and that a pattern
    /// names literally, at most [`HOT_MAX`]. Trees only: a blobless clone has them.
    fn hot_files(&self) -> Vec<String> {
        let (head, work) = (self.params.head.clone(), self.params.work.clone());
        let commits = format!("-n{HOT_COMMITS}");
        let Ok(in_work) = self.git(&["ls-tree", "-r", "-z", "--name-only", &work]) else {
            return Vec::new();
        };
        let mut listings = vec![habit_listing(&in_work)];
        if let Ok(changed) = self.git(&["diff", "--name-only", "-z", "--no-renames", &head, &work])
        {
            listings.push(changed);
        }
        if let Ok(changed) =
            self.git(&["log", &commits, "--name-only", "-z", "--no-renames", "--format=", &head])
        {
            listings.push(changed);
        }
        let in_work: std::collections::HashSet<&[u8]> =
            in_work.split(|byte| *byte == 0).filter(|path| !path.is_empty()).collect();
        let mut seen = std::collections::HashSet::new();
        let mut hot = Vec::new();
        for listing in &listings {
            for path in listing.split(|byte| *byte == 0) {
                if hot.len() >= HOT_MAX {
                    return hot;
                }
                let Ok(text) = std::str::from_utf8(path) else { continue };
                if literal_path(text) && in_work.contains(path) && seen.insert(text.to_owned()) {
                    hot.push(text.to_owned());
                }
            }
        }
        hot
    }

    /// The ledger line for a path a tool waits on: a folder of WORK whole (`a/b/**`), or a
    /// file's own folder (`a/`, `/` for the root's); None for one no pattern names literally.
    /// A path WORK does not have is in place as it is, absent (`a/b/**`): a Glob of a folder
    /// that is not there goes ahead and finds nothing. Trees only (`ls-tree`): asking a
    /// blob's type in a blobless clone would download it.
    fn want_line(&self, want: &str) -> Option<String> {
        let want = want.trim_matches('/');
        if want.is_empty() || !literal_path(want) {
            return None;
        }
        let listed = self.git(&["ls-tree", "-z", &self.params.work, "--", want]).ok()?;
        // `<mode> <type> <oid>\t<path>`; nothing listed: WORK has no such path.
        let is_file = listed.split(|byte| *byte == b' ').nth(1).is_some_and(|kind| kind != b"tree");
        Some(match (is_file, want.rsplit_once('/')) {
            (false, _) => format!("{want}/**"),
            (true, Some((parent, _))) => format!("{parent}/"),
            (true, None) => String::from("/"),
        })
    }

    /// Whether a submodule is in the head: its folder is still empty (submodules come after
    /// the fill), so a `.claude` kept as a submodule would start a harness with none of its
    /// instructions or settings. A gitlink (`160000`) in the index (WORK here) is in the head
    /// when it is a subpath folder, or a harness folder of a head folder or inside one (git
    /// does not mark a gitlink outside the patterns skip-worktree, so the path decides). An
    /// unreadable index counts as one: such a head is never marked.
    fn head_has_submodule(&self, head: &HeadFirst) -> bool {
        let Ok(listing) = self.git(&["ls-files", "-s", "-z"]) else { return true };
        let subpath = head.folders();
        let folders: Vec<String> = std::iter::once(String::new())
            .chain(subpath.iter().map(|folder| format!("{folder}/")))
            .collect();
        let in_head = |path: &str| {
            subpath.iter().any(|folder| folder == path)
                || folders.iter().any(|folder| {
                    path.strip_prefix(folder.as_str()).is_some_and(|rest| {
                        let first = rest.split('/').next().unwrap_or(rest);
                        cmux_git::harness_head::HEAD_DIRS.contains(&first)
                    })
                })
        };
        listing.split(|byte| *byte == 0).any(|entry| {
            let entry = String::from_utf8_lossy(entry);
            entry.starts_with("160000 ")
                && entry.split_once('\t').is_some_and(|(_, path)| in_head(path))
        })
    }

    /// The rest of the checkout, under the barrier the head was marked on. The index is
    /// still WORK, so `/*` brings every other path in as WORK has it (the person's
    /// edits, deletes and untracked files); only then does the index become INDEX.
    fn fill(&mut self) -> Result<(), Failed> {
        self.recheck()?;
        let wrap = |failure: Failure| step_failed(&failure, "seed.checkout_failed");
        worktree::configure(&self.git, &self.chosen, &self.folder, Some("/*")).map_err(wrap)?;
        self.git_index(&["sparse-checkout", "reapply"]).map_err(wrap)?;
        worktree::configure(&self.git, &self.chosen, &self.folder, None).map_err(wrap)?;
        let (index, work) = (self.params.index.clone(), self.params.work.clone());
        worktree::restore_untracked(&self.git, &self.chosen, &self.folder, &index, &work)
            .map_err(wrap)?;
        self.finish_checkout()
    }

    /// [`Self::git`] for a step that takes the index lock, retried while another git holds
    /// it, for at most [`INDEX_LOCK_WAIT`].
    fn git_index(&self, args: &[&str]) -> Result<Vec<u8>, Failure> {
        let deadline = Instant::now() + INDEX_LOCK_WAIT;
        loop {
            match self.git(args) {
                Err(failure)
                    if failure.lines.iter().any(|line| line.contains("index.lock"))
                        && Instant::now() < deadline =>
                {
                    let pause = Duration::from_millis(20);
                    std::thread::sleep(pause);
                    super::git::count("sleep index.lock", pause);
                }
                result => return result,
            }
        }
    }

    /// A delta seed: the working tree moves from `since` to WORK (edits,
    /// adds and deletes, the previous seed's untracked files included),
    /// HEAD moves to the new head, then INDEX and the stash as in a full
    /// seed. Ignored files stay.
    fn checkout_delta(&mut self, since: &str) -> Result<(), Failed> {
        self.recheck()?;
        self.job.enter(Phase::Checkout);
        let wrap = |failure: Failure| step_failed(&failure, "seed.checkout_failed");
        worktree::configure(&self.git, &self.chosen, &self.folder, self.params.sparse.as_deref())
            .map_err(wrap)?;
        let work = self.params.work.clone();
        let head = self.params.head.clone();
        self.git(&["read-tree", "--reset", since]).map_err(wrap)?;
        // The stat data read-tree left empty; a path that differs stays
        // listed and is not an error.
        let _ = self.git(&["update-index", "-q", "--refresh"]);
        self.git(&["read-tree", "-m", "-u", since, &work]).map_err(wrap)?;
        match self.params.branch.clone() {
            Some(branch) => {
                let reference = format!("refs/heads/{branch}");
                self.git(&["update-ref", "-m", "cmux seed", &reference, &head]).map_err(wrap)?;
                self.git(&["symbolic-ref", "HEAD", &reference]).map_err(wrap)?;
            }
            None => {
                self.git(&["update-ref", "--no-deref", "-m", "cmux seed", "HEAD", &head])
                    .map_err(wrap)?;
            }
        }
        self.track_upstream().map_err(wrap)?;
        self.finish_checkout()
    }

    /// The branch tracks `origin/<branch>` when the remote has it.
    fn track_upstream(&self) -> Result<(), Failure> {
        let Some(branch) = &self.params.branch else { return Ok(()) };
        let upstream = format!("refs/remotes/origin/{branch}");
        if self.git(&["rev-parse", "--verify", "--quiet", &upstream]).is_ok() {
            let to = format!("--set-upstream-to=origin/{branch}");
            self.git(&["branch", "--quiet", &to, branch])?;
        }
        Ok(())
    }

    /// The index becomes INDEX without touching the working tree; the
    /// sparse patterns and the stash follow.
    fn finish_checkout(&mut self) -> Result<(), Failed> {
        let wrap = |failure: Failure| step_failed(&failure, "seed.checkout_failed");
        let work = self.params.work.clone();
        let index = self.params.index.clone();
        self.git_index(&["read-tree", "--reset", &index]).map_err(wrap)?;
        if self.params.sparse.is_some() {
            self.git(&["sparse-checkout", "reapply"]).map_err(wrap)?;
            worktree::restore_untracked(&self.git, &self.chosen, &self.folder, &index, &work)
                .map_err(wrap)?;
        }
        match self.params.stash.clone() {
            Some(stash) => {
                self.git(&[
                    "update-ref",
                    "--create-reflog",
                    "-m",
                    "cmux seed",
                    "refs/stash",
                    &stash,
                ])
                .map_err(wrap)?;
            }
            None => {
                if self.git(&["rev-parse", "--verify", "--quiet", "refs/stash"]).is_ok() {
                    self.git(&["update-ref", "-d", "refs/stash"]).map_err(wrap)?;
                }
            }
        }
        self.record_seed().map_err(wrap)?;
        // The tree is whole, and its record says what it is.
        match std::fs::remove_file(self.folder.join(".git").join(FILLING)) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(failed("seed.checkout_failed", format!("fatal: {error}"))),
        }
    }

    /// `changed`: a delta seed's `diff-tree -z` of the two WORK trees; it
    /// needs the network only when a submodule commit or `.gitmodules`
    /// changed.
    fn submodules(&mut self, changed: Option<&[u8]>) -> Result<(), Failed> {
        self.recheck()?;
        if !self.folder.join(".gitmodules").is_file() {
            return Ok(());
        }
        if let Some(changed) = changed
            && !touches_submodules(changed)
        {
            return Ok(());
        }
        self.job.enter(Phase::Submodules);
        // Each from its warm mirror when it can; what is left (nested, relative, failed) as
        // before.
        self.submodules_from_mirrors();
        let folder = self.folder.clone();
        self.net(
            Some(&folder),
            &["submodule", "update", "--init", "--recursive", "--progress"],
            &mut || {},
        )
        .map_err(|failures| classify(&failures, "seed.checkout_failed"))
    }

    /// `changed`: as for [`Self::submodules`]; a delta seed pulls only the
    /// changed paths, and only when one of them is an LFS file.
    fn lfs(&mut self, changed: Option<&[u8]>) -> Result<(), Failed> {
        self.recheck()?;
        if !self.params.lfs {
            return Ok(());
        }
        let include = match changed {
            None => None,
            Some(changed) => {
                let paths = self.lfs_paths(changed);
                if paths.is_empty() {
                    return Ok(());
                }
                Some(paths.join(","))
            }
        };
        self.job.enter(Phase::Lfs);
        if self.git(&["lfs", "version"]).is_err() {
            self.job.note("lfs_unavailable");
            return Ok(());
        }
        // The filter config only (no hooks: hooks stay off on a seed).
        let folder = self.folder.clone();
        let installed = self.git(&["lfs", "install", "--local", "--skip-repo"]);
        let mut args = vec!["lfs", "pull"];
        if let Some(include) = &include {
            args.extend(["--include", include.as_str(), "--exclude", ""]);
        }
        let pulled = installed.is_ok() && self.net(Some(&folder), &args, &mut || {}).is_ok();
        if !pulled {
            self.job.note("lfs_failed");
        }
        Ok(())
    }
}

impl Seed {
    /// The changed paths (added or modified) whose `filter` attribute is lfs.
    fn lfs_paths(&self, changed: &[u8]) -> Vec<String> {
        let paths: Vec<String> = diff_entries(changed)
            .filter(|(status, _)| *status != "D")
            .filter_map(|(_, path)| std::str::from_utf8(path).ok().map(str::to_owned))
            // An lfs `--include` is a comma list of patterns.
            .filter(|path| {
                !path.contains(',')
                    && !path.contains('*')
                    && !path.contains('?')
                    && !path.contains('[')
            })
            .collect();
        paths
            .into_iter()
            .filter(|path| {
                self.git(&["check-attr", "filter", "--", path]).is_ok_and(|out| {
                    String::from_utf8_lossy(&out).trim_end().ends_with(": filter: lfs")
                })
            })
            .collect()
    }
}

/// `(status, path)` of each entry of a `diff-tree -r -z` listing.
fn diff_entries(listing: &[u8]) -> impl Iterator<Item = (&str, &[u8])> {
    let mut fields = listing.split(|byte| *byte == 0).filter(|field| !field.is_empty());
    std::iter::from_fn(move || {
        let meta = fields.next()?;
        let path = fields.next()?;
        let meta = std::str::from_utf8(meta).unwrap_or("");
        let status = meta.rsplit(' ').next().unwrap_or("");
        let mode_new = meta.trim_start_matches(':').split(' ').nth(1).unwrap_or("");
        let mode_old = meta.trim_start_matches(':').split(' ').next().unwrap_or("");
        let gitlink = mode_new == "160000" || mode_old == "160000";
        Some((if gitlink { "S" } else { status }, path))
    })
}

/// True when a `diff-tree -z` listing changes a submodule or `.gitmodules`.
fn touches_submodules(listing: &[u8]) -> bool {
    diff_entries(listing).any(|(status, path)| status == "S" || path == b".gitmodules".as_slice())
}

fn failed(code: &'static str, error: impl Into<String>) -> Failed {
    Failed { code, error: error.into(), install_url: None }
}

/// One failed local step: a full disk, else `code`.
fn step_failed(failure: &Failure, code: &'static str) -> Failed {
    let code = if failure.disk_full() { "seed.disk_full" } else { code };
    failed(code, failure.message())
}

/// The failures of every GitHub path of a network step: a full disk, else
/// GitHub refusing every path (`seed.needs_github`, with the App's install
/// link when one was named), else `code`.
fn classify(failures: &[Failure], code: &'static str) -> Failed {
    let last = failures.last().cloned().unwrap_or_default();
    if let Some(full) = failures.iter().find(|failure| failure.disk_full()) {
        return failed("seed.disk_full", full.message());
    }
    if failures.iter().any(Failure::auth) {
        return Failed {
            code: "seed.needs_github",
            error: "the repository needs GitHub access this machine does not have (private, not found, or the cmux GitHub App is not installed)".into(),
            install_url: failures.iter().find_map(Failure::install_url),
        };
    }
    failed(code, last.message())
}

/// Removes what a failed clone left: the folder when the clone made it,
/// else its contents.
fn clean_folder(folder: &Path, existed: bool) {
    if !existed {
        let _ = std::fs::remove_dir_all(folder);
        return;
    }
    if let Ok(entries) = std::fs::read_dir(folder) {
        for entry in entries.flatten() {
            let path = entry.path();
            let _ = if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                std::fs::remove_dir_all(&path)
            } else {
                std::fs::remove_file(&path)
            };
        }
    }
}

/// `git-seed-carry-v1`: the base from the sender's own objects.
#[path = "carry.rs"]
mod carry;

/// A warm mirror's objects through alternates, and the promisor sources.
#[path = "borrow.rs"]
pub(super) mod borrow;

/// The clone from the machine's warm mirror of the remote.
#[path = "mirror.rs"]
pub(super) mod mirror;

/// A test's hold of a seed at its head ([`Seed::mark_head`]), so it can read the
/// checkout and the barrier there.
#[cfg(test)]
#[path = "run_hold_tests.rs"]
pub(super) mod hold;
