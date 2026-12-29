use super::*;

/// The quarantine, read with no global or system settings.
pub(crate) struct Quarantine<'a>(pub(crate) &'a Path);

impl Quarantine<'_> {
    pub(crate) fn text(&self, args: &[&str]) -> anyhow::Result<String> {
        Ok(String::from_utf8_lossy(&checked(quarantine_git(self.0).args(args))?).trim().to_string())
    }

    /// The blob `id`'s bytes when it is text a line merge can hold: no NUL byte and at most
    /// [`TEXT_MAX`]. None for a binary or bigger one.
    pub(crate) fn text_blob(&self, id: &str) -> anyhow::Result<Option<Vec<u8>>> {
        let size: u64 = self.text(&["cat-file", "-s", id])?.parse().context("a blob size")?;
        if size > TEXT_MAX {
            return Ok(None);
        }
        let bytes = checked(quarantine_git(self.0).args(["cat-file", "blob", id]))?;
        Ok((!bytes.contains(&0)).then_some(bytes))
    }

    pub(crate) fn is_ancestor(&self, old: &str, new: &str) -> bool {
        quarantine_git(self.0)
            .args(["merge-base", "--is-ancestor", old, new])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    /// A path `new` adds or changes over `old` that carries a repository or
    /// a hook here.
    pub(crate) fn carried(
        &self,
        old: &str,
        new: &str,
        hooks: &[String],
    ) -> anyhow::Result<Option<String>> {
        let paths = checked(quarantine_git(self.0).args([
            "diff-tree",
            "-r",
            "-z",
            "--no-renames",
            "--name-only",
            old,
            new,
        ]))?;
        Ok(paths
            .split(|byte| *byte == 0)
            .map(|path| String::from_utf8_lossy(path).into_owned())
            .find(|path| !path.is_empty() && names::carries_repository_or_hook(path, hooks)))
    }

    /// The paths that differ between the trees of `old` and `new`, with
    /// each side's entry (None: absent).
    pub(crate) fn diff(&self, old: &str, new: &str) -> anyhow::Result<TreeDiff> {
        let listing = checked(quarantine_git(self.0).args([
            "diff-tree",
            "-r",
            "-z",
            "--no-renames",
            old,
            new,
        ]))?;
        let mut changed = BTreeMap::new();
        let mut fields = listing.split(|byte| *byte == 0).filter(|field| !field.is_empty());
        while let (Some(meta), Some(path)) = (fields.next(), fields.next()) {
            // `:100644 100644 <old> <new> M`
            let meta = String::from_utf8_lossy(meta);
            let parts: Vec<&str> = meta.trim_start_matches(':').split(' ').collect();
            let [old_mode, new_mode, old_id, new_id, _status] = parts.as_slice() else {
                bail!("git diff-tree gave an unexpected line");
            };
            let Ok(path) = String::from_utf8(path.to_vec()) else {
                bail!("the machine's tree names a path that is not UTF-8");
            };
            let entry = |mode: &str, id: &str| {
                (mode != "000000").then(|| (mode.to_string(), id.to_string()))
            };
            changed.insert(path, (entry(old_mode, old_id), entry(new_mode, new_id)));
        }
        Ok(changed)
    }

    /// A pull that conflicts keeps the machine's HEAD, INDEX and WORK here as
    /// `refs/cmux/carry/<branch>/{head,index,work}` (`detached` for a detached HEAD), the newest
    /// export replacing the last. Only those refs change: never a branch, the index or a file.
    pub(crate) fn keep(&self, folder: &Path, exported: &Exported) -> anyhow::Result<String> {
        let branch = exported
            .head_ref
            .as_deref()
            .and_then(|name| name.strip_prefix("refs/heads/"))
            .unwrap_or("detached");
        let at = format!("{CARRY_REFS}/{branch}");
        checked(local(folder).args(["check-ref-format", &format!("{at}/head")]))
            .with_context(|| format!("{at} is not a ref name"))?;
        self.fetch_into(folder, exported)?;
        let named =
            [("head", &exported.head), ("index", &exported.index), ("work", &exported.work)];
        for (name, sha) in named {
            checked(local(folder).args(["update-ref", &format!("{at}/{name}"), sha]))?;
        }
        Ok(at)
    }

    /// Fetches the machine's HEAD, INDEX and WORK commits into the working
    /// copy at `folder`, every object checked: they are the next base. No
    /// ref changes there.
    pub(crate) fn fetch_into(&self, folder: &Path, exported: &Exported) -> anyhow::Result<()> {
        let mut wanted = Vec::new();
        let mut named =
            vec![("head", &exported.head), ("index", &exported.index), ("work", &exported.work)];
        if let Some(stash) = &exported.stash {
            named.push(("stash", stash));
        }
        for (name, sha) in named {
            let reference = format!("refs/cmux-pull/{name}");
            checked(quarantine_git(self.0).args(["update-ref", &reference, sha]))?;
            wanted.push(reference);
        }
        checked(
            local(folder)
                .args(["-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true"])
                .args(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head"])
                .args(["--no-recurse-submodules", "--no-auto-gc"])
                .arg(self.0)
                .args(&wanted),
        )
        .context("cannot fetch the machine's commits")?;
        Ok(())
    }
}

/// This Mac's regular file at `relative` as a transaction checks it; None
/// when it is not a regular file reached without a symlink.
pub(crate) fn disk_file(
    root: &Dir,
    folder: &Path,
    staging: &Staging,
    relative: &str,
    blob: &str,
) -> anyhow::Result<Option<Expected>> {
    let Ok(Some((dir, name))) = place::parent_of(root, relative) else { return Ok(None) };
    let Entry::File { mode } = dir.entry(&name)? else { return Ok(None) };
    let mut file = dir.open_file(&name)?;
    // One read: the bytes hashed for the transaction are the bytes checked
    // against the blob the merge planned from (as `git add` would store
    // them, through the path's filters). A file saved since the snapshot,
    // or one git was told to assume unchanged, is not that blob.
    let (copy, sha256) = staging.copy(&mut file)?;
    let stored =
        checked(local(folder).args(["hash-object", "--path"]).arg(relative).arg("--").arg(&copy))?;
    let _ = std::fs::remove_file(&copy);
    if String::from_utf8_lossy(&stored).trim() != blob {
        return Ok(None);
    }
    Ok(Some(Expected { sha256, permissions: permissions_of(mode) }))
}

/// Moves HEAD's branch (compare-and-swap) and then the index, once this
/// Mac's branch and staged changes are checked to be still `planned`. The
/// branch moves back if the index can't follow. The index is git's own
/// `index.lock` from that check until the new index is in place, so nothing
/// staged in between is lost.
/// Read the ref itself, distinct from the stash's worktree contents.
pub(crate) fn stash_ref(folder: &Path) -> anyhow::Result<Option<String>> {
    let output = local(folder)
        // `show-ref --verify` exits 128 for a missing ref; `rev-parse --quiet` exits 1.
        .args(["rev-parse", "--verify", "--quiet", "refs/stash"])
        .output()
        .context("cannot read refs/stash")?;
    if output.status.code() == Some(1) && output.stdout.is_empty() {
        return Ok(None);
    }
    if !output.status.success() {
        bail!("cannot read refs/stash: {}", String::from_utf8_lossy(&output.stderr));
    }
    let id = std::str::from_utf8(&output.stdout)?.trim();
    if !is_sha(id) {
        bail!("refs/stash is not a commit id");
    }
    Ok(Some(id.to_owned()))
}

/// A Cloud stash change is safe when this Mac still has the accepted baseline.
/// Legacy records and manual --base-* flags lack that baseline: refuse a
/// differing ref instead of silently replacing someone's local stash.
pub(crate) fn plan_stash(
    folder: &Path,
    base: &SeedBase,
    machine: &Option<String>,
) -> anyhow::Result<Result<Option<StashUpdate>, String>> {
    let here = stash_ref(folder)?;
    if !base.stash_known {
        return Ok(if &here == machine {
            Ok(None)
        } else {
            Err("the older seed record has no stash baseline; re-seed before pulling a changed stash".into())
        });
    }
    if &base.stash == machine || &here == machine {
        return Ok(Ok(None));
    }
    if here != base.stash {
        return Ok(Err("refs/stash changed on both this Mac and the Cloud machine".into()));
    }
    Ok(Ok(Some(StashUpdate { before: here, after: machine.clone() })))
}

/// Apply or delete refs/stash only if it still has the value observed above.
pub(crate) fn move_stash_ref(
    folder: &Path,
    old: Option<&str>,
    new: Option<&str>,
) -> anyhow::Result<()> {
    if old == new {
        return Ok(());
    }
    let zero = "0".repeat(old.or(new).map_or(40, str::len));
    let mut command = local(folder);
    command.args(["update-ref", "-m", "cmux seed pull: bring back stash"]);
    if let Some(new) = new {
        command.args(["--create-reflog", "refs/stash", new, old.unwrap_or(&zero)]);
    } else if let Some(old) = old {
        command.args(["-d", "refs/stash", old]);
    }
    checked(&mut command).context("refs/stash changed while bringing back the Cloud session")?;
    Ok(())
}

/// Commit HEAD, index, and stash with compare-and-swap. Stash moves first and
/// is reversed if a subsequent Git operation fails. The caller rolls back
/// working-tree files if this operation fails.
pub(crate) fn move_git(
    folder: &Path,
    planned: &GitBase,
    head: Option<&str>,
    staged: Option<&str>,
    stash: Option<&StashUpdate>,
) -> anyhow::Result<()> {
    if head.is_none() && staged.is_none() && stash.is_none() {
        return Ok(());
    }
    let lock = staged.map(|_| IndexLock::take(folder)).transpose()?;
    if git_back::base_of(folder)? != *planned {
        bail!("this Mac's branch or staged changes changed during the pull");
    }
    if let Some(stash) = stash {
        if stash_ref(folder)? != stash.before {
            bail!("refs/stash changed during the pull");
        }
        move_stash_ref(folder, stash.before.as_deref(), stash.after.as_deref())?;
    }
    let move_ref = |new: &str, old: &str| {
        let mut command = local(folder);
        command.args(["update-ref", "-m", "cmux seed pull: bring back from the machine"]);
        match &planned.head_ref {
            Some(name) => command.arg(name),
            None => command.args(["--no-deref", "HEAD"]),
        };
        checked(command.args([new, old])).map(drop)
    };
    let old = planned.head.clone().unwrap_or_default();
    let result = (|| -> anyhow::Result<()> {
        if let Some(head) = head {
            move_ref(head, &old).context("cannot move the branch")?;
        }
        if let (Some(tree), Some(lock)) = (staged, &lock)
            && let Err(error) = lock.replace(folder, tree)
        {
            if let Some(head) = head {
                let _ = move_ref(&old, head);
            }
            return Err(error.context("cannot stage the machine's changes"));
        }
        Ok(())
    })();
    if let Err(error) = result {
        if let Some(stash) = stash {
            move_stash_ref(folder, stash.after.as_deref(), stash.before.as_deref())
                .context("could not restore refs/stash after a failed Git update")?;
        }
        return Err(error);
    }
    Ok(())
}

/// git's `index.lock` of a working copy, held: no git command stages while
/// it is there. Dropped, it goes.
pub(crate) struct IndexLock {
    pub(crate) index: PathBuf,
    pub(crate) lock: PathBuf,
}

impl IndexLock {
    pub(crate) fn take(folder: &Path) -> anyhow::Result<Self> {
        let path = checked(local(folder).args([
            "rev-parse",
            "--path-format=absolute",
            "--git-path",
            "index",
        ]))?;
        let index = PathBuf::from(String::from_utf8_lossy(&path).trim_end_matches('\n'));
        let lock = index.with_extension("lock");
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o644)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&lock)
            .with_context(|| format!("another git process is using {}", lock.display()))?;
        Ok(Self { index, lock })
    }

    /// Writes the index of `tree` to a new file beside the index and renames
    /// it over the index while the lock is held.
    pub(crate) fn replace(&self, folder: &Path, tree: &str) -> anyhow::Result<()> {
        let fresh = self.index.with_extension(format!("cmux-seed-pull-{}", std::process::id()));
        let _ = std::fs::remove_file(&fresh);
        let written =
            checked(local(folder).env("GIT_INDEX_FILE", &fresh).arg("read-tree").arg(tree))
                .and_then(|_| {
                    std::fs::rename(&fresh, &self.index)
                        .with_context(|| format!("cannot write {}", self.index.display()))
                });
        if written.is_err() {
            let _ = std::fs::remove_file(&fresh);
        }
        written
    }
}

impl Drop for IndexLock {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.lock);
    }
}

/// Puts back what `transaction` changed after `error`. A file that changed
/// here during the pull is a conflict.
pub(crate) fn undone(
    transaction: Transaction,
    staging: &Staging,
    error: anyhow::Error,
) -> anyhow::Result<SeedPulled> {
    if let Err(left) = transaction.roll_back() {
        staging.keep.set(true);
        return Err(error.context(format!(
            "cmux could not put back {}; what it moved aside is in {}",
            left.join(", "),
            staging.path.display()
        )));
    }
    if let Some(changed) = error.downcast_ref::<place::Changed>() {
        return Ok(SeedPulled::Conflict(vec![changed.0.clone()], Vec::new()));
    }
    Err(error)
}

/// This pull's own folder in the repository's git folder, removed when the
/// pull ends unless it holds a file a failed pull could not put back.
pub(crate) struct Staging {
    pub(crate) path: PathBuf,
    pub(crate) files: std::cell::Cell<u64>,
    pub(crate) keep: std::cell::Cell<bool>,
}

impl Staging {
    pub(crate) fn make(git_dir: &Path) -> anyhow::Result<Self> {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_nanos());
        let path = git_dir.join(format!(".cmux-seed-pull-{}-{nanos}", std::process::id()));
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .with_context(|| format!("cannot make {}", path.display()))?;
        Ok(Self { path, files: std::cell::Cell::new(0), keep: std::cell::Cell::new(false) })
    }

    /// Copies `file` to a new file here as it reads it; the copy and the
    /// SHA-256 of what was read.
    pub(crate) fn copy(&self, file: &mut std::fs::File) -> anyhow::Result<(PathBuf, String)> {
        let number = self.files.get() + 1;
        self.files.set(number);
        let path = self.path.join(format!("here-{number}"));
        let mut out = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)?;
        let mut hasher = Sha256::new();
        let mut buffer = vec![0u8; 1 << 16];
        loop {
            let read = std::io::Read::read(file, &mut buffer)?;
            if read == 0 {
                break;
            }
            let chunk = buffer.get(..read).context("a read said it filled more than its buffer")?;
            hasher.update(chunk);
            out.write_all(chunk)?;
        }
        let digest: [u8; 32] = hasher.finalize().into();
        let sha256 = crate::sync_cli::base::hex_lower(&digest);
        Ok((path, sha256))
    }

    /// Writes `bytes` (a three-way merge) to a new file here with the tree's `mode`; its name here.
    pub(crate) fn put(&self, bytes: &[u8], mode: &str) -> anyhow::Result<String> {
        let number = self.files.get() + 1;
        self.files.set(number);
        let name = format!("merged-{number}");
        let mut out = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(self.path.join(&name))?;
        out.write_all(bytes)?;
        let bits = if mode == "100755" { 0o755 } else { 0o644 };
        out.set_permissions(std::fs::Permissions::from_mode(bits))?;
        out.sync_all()?;
        Ok(name)
    }

    /// Writes the blob `id` of the quarantine to a new file here with the
    /// tree's `mode` (0644 or 0755); its name here.
    pub(crate) fn stage(&self, quarantine: &Path, id: &str, mode: &str) -> anyhow::Result<String> {
        let number = self.files.get() + 1;
        self.files.set(number);
        let name = format!("file-{number}");
        let mut out = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(self.path.join(&name))?;
        let mut child = quarantine_git(quarantine)
            .args(["cat-file", "blob", id])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .context("cannot run git")?;
        let mut stdout = child.stdout.take().context("no stdout")?;
        let copied = std::io::copy(&mut stdout, &mut out);
        let status = child.wait()?;
        copied?;
        if !status.success() {
            bail!("the machine's blob {id} is missing");
        }
        let bits = if mode == "100755" { 0o755 } else { 0o644 };
        out.set_permissions(std::fs::Permissions::from_mode(bits))?;
        out.flush()?;
        out.sync_all()?;
        Ok(name)
    }
}

impl Drop for Staging {
    fn drop(&mut self) {
        if self.keep.get() || std::thread::panicking() {
            return;
        }
        let _ = std::fs::remove_dir_all(&self.path);
    }
}
