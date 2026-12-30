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
use super::{place, worktree};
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

#[path = "run_checkout.rs"]
mod run_checkout;
#[path = "run_helpers.rs"]
mod run_helpers;
use run_checkout::{classify, clean_folder, failed, step_failed};
pub use run_helpers::check_folder;
#[cfg(test)]
pub(super) use run_helpers::download_missing;
use run_helpers::{HELPER_KEY, USE_HTTP_PATH_KEY, origin_url};
pub(super) use run_helpers::{
    Widened, download_missing_counted, fill_after, fill_unfinished, head_ledger, head_patterns,
    literal_path, same_github_repo, write_fill,
};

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
