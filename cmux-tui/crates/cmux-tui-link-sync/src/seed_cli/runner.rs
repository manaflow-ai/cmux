use super::*;

/// The copy's base record when [`snapshot::enabled`] (off by default until RFD 0066 open
/// question 2 is answered): a snapshot commit of `local` as the copy sent it, thin against the
/// last copy's own, its bundle beside the folder's snapshot store. None when off or when the
/// snapshot fails; the copy is done either way.
pub(crate) fn snapshot_base(local: &Path, remote: &str) -> Option<String> {
    if !snapshot::enabled() {
        return None;
    }
    let store = snapshot::store_for(local)?;
    let since = record::load(local, remote).ok().flatten().and_then(|kept| kept.snapshot);
    let bundle = store.with_file_name("snapshot.bundle");
    match snapshot::snapshot(local, &store, &bundle, since.as_deref()) {
        Ok(made) => Some(made.commit),
        Err(why) => {
            eprintln!("{}", json!({"progress": {"phase": "snapshot", "failed": why}}));
            None
        }
    }
}

pub(crate) fn keep_seed(
    machine: &Machine<'_>,
    local: &Path,
    remote: &str,
    planned: &Planned,
    filling: Option<&str>,
) {
    let _ = record::save(local, remote, &seed_record(machine.id.clone(), planned, filling));
}

/// The record of a seed of `planned` on the machine `machine`; `filling` is the job
/// that still fills its checkout past the head, which a delta waits for ([`settle_fill`]).
pub(crate) fn seed_record(
    machine: Option<String>,
    planned: &Planned,
    filling: Option<&str>,
) -> Record {
    Record {
        mode: Kept::Seed,
        machine,
        url: Some(planned.params.url.clone()),
        head: Some(planned.params.head.clone()),
        index: Some(planned.params.index.clone()),
        work: Some(planned.params.work.clone()),
        stash: planned.params.stash.clone(),
        stash_known: true,
        filling: filling.map(str::to_owned),
        hop: None,
        snapshot: None,
        promoted: None,
    }
}

pub(crate) fn seeded(mode: &'static str, planned: &Planned, ended: &Ended) -> Pushed {
    let head = match ended {
        Ended::Done(status) => status.get("head").and_then(Value::as_str),
        Ended::HeadReady { .. } => None,
    };
    let skipped: Vec<Value> = planned
        .skipped
        .iter()
        .map(|item| {
            let kind = if item.why.starts_with("a separate git repository") {
                "repository"
            } else if item.why.starts_with("a big file") {
                "big"
            } else {
                "secret"
            };
            json!({"path": item.path, "kind": kind, "why": item.why})
        })
        .collect();
    Pushed {
        mode,
        unchanged: planned.unchanged,
        bundle_bytes: planned.bundle_bytes,
        head: Some(head.unwrap_or(&planned.params.head).to_owned()),
        work: Some(planned.params.work.clone()),
        skipped_files: Value::Array(skipped),
        copy: None,
        fallback: None,
        filling: ended.filling().is_some(),
        projected: None,
        projection_fallback: None,
    }
}

/// Uploads the bundle beside `remote`, runs the seed and waits for it: until
/// it is done, or with `head_first` (the chat's subpath) until its head is in
/// place when the seed is whole and has no sparse patterns of this Mac's (the
/// machine opens no other seed at its head).
pub(crate) fn run_seed(
    socket: &Path,
    machine_id: Option<&str>,
    remote: &str,
    planned: &Planned,
    bundle: &LocalBundle,
    head_first: Option<&str>,
) -> Result<Ended, SeedError> {
    let (parent, name) = remote
        .rsplit_once('/')
        .filter(|(parent, name)| !parent.is_empty() && !name.is_empty())
        .ok_or_else(|| SeedError::new("seed.bad_request", "the machine folder has no parent"))?;
    let file = format!(".cmux-seed-{name}-{}.bundle", unique());
    let target = format!("{parent}/{file}");
    // A big upload goes through this part file first (sync_cli remote.rs);
    // a failed one leaves it.
    let part = format!("{parent}/.{file}.cmux-sync-part");
    let carry_bytes = bundle.carry.as_ref().map_or(0, |(_, bytes)| *bytes);
    let total = planned.bundle_bytes + carry_bytes;
    let mut report = throttled();
    report(json!({"phase": "upload", "bytes_done": 0, "bytes_total": total}), true);
    let mut laps = super::super::spans::Laps::new("seed");
    // The carry pack first, beside the bundle; its progress counts toward the same total.
    let carry_target = bundle.carry.as_ref().map(|_| format!("{parent}/{file}.carry"));
    let carry_part =
        carry_target.as_ref().map(|_| format!("{parent}/.{file}.carry.cmux-sync-part"));
    let mut carried = None;
    let upload_started = Instant::now();
    if let (Some((path, _)), Some(target)) = (&bundle.carry, &carry_target) {
        let uploaded = sync_cli::upload(socket, path, target, &mut |done| {
            report(json!({"phase": "upload", "bytes_done": done, "bytes_total": total}), false);
        });
        // A pack that did not go up only costs the clone it would have saved.
        carried = uploaded.is_ok().then(|| target.clone());
    }
    let uploaded = sync_cli::upload(socket, &bundle.file, &target, &mut |done| {
        let done = done + carry_bytes;
        report(json!({"phase": "upload", "bytes_done": done, "bytes_total": total}), done >= total);
    });
    laps.mark("upload");
    // What this upload measured, for the next seed's carry choice ([`link_speed`]).
    if let (Ok(()), Some(id)) = (&uploaded, machine_id) {
        let sent = planned.bundle_bytes + if carried.is_some() { carry_bytes } else { 0 };
        link_speed::note(id, sent, upload_started.elapsed());
    }
    let result = uploaded.map_err(|error| SeedError::of(&error)).and_then(|()| {
        let mut start = serde_json::to_value(&planned.params)
            .map_err(|error| SeedError::new("seed.bad_request", error.to_string()))?;
        start.set("folder", json!(remote));
        start.set("bundle", json!(target));
        if let Some(carry) = &carried {
            start.set("carry", json!(carry));
        }
        let head_first = head_first.filter(|subpath| asks_head_first(planned, subpath));
        if let Some(subpath) = head_first {
            start.set("head_first", json!(true));
            if !subpath.is_empty() {
                start.set("subpath", json!(subpath));
            }
        }
        start_and_wait(socket, start, head_first.is_some())
    });
    laps.mark("job");
    // The machine copied it when the job started; gone already after a seed.
    let _ = sync_cli::delete_remote(socket, &target);
    let _ = sync_cli::delete_remote(socket, &part);
    for path in carry_target.iter().chain(carry_part.iter()) {
        let _ = sync_cli::delete_remote(socket, path);
    }
    laps.mark("cleanup");
    result
}

/// Whether a seed of `planned` may open at its head for a chat at `subpath`: the machine's own
/// rule (a whole seed, not a delta, without this Mac's sparse patterns), and no LFS that can
/// reach the head: the machine pulls LFS files after it marks the head, so an LFS-managed
/// `CLAUDE.md` or skill would still be a pointer when the chat starts. A `.gitattributes`
/// names only paths below its own folder, so one elsewhere ([`lfs_reaches_head`]) leaves the
/// head alone (a big repository with LFS in one far folder still opens at its head).
pub(crate) fn asks_head_first(planned: &Planned, subpath: &str) -> bool {
    let params = &planned.params;
    let lfs_clear = !params.lfs
        || (!planned.lfs_attributes.is_empty()
            && !planned.lfs_attributes.iter().any(|file| lfs_reaches_head(file, subpath)));
    params.since.is_none() && params.sparse.is_none() && lfs_clear
}

/// Whether the `.gitattributes` at `file` (from the top) can name a file of the head a
/// head-first seed checks out for a chat at `subpath`: the root's files, each folder on the
/// subpath with its own files, and those folders' harness folders whole. It names only paths
/// below its own folder, so it can exactly when it is itself a file of that head
/// ([`cmux_git::harness_head::in_head`]): its folder is on the subpath (the root included) or
/// inside one of those harness folders.
pub(crate) fn lfs_reaches_head(file: &str, subpath: &str) -> bool {
    cmux_git::harness_head::in_head(file, subpath)
}

/// How a seed job ended for this push.
#[derive(Debug)]
pub(crate) enum Ended {
    /// The job is done: its last status.
    Done(Value),
    /// A head-first seed has its head in place, and the machine fills the rest as `job`.
    HeadReady { job: String },
}

impl Ended {
    /// The job that still fills the checkout.
    pub(crate) fn filling(&self) -> Option<&str> {
        match self {
            Self::Done(_) => None,
            Self::HeadReady { job } => Some(job),
        }
    }
}

/// One machine op with its params; its answer or the refusal, coded.
pub(crate) type Call<'a> = dyn FnMut(&str, Value) -> Result<Value, SeedError> + 'a;

/// The machine's `git.seed.*` ops over `socket`.
pub(crate) fn machine_calls(
    socket: &Path,
) -> impl FnMut(&str, Value) -> Result<Value, SeedError> + '_ {
    move |op, params| {
        sync_cli::machine_call(socket, op, params).map_err(|error| {
            let mut refused = SeedError::of(&error);
            // A daemon that does not know the op (or a link gate that does not
            // admit it) does not seed.
            if op == "git.seed.start"
                && !refused.code.starts_with("seed.")
                && sync_cli::is_refusal(&error)
            {
                refused.code = "seed.unavailable".into();
            }
            refused
        })
    }
}

/// The wait between two `git.seed.status` requests of one job.
pub(crate) fn status_wait() -> impl FnMut() {
    let mut wait = super::super::spans::PollWait::up_to(STATUS_EVERY);
    move || wait.sleep("seed.status poll")
}

pub(crate) fn deadline() -> Instant {
    Instant::now() + SEED_DEADLINE
}

/// The machine refuses a start or a delta while a seed of the folder fills it.
pub(crate) const FILLING: &str = "seed.filling";

/// The file in the machine folder's git dir from a head-first seed's head until its
/// fill's checkout is written (cmux-tui-core `git_seed::run`).
pub(crate) const FILL_MARKER: &str = "cmux-seed-filling";

/// Whether the machine's checkout at `remote` is whole: its sync barrier says ready
/// and no fill marker is left. The barrier (cmux-git `sync_barrier`) is the file
/// `.cmux-sync-<sha256 of the folder's name>` beside the folder, whose one byte is
/// `1` only once its producer finished every checkout, submodule and LFS step; a
/// seed whose daemon died before that leaves `0`. The fill marker alone is not
/// enough: the machine removes it before its submodules and LFS.
pub(crate) fn checkout_whole(socket: &Path, remote: &str) -> Result<bool, SeedError> {
    let read = |path: &str| sync_cli::remote_read(socket, path).map_err(|e| SeedError::of(&e));
    let Some(barrier) = barrier_marker(remote) else {
        return Ok(false);
    };
    if !barrier_ready(read(&barrier)?.as_deref()) {
        return Ok(false);
    }
    sync_cli::remote_kind(socket, &format!("{remote}/.git/{FILL_MARKER}"))
        .map(|kind| kind.is_none())
        .map_err(|error| SeedError::of(&error))
}

/// The sync barrier's file for the machine folder `remote` (cmux-git `sync_barrier::marker`).
pub(crate) fn barrier_marker(remote: &str) -> Option<String> {
    use sha2::Digest as _;
    let (parent, name) = remote.trim_end_matches('/').rsplit_once('/')?;
    (!name.is_empty()).then(|| {
        let digest: [u8; 32] = sha2::Sha256::digest(name.as_bytes()).into();
        let hex = crate::seed::hex_lower_32(&digest);
        let hash = std::str::from_utf8(&hex).unwrap_or_default();
        let mut out = String::with_capacity(parent.len() + 12 + hash.len());
        out.push_str(parent);
        out.push_str("/.cmux-sync-");
        out.push_str(hash);
        out
    })
}

/// A barrier file's bytes say ready: exactly `1`. Missing, `0` or anything else is not.
pub(crate) fn barrier_ready(bytes: Option<&[u8]>) -> bool {
    bytes == Some(b"1")
}

/// `git.seed.start` with `start`, then its job's status until it ends (or,
/// with `head_ready`, until its head is in place).
pub(crate) fn start_and_wait(
    socket: &Path,
    start: Value,
    head_ready: bool,
) -> Result<Ended, SeedError> {
    seed_job(&mut machine_calls(socket), &mut status_wait(), start, head_ready, deadline())
}

/// [`start_and_wait`] through `call`, `pause` between two requests.
pub(crate) fn seed_job(
    call: &mut Call<'_>,
    pause: &mut dyn FnMut(),
    start: Value,
    head_ready: bool,
    deadline: Instant,
) -> Result<Ended, SeedError> {
    let started = loop {
        match call("git.seed.start", start.clone()) {
            // Another seed of the folder still fills it past its head: this one
            // starts once that fill is done (the machine refuses it until then).
            Err(refused) if refused.code == FILLING && Instant::now() < deadline => pause(),
            answer => break answer?,
        }
    };
    let job = started
        .get("job")
        .and_then(Value::as_str)
        .ok_or_else(|| SeedError::new("seed.bad_request", "git.seed.start answered no job"))?
        .to_owned();
    wait_job(call, pause, &job, head_ready, deadline)
}

/// `job`'s status until it is done (or, with `head_ready`, says `head_ready`).
pub(crate) fn wait_job(
    call: &mut Call<'_>,
    pause: &mut dyn FnMut(),
    job: &str,
    head_ready: bool,
    deadline: Instant,
) -> Result<Ended, SeedError> {
    let mut report = throttled();
    loop {
        let status = call("git.seed.status", json!({"job": job, "wait_ms": STATUS_HOLD_MS}))?;
        match status.get("state").and_then(Value::as_str) {
            Some("done") => {
                super::super::spans::remote("git.seed.start", &status);
                return Ok(Ended::Done(status));
            }
            Some("failed") => {
                return Err(SeedError {
                    install_url: status
                        .get("install_url")
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                    ..SeedError::new(
                        status.get("error_code").and_then(Value::as_str).unwrap_or("seed.failed"),
                        status
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("the seed failed on the machine"),
                    )
                });
            }
            // Older machines never say it, and are waited for until done.
            _ if head_ready && status.get("head_ready").and_then(Value::as_bool) == Some(true) => {
                return Ok(Ended::HeadReady { job: job.to_owned() });
            }
            _ => {}
        }
        let progress = status.get("progress").unwrap_or(&Value::Null);
        report(
            json!({
                "phase": status.get("phase"),
                "bytes_done": progress.get("received_bytes"),
                "objects": progress.get("objects"),
                "objects_total": progress.get("total_objects"),
            }),
            false,
        );
        if Instant::now() >= deadline {
            return Err(SeedError::new(
                "seed.timeout",
                format!("the seed did not finish within {} minutes", SEED_DEADLINE.as_secs() / 60),
            ));
        }
        // The machine held the answer while the job ran: ask again at once.
        if status.get("waited").and_then(Value::as_bool) != Some(true) {
            pause();
        }
    }
}

/// Waits for the fill of a seed that answered at its head ([`Record::filling`])
/// and clears it from `record` once the job is done. A job the machine no longer
/// knows (it restarted, or dropped the finished job) is cleared only when `whole`
/// finds the machine's checkout whole ([`checkout_whole`]): a daemon that restarted
/// mid-fill leaves it short, and then this is `seed.filling` and the record stays
/// unsettled, even when nothing changed on this Mac (an unchanged delta never asks
/// the machine). A missing answer is never taken for whole.
pub(crate) fn settle_fill(
    call: &mut Call<'_>,
    pause: &mut dyn FnMut(),
    whole: &mut dyn FnMut() -> Result<bool, SeedError>,
    record: &mut Record,
    deadline: Instant,
) -> Result<(), SeedError> {
    let Some(job) = record.filling.clone() else {
        return Ok(());
    };
    match wait_job(call, pause, &job, false, deadline) {
        Ok(_) => {}
        Err(error) if error.code == "seed.unknown_job" => {
            if !whole()? {
                return Err(SeedError::new(
                    FILLING,
                    "the machine's last seed of this folder never finished filling it; start the \
                     chat there again",
                ));
            }
        }
        Err(error) => return Err(error),
    }
    record.filling = None;
    Ok(())
}

/// `cmux link seed clone` (module docs).
pub(crate) fn clone(
    socket: &Path,
    repo: &str,
    git_ref: Option<&str>,
    remote: &str,
) -> Result<Value, SeedError> {
    if !Machine::read(socket)?.seeds {
        return Err(Machine::outdated());
    }
    // LFS files come down too; a machine without git-lfs notes it and goes on.
    let mut start = json!({"folder": remote, "url": format!("https://github.com/{repo}.git"),
                           "repo": repo, "lfs": true});
    if let Some(git_ref) = git_ref {
        start.set("ref", json!(git_ref));
    }
    let Ended::Done(status) = start_and_wait(socket, start, false)? else {
        return Err(SeedError::new("seed.bad_request", "the clone answered before it was done"));
    };
    let (head, head_ref) = (status.get("head"), status.get("head_ref"));
    Ok(json!({"ok": true, "mode": "clone", "head": head, "head_ref": head_ref}))
}

/// Prints `{"progress": PROGRESS}` on stderr, at most every
/// [`PROGRESS_EVERY`] unless `always`.
pub(crate) fn throttled() -> impl FnMut(Value, bool) {
    let mut last: Option<Instant> = None;
    move |progress, always| {
        if !always && last.is_some_and(|at| at.elapsed() < PROGRESS_EVERY) {
            return;
        }
        last = Some(Instant::now());
        eprintln!("{}", json!({ "progress": progress }));
    }
}

/// A name no other push of this process or another uses at once.
pub(crate) fn unique() -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_nanos());
    format!("{}-{nanos}", std::process::id())
}

/// This Mac's bundle file, in a folder of its own only this user can open
/// (git writes the bundle with the umask's mode, often world-readable, and
/// it holds the project's unpushed work); the folder goes when dropped.
pub(crate) struct LocalBundle {
    pub(crate) folder: PathBuf,
    pub(crate) file: PathBuf,
    /// The `git-seed-carry-v1` pack beside it and its bytes ([`plan_carry`]).
    pub(crate) carry: Option<(PathBuf, u64)>,
}

impl LocalBundle {
    pub(crate) fn new() -> Result<Self, SeedError> {
        use std::os::unix::fs::DirBuilderExt;
        let folder = std::env::temp_dir().join(format!("cmux-seed-push-{}", unique()));
        // Fails on a folder already there, so nobody else's folder is used.
        std::fs::DirBuilder::new().mode(0o700).create(&folder).map_err(|error| {
            SeedError::new("sync_failed", format!("cannot make a folder for the bundle: {error}"))
        })?;
        let file = folder.join("seed.bundle");
        Ok(Self { folder, file, carry: None })
    }
}

impl Drop for LocalBundle {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}
