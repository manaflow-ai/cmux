use super::*;

/// 0600 upload, no symlink, folder made; `progress`: bytes read
/// (`cmux link seed push`).
pub fn upload(
    socket: &Path,
    local: &Path,
    target: &str,
    progress: &mut dyn FnMut(u64),
) -> anyhow::Result<()> {
    struct Counted<R> {
        inner: R,
        read: std::rc::Rc<std::cell::Cell<u64>>,
    }
    impl<R: std::io::Read> std::io::Read for Counted<R> {
        fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
            let read = self.inner.read(buffer)?;
            self.read.set(self.read.get() + read as u64);
            Ok(read)
        }
    }
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(local)
        .with_context(|| format!("cannot read {}", local.display()))?;
    if !file.metadata()?.is_file() {
        anyhow::bail!("{} is not a regular file", local.display());
    }
    let meta = file.metadata()?;
    let read = std::rc::Rc::new(std::cell::Cell::new(0));
    let mut reader = Counted { inner: file, read: read.clone() };
    let mut remote = Remote::connect_negotiated(socket)?;
    let (parent, _) = remote::split(target)?;
    remote.mkdir_all(parent)?;
    if upload_through_store(socket, &mut remote, local, &meta, parent, target, progress)? {
        return Ok(());
    }
    remote.write_with_progress(target, &mut reader, 0o600, &mut || progress(read.get()))?;
    Ok(())
}

/// [`upload`] via [`store`] (if configured and fetched): HTTPS blobs in parallel, fetched over
/// the data-centre network; the link's forwarder buffers parts whole, ~200 KB/s (DEV
/// 36050-cloud-multiplayer, 2026-11-13: 76 MB in 6 minutes). False: link writes, nothing
/// written yet. A fetch maybe still running fails it.
pub(crate) fn upload_through_store(
    socket: &Path,
    remote: &mut Remote,
    local: &Path,
    meta: &std::fs::Metadata,
    folder: &str,
    target: &str,
    progress: &mut dyn FnMut(u64),
) -> anyhow::Result<bool> {
    if meta.len() < STORE_MIN_BYTES || !store::usable(store::fetch_served(socket) == Some(true)) {
        return Ok(false);
    }
    let mut file = LocalFile::listed(local, meta);
    file.permissions = 0o600;
    let pending = store::Pending {
        target: target.to_string(),
        sha256: hash(&file)?,
        size: meta.len(),
        file: &file,
    };
    match store::send(remote, folder, std::slice::from_ref(&pending), progress) {
        Ok(sent) => Ok(sent.written.contains_key(target)),
        Err(error) if error.is::<store::Unsettled>() || error.is::<store::Superseded>() => {
            Err(error)
        }
        Err(error) => {
            eprintln!("{}", json!({"store": {"used": false, "error": format!("{error:#}")}}));
            Ok(false)
        }
    }
}

/// One-time copy of a folder to `target` ([`super::super::access_cli`] upload; no record kept):
/// regular files `keep` takes (relative path, git-or-not), no symlinks, small files in
/// parallel then big ones; `progress` hears each write and part. Files behind a machine
/// symlink are left out; folders `enter` refuses are never listed (maybe unreadable here).
/// Answers files written and left out.
pub fn copy_folder_with_progress(
    socket: &Path,
    local: &Path,
    identity: (u64, u64),
    target: &str,
    enter: &(dyn Fn(&str) -> bool + Sync),
    keep: &dyn Fn(&str, bool) -> bool,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<(u64, u64)> {
    // `local` is canonical, `identity` its dev/inode: a swap is refused.
    let unmoved = || {
        use std::os::unix::fs::MetadataExt as _;
        std::fs::canonicalize(local).is_ok_and(|now| now == local)
            && std::fs::symlink_metadata(local)
                .is_ok_and(|meta| meta.is_dir() && (meta.dev(), meta.ino()) == identity)
    };
    if !unmoved() {
        anyhow::bail!("{} changed after it was checked; nothing of it was sent", local.display());
    }
    let mut set = local::collect_files(local, enter)?;
    if !unmoved() {
        anyhow::bail!("{} changed while it was listed; nothing of it was sent", local.display());
    }
    let git = set.git;
    let before = set.files.len();
    set.files.retain(|relative, _| keep(relative, git));
    let count = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
    // All skips count: named (outward link, special file, bad name), unnamed,
    // `keep` refusals, symlinks.
    let mut skipped = set
        .skips
        .total()
        .saturating_add(set.skipped)
        .saturating_add(count(before.saturating_sub(set.files.len())))
        .saturating_add(count(set.links.len()));
    let mut remote = Remote::connect_negotiated(socket)?;
    remote.mkdir_all(target)?;
    let (mut made, mut seen) = (BTreeSet::new(), BTreeMap::new());
    let (mut small, mut alone) = (Vec::new(), Vec::new());
    for (relative, file) in set.files {
        // Each file's checks are round trips too: the app's idle deadline hears them.
        progress();
        // Rechecked per file; a swap stops the copy.
        if !unmoved() {
            anyhow::bail!("{} changed while it was sent; the rest was not sent", local.display());
        }
        // Walked without following symlinks and held: a swap reads nothing outside ([`open`]).
        let checked =
            if local::below(&relative) { place::open_beneath(local, &relative).ok() } else { None };
        let Some((_, found, root)) = checked else {
            skipped = skipped.saturating_add(1);
            continue;
        };
        if root != identity {
            anyhow::bail!("{} changed while it was sent; the rest was not sent", local.display());
        }
        let file = LocalFile {
            source: Source::Checked(local::Checked {
                root: local.to_path_buf(),
                relative: relative.clone(),
                root_identity: identity,
                identity: found,
            }),
            permissions: file.permissions,
            id: None,
        };
        let at = format!("{target}/{relative}");
        let (parent, _) = remote::split(&at)?;
        if through_link(&mut remote, target, parent, &mut seen)? {
            skipped = skipped.saturating_add(1);
            continue;
        }
        if made.insert(parent.to_string()) {
            remote.mkdir_all(parent)?;
        }
        let bytes = size(&file)?;
        let job = Job { relative, target: at, file, sha256: String::new(), bytes, found: None };
        if bytes > ALONE_BYTES { alone.push(job) } else { small.push(job) }
    }
    let mut written = 0u64;
    let mut landed = |result: anyhow::Result<String>| -> anyhow::Result<()> {
        match result {
            Ok(_) => written = written.saturating_add(1),
            Err(error) if error.is::<LinkInTheWay>() => skipped = skipped.saturating_add(1),
            Err(error) => return Err(error),
        }
        Ok(())
    };
    let changed = || anyhow::anyhow!("{} changed while it was sent", local.display());
    if !unmoved() {
        return Err(changed());
    }
    // Writes and gaps keep the idle deadline alive.
    let beat = std::cell::RefCell::new(&mut *progress);
    let mut quiet = || (*beat.borrow_mut())();
    write_parallel_heard(
        socket,
        target,
        small,
        connections(),
        &mut |_, result| {
            let landed = landed(result);
            (*beat.borrow_mut())();
            // Each write landing checks the folder again, stopping the rest.
            if landed.is_ok() && !unmoved() {
                return Err(changed());
            }
            landed
        },
        Some((QUIET_AT_MOST, &mut quiet)),
    )?;
    for job in alone {
        if !unmoved() {
            anyhow::bail!("{} changed while it was sent; the rest was not sent", local.display());
        }
        let (parent, _) = remote::split(&job.target)?;
        let result = if through_link(&mut remote, target, parent, &mut seen)? {
            Err(LinkInTheWay.into())
        } else {
            write_with_progress(&mut remote, &job.target, &job.file, progress)
        };
        landed(result)?;
    }
    Ok((written, skipped))
}
