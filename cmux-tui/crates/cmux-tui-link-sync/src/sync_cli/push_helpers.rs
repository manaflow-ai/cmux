use super::*;

/// Source root gone pre-listing; remote kept for restore/re-point.
pub(crate) const SOURCE_FOLDER_MISSING: &str = "source_folder_missing";

#[derive(Debug)]
pub(crate) struct SourceFolderMissing(pub(crate) PathBuf);

/// The [`SOURCE_FOLDER_MISSING`] refusal for `local`, as a push of a deleted folder answers it.
pub fn source_folder_missing(local: &Path) -> anyhow::Error {
    SourceFolderMissing(local.to_owned()).into()
}

impl std::fmt::Display for SourceFolderMissing {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "The source folder {} is missing. Restore it locally or re-point the chat. The Cloud copy is still intact",
            self.0.display()
        )
    }
}

impl std::error::Error for SourceFolderMissing {}

/// RFD 0206 option 3: the pair's seed record says the Cloud copy is the source
/// (`cmux link seed promote`), so a push from this Mac refuses before it dials.
pub const SEED_PROMOTED: &str = "seed.promoted";

#[derive(Debug)]
pub(crate) struct SeedPromoted(pub(crate) PathBuf);

/// The [`SEED_PROMOTED`] refusal for `local`.
pub fn promoted_error(local: &Path) -> anyhow::Error {
    SeedPromoted(local.to_owned()).into()
}

impl std::fmt::Display for SeedPromoted {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "The Cloud copy of {} is now the source. Bring it back to a new folder, or push this folder to a new machine folder.",
            self.0.display()
        )
    }
}

impl std::error::Error for SeedPromoted {}

/// Store fetch of `deferred` ([`store::send`]): `store` summary and what was written
/// (`None`: failed or too small); rest via [`finish_deferred`].
pub(crate) fn send_through_store(
    remote: &mut Remote,
    remote_root: &str,
    deferred: &[Job],
    base: Progress,
    progress: &mut Option<&mut dyn FnMut(Progress)>,
    cut: &mut roots::Chunks,
) -> anyhow::Result<(serde_json::Value, Option<BTreeMap<String, String>>)> {
    let total: u64 = deferred.iter().map(|job| job.bytes).sum();
    if total < STORE_MIN_BYTES {
        // A store round trip costs more than these bytes over the link.
        return Ok((json!({"used": false, "reason": "small"}), None));
    }
    let pending: Vec<store::Pending<'_>> = deferred
        .iter()
        .map(|job| store::Pending {
            target: job.target.clone(),
            file: &job.file,
            sha256: job.sha256.clone(),
            size: job.bytes,
        })
        .collect();
    let sent = if pending.is_empty() {
        Ok(store::Sent::default())
    } else {
        store::send(remote, remote_root, &pending, &mut |bytes| {
            if let Some(report) = progress.as_mut() {
                report(Progress { bytes_done: base.bytes_done + bytes, ..base });
            }
        })
    };
    // The machine may still be writing: nothing goes over the link now.
    let sent = match sent {
        Err(error) if error.is::<store::Unsettled>() || error.is::<store::Superseded>() => {
            return Err(error);
        }
        other => other,
    };
    Ok(match sent {
        Ok(mut sent) => {
            cut.append(&mut sent.chunks);
            (
                json!({"used": true, "uploaded_bytes": sent.uploaded, "reused_bytes": sent.reused,
                       "fetched_files": sent.written.len()}),
                Some(sent.written),
            )
        }
        Err(error) => (json!({"used": false, "error": format!("{error:#}")}), None),
    })
}

/// Below this, store round trips cost more than the bytes.
pub(crate) const STORE_MIN_BYTES: u64 = 1024 * 1024;

/// What becomes of one write: recorded, or skipped for a symlink in its way.
pub(crate) type Landed<'a> =
    dyn FnMut(Job, anyhow::Result<String>, &mut Remote) -> anyhow::Result<()> + 'a;

/// Records deferred files: store revision from `written`, else a link write
/// (all when `None`).
pub(crate) fn finish_deferred(
    remote: &mut Remote,
    remote_root: &str,
    deferred: Vec<Job>,
    written: Option<&BTreeMap<String, String>>,
    mut part: serde_json::Value,
    landed: &mut Landed<'_>,
) -> anyhow::Result<serde_json::Value> {
    let mut direct = 0u64;
    let mut seen = BTreeMap::new();
    for job in deferred {
        let result = match written.and_then(|written| written.get(&job.target)).cloned() {
            Some(revision) => Ok(revision),
            None => {
                direct += 1;
                write_checked(remote, &mut seen, remote_root, &job)
            }
        };
        landed(job, result, remote)?;
    }
    part.set("direct_files", json!(direct));
    Ok(part)
}

/// Keeps the blobs and the snapshot of a push that left `next`.
pub(crate) fn snapshot_push(
    local: &Path,
    remote_root: &str,
    next: &Manifest,
    files: &BTreeMap<String, LocalFile>,
    git: bool,
) {
    let Ok(root) = place::Dir::open(local) else { return };
    for (relative, pushed) in &next.files {
        if history::is_worktree_path(relative)
            && matches!(files.get(relative).map(|file| &file.source), Some(Source::File(_)))
            && history::blob(&pushed.sha256).is_none()
        {
            history::keep_blob(&root, relative, &pushed.sha256);
        }
    }
    let git = if git { history::git_now(local) } else { None };
    // A push changes nothing here: nothing it records is ever put back.
    let _ = history::record(
        local,
        remote_root,
        "push",
        history::paths_of(next),
        git,
        None,
        history::Changed::default(),
    );
}

/// Mid-push manifest: written files plus earlier records of unreached ones, so a
/// cut push resumes skipping matches. Git state waits for the end.
pub(crate) fn save_partway(
    remote: &mut Remote,
    manifest_path: &str,
    previous: &Manifest,
    next: &Manifest,
    listed: &BTreeMap<String, LocalFile>,
) -> anyhow::Result<()> {
    let mut files: BTreeMap<String, Pushed> = previous
        .files
        .iter()
        .filter(|(relative, _)| listed.contains_key(*relative))
        .map(|(relative, pushed)| (relative.clone(), pushed.clone()))
        .collect();
    files.extend(next.files.iter().map(|(relative, pushed)| (relative.clone(), pushed.clone())));
    let partway = Manifest {
        version: 1,
        files,
        git: previous.git.clone(),
        links: previous.links.clone(),
        projected: false,
        repos: previous.repos.clone(),
    };
    let bytes = serde_json::to_vec(&partway)?;
    remote
        .write(manifest_path, &mut bytes.as_slice(), 0o600)
        .context("cannot save the sync manifest")?;
    Ok(())
}

/// What [`LinkSync::place`] did with one symlink.
pub(crate) enum Placed {
    Made,
    /// The machine already has it with this text.
    Already,
    Skipped(skips::Why),
}

/// Push symlinks via `fs-symlink-v1`; without it, all skip with why.
#[derive(Default)]
pub(crate) struct LinkSync {
    pub(crate) unsupported: bool,
}

impl LinkSync {
    /// Whether the machine's entry at `target` is a symlink with `text`.
    pub(crate) fn ours(
        &mut self,
        remote: &mut Remote,
        target: &str,
        text: &str,
    ) -> anyhow::Result<bool> {
        if self.unsupported || remote.kind(target)?.as_deref() != Some("symlink") {
            return Ok(false);
        }
        match remote.readlink(target) {
            Ok(found) => Ok(found.as_deref() == Some(text)),
            Err(error) if is_refusal(&error) => {
                self.unsupported |= remote::lacks_symlinks(&error);
                Ok(false)
            }
            Err(error) => Err(error),
        }
    }

    /// Makes symlink unless present; machine's own entry stays.
    pub(crate) fn place(
        &mut self,
        remote: &mut Remote,
        target: &str,
        text: &str,
    ) -> anyhow::Result<Placed> {
        if self.unsupported {
            return Ok(Placed::Skipped(skips::Why::SymlinkUnsupported));
        }
        match remote.kind(target)?.as_deref() {
            None => {}
            Some("symlink") if self.ours(remote, target, text)? => return Ok(Placed::Already),
            // A folder that became a symlink here leaves an empty one.
            Some("dir") if remote.list(target)?.is_some_and(|entries| entries.is_empty()) => {
                remote.delete(&[target.to_string()])?;
            }
            _ if self.unsupported => return Ok(Placed::Skipped(skips::Why::SymlinkUnsupported)),
            _ => return Ok(Placed::Skipped(skips::Why::SymlinkTaken)),
        }
        let (parent, _) = remote::split(target)?;
        remote.mkdir_all(parent)?;
        match remote.symlink(target, text) {
            Ok(()) => Ok(Placed::Made),
            Err(error) if remote::refusal_code(&error) == Some("fs.exists") => {
                Ok(Placed::Skipped(skips::Why::SymlinkTaken))
            }
            // The daemon follows the text through the machine's own links.
            Err(error) if remote::refusal_code(&error) == Some("fs.permission_denied") => {
                Ok(Placed::Skipped(skips::Why::SymlinkOutside))
            }
            Err(error) if remote::refusal_code(&error) == Some("params.invalid") => {
                Ok(Placed::Skipped(skips::Why::SymlinkBroken))
            }
            Err(error) if is_refusal(&error) => {
                self.unsupported |= remote::lacks_symlinks(&error);
                Ok(Placed::Skipped(skips::Why::SymlinkUnsupported))
            }
            Err(error) => Err(error),
        }
    }
}

/// Removes an empty folder in the way, fails on a full one; a symlink is
/// [`LinkInTheWay`].
pub(crate) fn write_with_progress(
    remote: &mut Remote,
    target: &str,
    file: &LocalFile,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<String> {
    // Fresh stat, not a listing: a new symlink must stop it.
    let found = remote.kind(target)?;
    write_found(remote, target, found.as_deref(), file, progress)
}

/// [`write_with_progress`] with `target` known: fresh `fs.stat`, or the listing
/// under no-follow.
pub(crate) fn write_found(
    remote: &mut Remote,
    target: &str,
    found: Option<&str>,
    file: &LocalFile,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<String> {
    // Recheck listed folders: never delete a swapped-in symlink.
    let fresh = match found {
        Some("dir") if remote.no_follow() => remote.kind(target)?,
        found => found.map(str::to_string),
    };
    match fresh.as_deref() {
        Some("dir") if remote.list(target)?.is_some_and(|entries| entries.is_empty()) => {
            remote.delete(&[target.to_string()])?;
        }
        Some("symlink") => return Err(LinkInTheWay.into()),
        _ => {}
    }
    let mut reader = open(file)?;
    match remote.write_with_progress(target, &mut reader, file.permissions, progress) {
        Err(error) if remote::refusal_code(&error) == Some(remote::SYMLINK_IN_PATH) => {
            Err(LinkInTheWay.into())
        }
        written => written,
    }
}

/// Whether `parent` passes a machine symlink (cached in `seen`).
pub(crate) fn through_link(
    remote: &mut Remote,
    remote_root: &str,
    parent: &str,
    seen: &mut BTreeMap<String, bool>,
) -> anyhow::Result<bool> {
    let Some(below) = parent.strip_prefix(remote_root) else { return Ok(false) };
    let mut folder = remote_root.to_string();
    for name in below.split('/').filter(|name| !name.is_empty()) {
        folder.push('/');
        folder.push_str(name);
        let is_link = match seen.get(&folder) {
            Some(is_link) => *is_link,
            None => {
                let kind = remote.kind(&folder)?;
                let is_link = kind.as_deref() == Some("symlink");
                seen.insert(folder.clone(), is_link);
                if kind.is_none() {
                    return Ok(false);
                }
                is_link
            }
        };
        if is_link {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Symlink at target; never followed.
#[derive(Debug)]
pub(crate) struct LinkInTheWay;

impl std::fmt::Display for LinkInTheWay {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a symlink is at that path on the machine")
    }
}

impl std::error::Error for LinkInTheWay {}

/// A relative path of plain names: no empty, `.` or `..` part.
pub(crate) fn plain_relative(relative: &str) -> bool {
    !relative.is_empty() && relative.split('/').all(|name| !matches!(name, "" | "." | ".."))
}

/// Folder listings of the machine, fetched once per folder.
#[derive(Default)]
pub(crate) struct Listings(BTreeMap<String, Listed>);

/// What one folder's listing gave.
pub(crate) enum Listed {
    /// Its entries; None when the folder is missing.
    Entries(Option<BTreeMap<String, RemoteEntry>>),
    /// `fs.too_large`: `fs.stat` each target.
    TooLarge,
}

impl Listings {
    /// None if missing or not a file.
    pub(crate) fn revision(
        &mut self,
        remote: &mut Remote,
        target: &str,
    ) -> anyhow::Result<Option<String>> {
        Ok(self
            .entry(remote, target)?
            .filter(|entry| entry.kind == "file")
            .and_then(|entry| entry.revision))
    }

    /// Entry kind; None if missing.
    pub(crate) fn kind(
        &mut self,
        remote: &mut Remote,
        target: &str,
    ) -> anyhow::Result<Option<String>> {
        Ok(self.entry(remote, target)?.map(|entry| entry.kind))
    }

    pub(crate) fn entry(
        &mut self,
        remote: &mut Remote,
        target: &str,
    ) -> anyhow::Result<Option<RemoteEntry>> {
        let (parent, name) = remote::split(target)?;
        if !self.0.contains_key(parent) {
            let listed = match remote.list(parent) {
                Ok(entries) => Listed::Entries(entries),
                Err(error) if remote::refusal_code(&error) == Some("fs.too_large") => {
                    Listed::TooLarge
                }
                Err(error) => return Err(error),
            };
            self.0.insert(parent.to_string(), listed);
        }
        match self.0.get(parent) {
            Some(Listed::Entries(entries)) => {
                Ok(entries.as_ref().and_then(|entries| entries.get(name)).cloned())
            }
            Some(Listed::TooLarge) => Ok(remote.stat(target)?.map(|stat| {
                let text = |key: &str| stat.get(key).and_then(serde_json::Value::as_str);
                RemoteEntry {
                    kind: text("kind").unwrap_or_default().to_string(),
                    revision: text("revision").map(str::to_string),
                }
            })),
            None => Ok(None),
        }
    }

    pub(crate) fn clear(&mut self) {
        self.0.clear();
    }
}

/// No symlink follow, no FIFO block; regular files only.
pub(crate) fn open(file: &LocalFile) -> anyhow::Result<Box<dyn std::io::Read>> {
    Ok(match &file.source {
        Source::File(path) => Box::new(local::open_listed(path, file.id)?),
        Source::Checked(checked) => {
            let (opened, identity, root) = place::open_beneath(&checked.root, &checked.relative)?;
            if identity != checked.identity || root != checked.root_identity {
                anyhow::bail!(
                    "{} in {} changed after it was checked",
                    checked.relative,
                    checked.root.display()
                );
            }
            Box::new(opened)
        }
        Source::Bytes(bytes) => Box::new(std::io::Cursor::new(bytes.clone())),
    })
}

/// A push whose new files need more room than the machine has left.
#[derive(Debug)]
pub struct TooBig {
    pub(crate) needed: u64,
    pub(crate) free: u64,
}

impl std::fmt::Display for TooBig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "The folder needs {} on the Cloud machine, which has {} free",
            bytes_text(self.needed),
            bytes_text(self.free)
        )
    }
}

impl std::error::Error for TooBig {}

/// Files and bytes a chat copy of `local` sends (as `push_inner` lists): past limits the
/// first pass sans `.git`, `--allow-large` whole; capped at [`size_cap`], no reopen
/// (`link start-chat preflight`, seed refusal).
pub fn copy_estimate(local: &Path) -> anyhow::Result<(u64, u64)> {
    let local =
        std::fs::canonicalize(local).with_context(|| format!("cannot open {}", local.display()))?;
    let cap = (!size_cap::allowed(&local)).then(size_cap::Cap::new);
    let set = local::collect(&local, local::Rules::Copy, cap)?;
    let files = u64::try_from(set.files.len()).unwrap_or(u64::MAX);
    // Capped or `--allow-large`: summed per file.
    let bytes = match &set.cap {
        Some(cap) => cap.bytes(),
        None => set.files.values().map(|file| size(file).unwrap_or(0)).fold(0, u64::saturating_add),
    };
    Ok((files, bytes))
}

/// "1 file", "36,796 files".
pub fn files_text(files: u64) -> String {
    let digits = files.to_string();
    let mut grouped = String::with_capacity(digits.len().saturating_add(digits.len() / 3));
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && digits.len().saturating_sub(index) % 3 == 0 {
            grouped.push(',');
        }
        grouped.push(digit);
    }
    if files == 1 { "1 file".to_string() } else { format!("{grouped} files") }
}

/// Finder decimal: "12 kB", "12.8 GB".
pub fn bytes_text(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["kB", "MB", "GB", "TB", "PB"];
    if bytes < 1000 {
        return format!("{bytes} bytes");
    }
    // Tenths of the unit, rounded: exact in integers up to u64::MAX.
    let mut scaled = bytes;
    let mut unit = 0;
    while scaled >= 999_950 && unit < UNITS.len().saturating_sub(1) {
        scaled /= 1000;
        unit = unit.saturating_add(1);
    }
    let tenths = scaled.saturating_add(50) / 100;
    let (whole, tenth) = (tenths / 10, tenths % 10);
    let name = UNITS.get(unit).copied().unwrap_or("PB");
    if tenth == 0 { format!("{whole} {name}") } else { format!("{whole}.{tenth} {name}") }
}

pub(crate) fn size(file: &LocalFile) -> anyhow::Result<u64> {
    Ok(match &file.source {
        Source::File(path) => local::open_listed(path, file.id)?.metadata()?.len(),
        Source::Checked(checked) => {
            place::open_beneath(&checked.root, &checked.relative)?.0.metadata()?.len()
        }
        Source::Bytes(bytes) => bytes.len() as u64,
    })
}

/// `file`'s SHA-256 and the bytes it was read from, from one read of it.
pub(crate) fn hash_sized(file: &LocalFile) -> anyhow::Result<(String, u64)> {
    if let Source::Bytes(raw) = &file.source {
        return Ok((base::hex_lower(&Sha256::digest(raw)), raw.len() as u64));
    }
    thread_local! {
        static HASH_BUF: std::cell::RefCell<Vec<u8>> = const { std::cell::RefCell::new(Vec::new()) };
    }
    let mut hasher = Sha256::new();
    let mut reader = open(file)?;
    let mut bytes = 0u64;
    HASH_BUF.with(|cell| -> std::io::Result<()> {
        let mut buffer = cell.borrow_mut();
        if buffer.is_empty() {
            buffer.resize(256 * 1024, 0);
        }
        loop {
            let read = reader.read(&mut buffer)?;
            if read == 0 {
                break;
            }
            bytes = bytes.saturating_add(read as u64);
            if let Some(chunk) = buffer.get(..read) {
                hasher.update(chunk);
            }
        }
        Ok(())
    })?;
    Ok((base::hex_lower(&hasher.finalize()), bytes))
}

pub(crate) fn hash(file: &LocalFile) -> anyhow::Result<String> {
    hash_sized(file).map(|(sha256, _)| sha256)
}
