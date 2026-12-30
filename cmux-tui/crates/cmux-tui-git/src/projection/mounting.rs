//! Projection mount, attach, extend, and head-only lifecycle.

use super::*;

pub(super) fn allow_redial(state: &Path, name: &str) -> Result<(), Refusal> {
    if cmux_projection::state::read(state).is_some_and(|record| record.detached.is_some()) {
        return Err((
            "projection.detached",
            format!("projection {name} was removed from its chat"),
        ));
    }
    Ok(())
}

/// Reads the dial's manifest and mounts it (or finds the mount it attaches to again).
pub(super) fn attach(
    first: &str,
    reader: &mut impl Read,
    roots: &[PathBuf],
) -> Result<(Arc<Projected>, Value), Refusal> {
    let line: ServeLine = serde_json::from_str(first)
        .map_err(|error| ("projection.params_invalid", format!("bad request: {error}")))?;
    if line.cmd != SERVE {
        return Err(("projection.params_invalid", "not projection.serve".into()));
    }
    if !valid_name(&line.name) {
        return Err(("projection.params_invalid", "a name is 1-64 letters, digits, - or _".into()));
    }
    if line.manifest_bytes > MAX_MANIFEST_BYTES {
        return Err(("projection.too_large", "the manifest is too large".into()));
    }
    let at = mount_point(&line.at, roots)?;
    let mut encoded = Vec::new();
    reader
        .take(line.manifest_bytes)
        .read_to_end(&mut encoded)
        .map_err(|error| ("projection.io", format!("reading the manifest: {error}")))?;
    if encoded.len() as u64 != line.manifest_bytes {
        return Err(("projection.io", "the dial ended inside the manifest".into()));
    }
    let state = state_of(&line.name)?;
    let started = std::time::Instant::now();
    let digest = fnv(&encoded);
    let table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    let existing = table.get(&line.name).cloned();
    // A timed-out detach keeps the old overlay until its admitted edits drain. A redial
    // may supply those edits' missing bytes, but a serve/extend must not replace their state.
    #[cfg(target_os = "linux")]
    if line.extend || (!line.redial && !encoded.is_empty()) {
        allow_replacement(existing.as_ref(), &line.name)?;
    }
    if line.extend {
        drop(table);
        let (extended, data) = extend(&line.name, &at, &encoded, existing, started)?;
        // The old mount can finish extending after detach or replacement. Only a live mount
        // can refresh its record, under the same lock that removes it.
        let table = projections().lock().unwrap_or_else(PoisonError::into_inner);
        if !table.get(&line.name).is_some_and(|current| Arc::ptr_eq(current, &extended)) {
            return Err((
                "projection.unknown",
                format!("projection {} changed during extend", line.name),
            ));
        }
        attached_in(&state, &at);
        return Ok((extended, data));
    }
    // An existing server redials without a manifest. Only a new explicit serve may add back a
    // detached folder. Check alongside detach's table update, before offering a manifest retry.
    if line.redial || encoded.is_empty() {
        allow_redial(&state, &line.name)?;
    }
    let existing = existing.filter(|projected| projected.at == at);
    if let Some(projected) = existing.filter(|projected| {
        (encoded.is_empty() || projected.digest.load(Ordering::Relaxed) == digest)
            && projected.read_only == line.read_only
    }) {
        attached_in(&state, &at);
        drop(table);
        // The Mac is back: a bulk copy its absence stopped goes on from where it stopped, instead
        // of leaving the folder half synced until the next mount.
        #[cfg(target_os = "linux")]
        if bulk_copy_enabled(std::env::var_os("CMUX_PROJECTION_BULK_COPY").as_deref())
            && projected.overlay.bulk_resume_after_away()
        {
            spawn_bulk_copy(projected.overlay.clone(), line.name);
        }
        let data = json!({"at": at, "attached": true, "read_only": projected.read_only});
        return Ok((projected.clone(), with_pins(data, &projected)));
    }
    drop(table);
    let mut from_store = None;
    let (manifest, digest) = if encoded.is_empty() {
        // Not mounted here (a resume, a daemon restart): the stored revision, when the Mac named one.
        let Some(revision) = &line.revision else {
            return Err(("projection.unknown", format!("no projection {} here", line.name)));
        };
        let manifest = fetch_revision(revision)?;
        from_store = Some(u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX));
        (manifest, fnv(revision.root.as_bytes()))
    } else {
        let manifest = cmux_projection::manifest::Manifest::decode(&encoded)
            .map_err(|error| ("projection.params_invalid", format!("bad manifest: {error:#}")))?;
        (manifest, digest)
    };
    let (files, bytes) = manifest.totals();
    let entries = manifest.len();
    // The upper layer and the cache: this daemon's own state, beside the folder roots, never in them.
    let projected = mount(&line, manifest, &state, &at, digest)?;
    if let (Some(dir), Some(home)) = (state.parent(), std::env::var_os("HOME"))
        && let Err(error) = git_stat::keep(dir, Path::new(&home), &at)
    {
        eprintln!("cmux-tui: projection {}: git settings: {error}", line.name);
    }
    let data = json!({
        "at": at,
        "entries": entries,
        "files": files,
        "bytes": bytes,
        "mount_ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
        "revision_ms": from_store,
        "read_only": projected.read_only,
    });
    Ok((projected.clone(), with_pins(data, &projected)))
}

/// A mount's answer `data` with its pins' status added (module docs).
pub(super) fn with_pins(mut data: Value, projected: &Projected) -> Value {
    if let (Some(fields), Some(Value::Object(status))) =
        (data.as_object_mut(), projected.pins().map(pin_status))
    {
        fields.extend(status);
    }
    data
}

#[cfg(target_os = "linux")]
pub(super) fn allow_replacement(
    existing: Option<&Arc<Projected>>,
    name: &str,
) -> Result<(), Refusal> {
    if existing.is_some_and(|projected| projected.overlay.is_sealed()) {
        return Err((
            "projection.busy",
            format!("projection {name} is detaching; finish detach before serving it again"),
        ));
    }
    Ok(())
}

/// `projection-extend-v1`: the mount of `name` at `at` takes the full manifest `encoded` in place
/// of the one it mounted, and its sync barrier (held at the head by a `"head": true` dial) opens.
#[cfg(target_os = "linux")]
pub(super) fn extend(
    name: &str,
    at: &Path,
    encoded: &[u8],
    existing: Option<Arc<Projected>>,
    started: std::time::Instant,
) -> Result<(Arc<Projected>, Value), Refusal> {
    let projected = existing
        .filter(|projected| projected.at == at)
        .ok_or_else(|| ("projection.unknown", format!("no projection {name} here to extend")))?;
    if encoded.is_empty() {
        return Err(("projection.params_invalid", "an extend carries the full manifest".into()));
    }
    let digest = fnv(encoded);
    if projected.digest.load(Ordering::Relaxed) == digest {
        // The same manifest again (a dial that retried): nothing to swap, the barrier may still wait.
        open_barrier(&projected)?;
        return Ok((projected, json!({"at": at, "extended": true, "added": 0})));
    }
    let full = cmux_projection::manifest::Manifest::decode(encoded)
        .map_err(|error| ("projection.params_invalid", format!("bad manifest: {error:#}")))?;
    let (files, bytes) = full.totals();
    let entries = full.len();
    let extended = projected.overlay.extend(Arc::new(full)).map_err(|error| match error {
        cmux_projection::lower::ExtendError::NotSuperset { .. } => {
            ("projection.extend_not_superset", error.to_string())
        }
        cmux_projection::lower::ExtendError::Done => ("projection.extend_done", error.to_string()),
    })?;
    projected.digest.store(digest, Ordering::Relaxed);
    *projected.ext.lock().unwrap_or_else(PoisonError::into_inner) = Some(extended.ext.clone());
    if let Some(mounted) = projected.mounted.lock().unwrap_or_else(PoisonError::into_inner).as_ref()
    {
        mounted.forget_inodes(&extended.changed);
    }
    open_barrier(&projected)?;
    let data = json!({
        "at": at,
        "extended": true,
        "entries": entries,
        "files": files,
        "bytes": bytes,
        "added": extended.added,
        "extend_ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
    });
    Ok((projected, data))
}

#[cfg(not(target_os = "linux"))]
pub(super) fn extend(
    _name: &str,
    _at: &Path,
    _encoded: &[u8],
    _existing: Option<Arc<Projected>>,
    _started: std::time::Instant,
) -> Result<(Arc<Projected>, Value), Refusal> {
    Err(("projection.unavailable", "projected folders mount on Linux only".into()))
}

/// The head manifest's files, by path from the folder: the sync barrier's ledger lines
/// (`cmux_git::sync_barrier::ledger_holds`) for a read of one of them, which the mount answers
/// before the extend (Read README.md in a folder whose whole listing still comes: it waited the
/// hook's 30 s and was refused). Files only: a folder's line would claim all of it, and a link's
/// target may be outside the head.
#[cfg(target_os = "linux")]
pub(super) fn head_files(manifest: &cmux_projection::manifest::Manifest) -> Vec<String> {
    use cmux_projection::manifest::Kind;
    // `"/"` marks the root directory's immediate entries as present in the head mount, so shallow
    // root listings (`LS`, `Glob("*")`) and root file reads go ahead immediately while deeper
    // subtrees still wait for the full extend.
    let mut lines = vec![String::from("/")];
    lines.extend(
        (1..u32::try_from(manifest.len()).unwrap_or(u32::MAX))
            .filter(|index| manifest.entry(*index).is_some_and(|entry| entry.kind == Kind::File))
            .map(|index| manifest.path_of(index)),
    );
    lines
}

/// Marks the folder's sync barrier ready, when a `"head": true` dial left it held at the head.
#[cfg(target_os = "linux")]
pub(super) fn open_barrier(projected: &Projected) -> Result<(), Refusal> {
    let held = projected.barrier.lock().unwrap_or_else(PoisonError::into_inner).take();
    match held {
        Some(barrier) => barrier
            .complete()
            .map_err(|error| ("projection.io", format!("marking the folder ready: {error}"))),
        // A head that already ended at its head ([`end_at_head`]): the whole folder is in now, so
        // its note goes.
        None if cmux_git::sync_barrier::partial(&projected.at).is_some() => {
            whole_again(&projected.at)
        }
        None => Ok(()),
    }
}

/// Marks `at` whole with a sync of its own, which takes an ended head's note away
/// (`Sync::complete`). A reader's probe holds the marker for a moment, so a busy marker is tried
/// again for a short while.
#[cfg(target_os = "linux")]
pub(super) fn whole_again(at: &Path) -> Result<(), Refusal> {
    let until = std::time::Instant::now()
        .checked_add(std::time::Duration::from_secs(2))
        .unwrap_or_else(std::time::Instant::now);
    loop {
        match BarrierSync::begin(at) {
            Ok(sync) => {
                return sync.complete().map_err(|error| {
                    ("projection.io", format!("marking the folder whole: {error}"))
                });
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    && std::time::Instant::now() < until =>
            {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            Err(error) => {
                return Err(("projection.io", format!("marking the folder whole: {error}")));
            }
        }
    }
}

/// [`HEAD_ONLY`] of projection `line.name`, mounted here (module docs).
pub(super) fn head_only(line: &WayBackLine) -> Result<Value, Refusal> {
    let projected =
        projections().lock().unwrap_or_else(PoisonError::into_inner).get(&line.name).cloned();
    let Some(projected) = projected else {
        return Err((
            "projection.unknown",
            format!("projection {} is not mounted here", line.name),
        ));
    };
    let reason = line.reason.as_deref().map(str::trim).filter(|reason| !reason.is_empty());
    let reason = reason.unwrap_or("the Mac could not send the whole folder's listing");
    Ok(json!({"ended": end_at_head(&line.name, &projected, reason)?}))
}

/// Ends a head mount's barrier at its head: the folder reads ready with `reason` as its note
/// (`cmux_git::sync_barrier::partial`), and the agents working there are told once. False when no
/// head is held (never one, or the extend or an earlier end took it).
#[cfg(target_os = "linux")]
pub(super) fn end_at_head(
    name: &str,
    projected: &Projected,
    reason: &str,
) -> Result<bool, Refusal> {
    let held = projected.barrier.lock().unwrap_or_else(PoisonError::into_inner).take();
    let Some(barrier) = held else { return Ok(false) };
    barrier
        .complete_partial(reason)
        .map_err(|error| ("projection.io", format!("ending the folder at its head: {error}")))?;
    eprintln!(
        "cmux-tui: projection {name}: the whole folder will not come ({reason}); going on with its head"
    );
    let (title, body) = head_only_notice(&projected.at, reason);
    let started = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis());
    if let Some(teller) = away_teller().get() {
        let prompt_id = format!("projection-head-only-{name}-{started}");
        teller(&projected.at, None, &prompt_id, &title, &away_prompt(&title, &body));
    }
    Ok(true)
}

#[cfg(not(target_os = "linux"))]
pub(super) fn end_at_head(
    _name: &str,
    _projected: &Projected,
    _reason: &str,
) -> Result<bool, Refusal> {
    Err(("projection.unavailable", "projected folders mount on Linux only".into()))
}

/// The title and body of the notice that tells the agent a projected folder ended at its head.
#[cfg(any(target_os = "linux", test))]
#[must_use]
pub(crate) fn head_only_notice(at: &Path, reason: &str) -> (String, String) {
    let title = "Only the top of a projected folder is on this machine".to_owned();
    let body = format!(
        "The Mac could not send the whole listing of {} ({reason}). This machine has the folder's \
         own files and its harness folders (.claude, .codex, ...); the folders in it may show \
         empty here, but their files are on the Mac, not missing. To work in one of them, ask the \
         person to start a Cloud chat in that folder itself; to get one file, run \
         `cmux link access request PATH` or ask the person. Do not search this machine for them.",
        at.display()
    );
    (title, body)
}

/// The test hook for [`HEAD_ALONE_GRACE`]: one projection's name and its grace, so a test's
/// short grace never ends another test's head.
#[cfg(test)]
pub(super) static HEAD_ALONE_GRACE_FOR: Mutex<Option<(String, std::time::Duration)>> =
    Mutex::new(None);

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn head_alone_grace(name: &str) -> std::time::Duration {
    #[cfg(test)]
    if let Some((_, grace)) = HEAD_ALONE_GRACE_FOR
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .as_ref()
        .filter(|(named, _)| named == name)
    {
        return *grace;
    }
    let _ = name;
    HEAD_ALONE_GRACE
}

/// Watches a head mount whose dial just ended: once no Mac dial has been attached for
/// [`HEAD_ALONE_GRACE`] while its barrier is still held at the head, it ends at its head
/// ([`end_at_head`]). Stops when the barrier goes (the extend, a [`HEAD_ONLY`]) or the mount is no
/// longer the one served under `name`.
#[cfg(target_os = "linux")]
pub(super) fn watch_head_alone(name: String, projected: Arc<Projected>) {
    let held = |projected: &Projected| {
        projected.barrier.lock().unwrap_or_else(PoisonError::into_inner).is_some()
    };
    if !held(&projected) {
        return;
    }
    let _ = std::thread::Builder::new().name("projection-head-alone".into()).spawn(move || {
        let grace = head_alone_grace(&name);
        let step = grace
            .checked_div(20)
            .unwrap_or(grace)
            .clamp(std::time::Duration::from_millis(10), std::time::Duration::from_secs(1));
        let mut quiet_since = std::time::Instant::now();
        loop {
            std::thread::sleep(step);
            let live = projections()
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(&name)
                .is_some_and(|current| Arc::ptr_eq(current, &projected));
            if !live || !held(&projected) {
                return;
            }
            if projected.link.attached() {
                quiet_since = std::time::Instant::now();
            } else if quiet_since.elapsed() >= grace {
                let reason = "the Mac went away before it sent the whole folder's listing";
                if let Err((_, error)) = end_at_head(&name, &projected, reason) {
                    eprintln!("cmux-tui: projection {name}: {error}");
                }
                return;
            }
        }
    });
}

/// `at` as a mount point: absolute, below one of `roots`, and a folder that is empty (made when
/// missing). A dead mount left there by an earlier daemon is cleared first.
pub(super) fn mount_point(at: &str, roots: &[PathBuf]) -> Result<PathBuf, Refusal> {
    let path = PathBuf::from(at);
    let refused = |why: &str| ("projection.params_invalid", format!("{at}: {why}"));
    if !path.is_absolute()
        || path.components().any(|part| {
            !matches!(part, std::path::Component::Normal(_) | std::path::Component::RootDir)
        })
    {
        return Err(refused("not an absolute, plain path"));
    }
    let parent = path.parent().ok_or_else(|| refused("no folder above it"))?;
    // Resolve the nearest existing ancestor first. This validates symlinked and existing
    // components before creating anything, so a rejected request cannot leave an arbitrary tree
    // outside the daemon's approved roots.
    let mut existing = parent;
    while !existing.exists() {
        existing = existing.parent().ok_or_else(|| refused("no existing ancestor"))?;
    }
    let existing = std::fs::canonicalize(existing).map_err(|error| refused(&error.to_string()))?;
    let below = roots
        .iter()
        .any(|root| std::fs::canonicalize(root).is_ok_and(|root| existing.starts_with(&root)));
    if !below {
        return Err(refused("outside this machine's file roots"));
    }
    std::fs::create_dir_all(parent).map_err(|error| refused(&error.to_string()))?;
    let parent = std::fs::canonicalize(parent).map_err(|error| refused(&error.to_string()))?;
    if !parent.starts_with(&existing)
        || !roots
            .iter()
            .any(|root| std::fs::canonicalize(root).is_ok_and(|root| parent.starts_with(&root)))
    {
        return Err(refused("mount point parent changed while creating it"));
    }
    let path = parent.join(path.file_name().ok_or_else(|| refused("no name"))?);
    if let Ok(meta) = std::fs::symlink_metadata(&path) {
        if meta.file_type().is_symlink() {
            return Err(refused("mount point is a symlink"));
        }
        if !meta.is_dir() {
            return Err(refused("mount point is not a folder"));
        }
    }
    #[cfg(target_os = "linux")]
    if !projections()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .values()
        .any(|projected| projected.at == path)
    {
        cmux_projection::mount::unmount_stale(&path);
    }
    Ok(path)
}

#[cfg(target_os = "linux")]
pub(super) fn mount(
    line: &ServeLine,
    manifest: cmux_projection::manifest::Manifest,
    state: &Path,
    at: &Path,
    digest: u64,
) -> Result<Arc<Projected>, Refusal> {
    use std::os::unix::fs::MetadataExt as _;
    let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    let name = &line.name;
    let head = line.head;
    let from = line.from.as_deref();
    // Preparing a manifest can overlap detach. Recheck under the lock that detach
    // holds, before replacing a mount or clearing its persisted detached state.
    if line.redial || line.manifest_bytes == 0 {
        allow_redial(state, name)?;
    }
    allow_replacement(table.get(name), name)?;
    // A barrier the old mount held at its head: a remount that is no head dial has the whole
    // folder to offer, so it opens (below, once that mount is up); another head dial takes its own.
    let mut old_barrier = None;
    // Another manifest for the same name (the Mac's folder changed shape): the old mount goes.
    if let Some(old) = table.remove(name) {
        old_barrier = old.barrier.lock().unwrap_or_else(PoisonError::into_inner).take();
        old.link.detach();
        if let Some(mounted) = old.mounted.lock().unwrap_or_else(PoisonError::into_inner).take() {
            mounted.unmount();
        }
    }
    let io =
        |what: &str, error: &dyn std::fmt::Display| ("projection.io", format!("{what}: {error}"));
    std::fs::create_dir_all(at).map_err(|error| io("making the mount point", &error))?;
    let busy = std::fs::read_dir(at)
        .map_err(|error| io("reading the mount point", &error))?
        .next()
        .is_some();
    if busy {
        return Err(("projection.busy", format!("{} is not empty", at.display())));
    }
    std::fs::create_dir_all(state).map_err(|error| io("making the projection's state", &error))?;
    let meta = std::fs::metadata(state).map_err(|error| io("reading the state folder", &error))?;
    // A head's files are in place as soon as it mounts (a read fetches them from the Mac), so its
    // barrier says so ([`head_files`]) and a read-only tool on one goes ahead before the extend.
    let head_files = if head { head_files(&manifest) } else { Vec::new() };
    let link = Arc::new(cmux_projection::link::Link::default());
    let fetch: Arc<dyn cmux_projection::Fetch> = link.clone();
    let away = {
        let (name, at) = (name.to_owned(), at.to_path_buf());
        cmux_projection::away::Away::new(move |report| tell_away(&name, &at, &report))
    };
    let overlay = cmux_projection::overlay::Overlay::open(
        Arc::new(manifest),
        state,
        fetch,
        (meta.uid(), meta.gid()),
    )
    .map_err(|error| io("opening the projection", &format!("{error:#}")))?
    .with_away(away.clone());
    // RFD 0065 piece 8: record this start's first reads and replay the last start's list.
    // `CMUX_PROJECTION_REPLAY=0` keeps the folder read-ahead alone, as before.
    let replay = std::env::var_os("CMUX_PROJECTION_REPLAY").is_none_or(|value| value != "0");
    let overlay = if replay { overlay.with_replay("start") } else { overlay };
    let overlay = Arc::new(overlay);
    let read_only = line.read_only;
    let named = cmux_projection::mount::Options {
        read_only,
        fsname: Some(fsname_for(from)),
        ..Default::default()
    };
    let mounted = match cmux_projection::mount::mount_with(overlay.clone(), at, named) {
        Ok(mounted) => Ok(mounted),
        // The Mac folder's name in the mount table is a label only: a mount that refuses it
        // mounts as before, under the plain name.
        Err(error) if from.is_some() => {
            eprintln!("cmux-tui: projection {name}: mounting with its Mac folder named: {error:#}");
            // Still read-only when asked: the label is what goes, never the guard.
            let plain = cmux_projection::mount::Options { read_only, ..Default::default() };
            cmux_projection::mount::mount_with(overlay.clone(), at, plain)
        }
        Err(error) => Err(error),
    }
    .map_err(|error| ("projection.mount_failed", format!("{error:#}")))?;
    // Pinned folders an earlier mount recorded are fetched whole in the background, so they read
    // with the Mac away again (a new manifest starts a fresh cache). Mac away: it stops at the
    // first absence, and the next mount tries again.
    if !overlay.pins().is_empty() {
        let pinned = overlay.clone();
        let _ = std::thread::Builder::new().name("projection-pins".into()).spawn(move || {
            let _ = pinned.hydrate_pins();
        });
    }
    // The last start's access list is fetched in the background, so its files are local before
    // the agent asks (it stops at the first batch the Mac is away for).
    if !overlay.replay_list().is_empty() {
        let replaying = overlay.clone();
        let _ = std::thread::Builder::new().name("projection-replay".into()).spawn(move || {
            let _ = replaying.replay_prefetch();
        });
    }
    // RFD 0065 piece 11: behind the mount, the rest of the tree comes down at low priority so the
    // folder ends up local (Leo, 2026-11-27: "first with projectionfs then with the full or
    // compressed amount fast"). On unless `CMUX_PROJECTION_BULK_COPY=0`: it rides the wire's
    // batched answers at nice 19, pauses after every batch (ten times longer while the agent's own
    // reads fault), stops when the Mac is away and never fills the cache past three quarters, so
    // the agent's reads are never behind it. Its report is logged, so a copy that stopped short
    // says why.
    if bulk_copy_enabled(std::env::var_os("CMUX_PROJECTION_BULK_COPY").as_deref()) {
        spawn_bulk_copy(overlay.clone(), name.to_owned());
    }
    let projected = Arc::new(Projected {
        link,
        digest: AtomicU64::new(digest),
        at: at.to_path_buf(),
        read_only,
        overlay: overlay.clone(),
        ext: Mutex::new(None),
        barrier: Mutex::new(None),
        mounted: Mutex::new(Some(mounted)),
        away,
    });
    table.insert(name.to_owned(), projected.clone());
    if head {
        // Its marker beside the folder is the old one's too: that sync lets go first.
        drop(old_barrier.take());
        // The mount is the head (a few entries): the harness may start, its tools wait for the extend.
        let held = BarrierSync::begin(at).map(|mut barrier| {
            // Before the head: a reader believes the ledger only past it. A failed write only
            // leaves readers waiting for the extend, as before.
            if let Err(error) = barrier.filled(&head_files) {
                eprintln!("cmux projection {name}: the head's files are not recorded: {error}");
            }
            barrier.head_ready();
            barrier
        });
        match held {
            Ok(barrier) => {
                *projected.barrier.lock().unwrap_or_else(PoisonError::into_inner) = Some(barrier);
            }
            Err(error) => {
                table.remove(name);
                projected.link.detach();
                if let Some(mounted) =
                    projected.mounted.lock().unwrap_or_else(PoisonError::into_inner).take()
                {
                    mounted.unmount();
                }
                return Err((
                    "projection.barrier_busy",
                    format!("{}: the sync barrier is not free: {error}", at.display()),
                ));
            }
        }
    } else if let Some(barrier) = old_barrier.take() {
        let _ = barrier.complete();
    } else {
        // A head sync whose daemon ended before its extend (the machine paused, a restart or a
        // handover) left the marker short of ready, and this process holds no barrier to open.
        // The Mac sends the whole manifest to a machine that forgot its mount
        // (`project_head.rs` `extend`, `serve_until_gone`), so the folder is whole now: open it.
        // Before, every later turn in the chat was refused "repository sync did not complete".
        use cmux_git::sync_barrier::{Reopen, reopen_ended};
        match reopen_ended(at) {
            Ok(Reopen::Marked) => eprintln!(
                "cmux projection {name}: mounted whole again; the sync an ended head left open is ready"
            ),
            Ok(Reopen::Nothing) => {}
            // The old daemon still holds the head's sync (an overlapping handover drains it):
            // wait for it to go, off the table's lock, while this mount stays the live one.
            Ok(Reopen::Held) => {
                let (named, folder, mine) = (name.to_owned(), at.to_path_buf(), projected.clone());
                let _ = std::thread::Builder::new().name("projection-barrier-reopen".into()).spawn(
                    move || {
                        let until = std::time::Instant::now().checked_add(REOPEN_WAIT).unwrap_or_else(std::time::Instant::now);
                        while std::time::Instant::now() < until {
                            std::thread::sleep(std::time::Duration::from_secs(1));
                            let live = projections()
                                .lock()
                                .unwrap_or_else(PoisonError::into_inner)
                                .get(&named)
                                .is_some_and(|current| Arc::ptr_eq(current, &mine));
                            if !live {
                                return;
                            }
                            match reopen_ended(&folder) {
                                Ok(Reopen::Held) => continue,
                                Ok(Reopen::Marked) => eprintln!(
                                    "cmux projection {named}: the ended head's sync is ready, after its holder went"
                                ),
                                Ok(Reopen::Nothing) => {}
                                Err(error) => eprintln!(
                                    "cmux projection {named}: could not open the ended head's sync: {error}"
                                ),
                            }
                            return;
                        }
                    },
                );
            }
            Err(error) => {
                eprintln!("cmux projection {name}: could not open the ended head's sync: {error}");
            }
        }
    }
    // RFD 0007, seed bundles: carry is on by default. The sender's live git probe adds a depth-1
    // pack and base to the manifest, and the machine switches from projection to that repository.
    // CMUX_PROJECTION_GIT_SWAP=off is the diagnostic kill switch. The swap's `.git` link names the
    // state folder, and the machine's fs-v1 (rooted at HOME) follows only links that stay under its
    // root: with the state outside HOME, Bring Back's `.git/cmux-sync.json` read would be refused
    // (fs.permission_denied), so that folder keeps its projected `.git`.
    let home = std::env::var_os("HOME").map(PathBuf::from);
    if cmux_projection::git_swap::enabled() && swap_link_served(at, state, home.as_deref()) {
        let swapping = projected.clone();
        let (at, state) = (at.to_path_buf(), state.to_path_buf());
        let _ = std::thread::Builder::new().name("projection-git-swap".into()).spawn(move || {
            let forget =
                || match swapping.mounted.lock().unwrap_or_else(PoisonError::into_inner).as_ref() {
                    Some(mounted) => mounted.forget_entry(overlay.root(), ".git"),
                    None => Ok(()),
                };
            match cmux_projection::git_swap::run(&overlay, &forget, &at, &state) {
                Ok(outcome) => eprintln!("cmux projection: {} .git: {outcome:?}", at.display()),
                Err(error) => {
                    eprintln!("cmux projection: {} .git stays projected: {error:#}", at.display());
                }
            }
        });
    }
    // The record the reaper reads: where it is, since when, and a release or Bring Back undone (a
    // dial again means the chat is live). One that cannot be written leaves the state to the orphan grace,
    // never freed early.
    let now = cmux_projection::state::ms_of(std::time::SystemTime::now());
    let _ = cmux_projection::state::update(state, at, |record| {
        if record.created_ms == 0 {
            record.created_ms = now;
        }
        record.at = at.to_path_buf();
        record.attached_ms = now;
        record.released = None;
        record.brought_back = None;
        record.detached = None;
    });
    Ok(projected)
}

/// Whether fs-v1, rooted at `home`, follows a `.git` link from `at` into `state`: either the folder
/// is not under `home` (fs-v1 does not serve it), or the state folder is under it too, as the
/// default state folder (`~/.local/state`) is. fs-v1 matches its root as given and canonical.
#[cfg(target_os = "linux")]
pub(crate) fn swap_link_served(at: &Path, state: &Path, home: Option<&Path>) -> bool {
    let Some(home) = home else { return true };
    let spellings: Vec<PathBuf> = [Some(home.to_path_buf()), std::fs::canonicalize(home).ok()]
        .into_iter()
        .flatten()
        .collect();
    let canonical = std::fs::canonicalize(at).ok();
    let served = spellings.iter().any(|home| {
        at.starts_with(home) || canonical.as_deref().is_some_and(|at| at.starts_with(home))
    });
    !served || spellings.iter().any(|home| state.starts_with(home))
}

#[cfg(not(target_os = "linux"))]
pub(super) fn mount(
    _line: &ServeLine,
    _manifest: cmux_projection::manifest::Manifest,
    _state: &Path,
    _at: &Path,
    _digest: u64,
) -> Result<Arc<Projected>, Refusal> {
    Err(("projection.unavailable", "projected folders mount on Linux only".into()))
}

/// The mount table's source for a projection: [`FSNAME`], then `:` and the Mac folder it mirrors
/// when the Mac named one, percent-encoded so no mount option separator, space or escape is in
/// it (decoded by acpmux's `this_folder`). `CMUX_PROJECTION_NAMES_MAC_FOLDER=0` leaves it out.
pub fn fsname_for(from: Option<&str>) -> String {
    let off = std::env::var("CMUX_PROJECTION_NAMES_MAC_FOLDER")
        .is_ok_and(|value| matches!(value.as_str(), "0" | "false"));
    let Some(from) = from.filter(|from| {
        !off && !from.is_empty()
            && from.len() <= MAX_FROM_BYTES
            && !from.chars().any(char::is_control)
    }) else {
        return FSNAME.to_owned();
    };
    const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";
    #[inline]
    fn hex_upper(nibble: u8) -> u8 {
        HEX_UPPER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
    }
    let mut name = String::with_capacity(FSNAME.len().saturating_add(1).saturating_add(from.len()));
    name.push_str(FSNAME);
    name.push(':');
    let mut run_start = 0usize;
    for (idx, &byte) in from.as_bytes().iter().enumerate() {
        if !(byte.is_ascii_alphanumeric()
            || matches!(byte, b'/' | b'.' | b'_' | b'~' | b'+' | b'-'))
        {
            if let Some(plain) = from.get(run_start..idx) {
                name.push_str(plain);
            }
            let enc = [b'%', hex_upper(byte >> 4), hex_upper(byte & 0x0f)];
            if let Ok(text) = std::str::from_utf8(&enc) {
                name.push_str(text);
            }
            run_start = idx.saturating_add(1);
        }
    }
    if let Some(tail) = from.get(run_start..) {
        name.push_str(tail);
    }
    name
}

/// How long a whole remount waits for an old daemon that still holds an ended head's sync (an
/// overlapping handover) before it leaves that sync to its holder.
#[cfg(target_os = "linux")]
const REOPEN_WAIT: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// The mount table's source of every projection, alone or before `:` and its Mac folder.
pub const FSNAME: &str = "cmux-projection";
/// The longest Mac folder name a mount carries; a longer one is left out.
const MAX_FROM_BYTES: usize = 1024;

/// FNV-1a of the manifest's bytes: which manifest a mount serves.
pub(super) fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325, |hash, byte| {
        (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3)
    })
}
