//! Checkout, head-first fill, delta checkout, submodule/LFS, and failure-classification helpers for [`super::Seed`].

use std::path::Path;
use std::time::Duration;

use cmux_git::sync_barrier::Sync as Barrier;

use super::run_helpers::{HOT_COMMITS, HOT_MAX};
use super::*;

impl Seed {
    pub(super) fn checkout(&mut self) -> Result<(), Failed> {
        let sparse = self.params.sparse.clone();
        self.check_out_work(sparse.as_deref())?;
        self.finish_checkout()
    }

    /// The head: WORK through [`head_patterns`], the index left at WORK for the fill.
    pub(super) fn checkout_head(&mut self, head: &HeadFirst) -> Result<(), Failed> {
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
    pub(super) fn mark_head(&self, head: &HeadFirst, barrier: &mut Barrier) -> bool {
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
    pub(super) fn play_while_filling(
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

    /// What WORK changed against HEAD (the person's own edits), then what the last
    /// [`HOT_COMMITS`] commits of HEAD changed: paths that are in WORK and that a pattern
    /// names literally, at most [`HOT_MAX`]. Trees only: a blobless clone has them.
    fn hot_files(&self) -> Vec<String> {
        let (head, work) = (self.params.head.clone(), self.params.work.clone());
        let commits = format!("-n{HOT_COMMITS}");
        let mut listings = Vec::new();
        if let Ok(changed) = self.git(&["diff", "--name-only", "-z", "--no-renames", &head, &work])
        {
            listings.push(changed);
        }
        if let Ok(changed) =
            self.git(&["log", &commits, "--name-only", "-z", "--no-renames", "--format=", &head])
        {
            listings.push(changed);
        }
        let Ok(in_work) = self.git(&["ls-tree", "-r", "-z", "--name-only", &work]) else {
            return Vec::new();
        };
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
    pub(super) fn fill(&mut self) -> Result<(), Failed> {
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
        let deadline = Instant::now().checked_add(INDEX_LOCK_WAIT).unwrap_or_else(Instant::now);
        loop {
            match self.git(args) {
                Err(failure)
                    if failure.lines.iter().any(|line| line.contains("index.lock"))
                        && Instant::now() < deadline =>
                {
                    let pause = Duration::from_millis(20);
                    std::thread::sleep(pause);
                    crate::git_seed::git::count("sleep index.lock", pause);
                }
                result => return result,
            }
        }
    }

    /// A delta seed: the working tree moves from `since` to WORK (edits,
    /// adds and deletes, the previous seed's untracked files included),
    /// HEAD moves to the new head, then INDEX and the stash as in a full
    /// seed. Ignored files stay.
    pub(super) fn checkout_delta(&mut self, since: &str) -> Result<(), Failed> {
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
    pub(super) fn submodules(&mut self, changed: Option<&[u8]>) -> Result<(), Failed> {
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
    pub(super) fn lfs(&mut self, changed: Option<&[u8]>) -> Result<(), Failed> {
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

pub(super) fn failed(code: &'static str, error: impl Into<String>) -> Failed {
    Failed { code, error: error.into(), install_url: None }
}

/// One failed local step: a full disk, else `code`.
pub(super) fn step_failed(failure: &Failure, code: &'static str) -> Failed {
    let code = if failure.disk_full() { "seed.disk_full" } else { code };
    failed(code, failure.message())
}

/// The failures of every GitHub path of a network step: a full disk, else
/// GitHub refusing every path (`seed.needs_github`, with the App's install
/// link when one was named), else `code`.
pub(super) fn classify(failures: &[Failure], code: &'static str) -> Failed {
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
pub(super) fn clean_folder(folder: &Path, existed: bool) {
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
