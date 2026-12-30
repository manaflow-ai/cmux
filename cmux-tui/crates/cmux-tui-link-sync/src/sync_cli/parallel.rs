use super::*;

/// Pushed state; pulls trust the [`base`] copy.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Manifest {
    pub(crate) version: u32,
    pub(crate) files: BTreeMap<String, Pushed>,
    /// The git state the push left; None outside git and from older pushes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) git: Option<git_back::GitBase>,
    /// Kept symlinks ([`links`]).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) links: BTreeMap<String, Linked>,
    /// Made by projection ([`project`]): no machine record until Bring Back;
    /// unread files go by stat ([`project::stand_in`]).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) projected: bool,
    /// Git state per inner repo (RFD 0007 hard case 12) for [`pull`]; empty
    /// from older pushes.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) repos: BTreeMap<String, git_back::GitBase>,
}

/// Kept symlink: machine target (relative) and this Mac's if it differs,
/// for pulls.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct Linked {
    pub(crate) target: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) here: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct Pushed {
    pub(crate) sha256: String,
    pub(crate) permissions: u32,
    pub(crate) revision: String,
}

/// Push progress: done (written or unchanged).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Progress {
    pub files_done: u64,
    pub files_total: u64,
    pub bytes_done: u64,
    pub bytes_total: u64,
}

impl Progress {
    pub fn json(&self) -> serde_json::Value {
        json!({"progress": {
            "files_done": self.files_done,
            "files_total": self.files_total,
            "bytes_done": self.bytes_done,
            "bytes_total": self.bytes_total,
        }})
    }
}

/// Least time between two progress lines.
pub const PROGRESS_EVERY: std::time::Duration = std::time::Duration::from_millis(250);
/// Save after this many files written (or 1/20 of the push if more)...
pub(crate) const SAVE_EVERY_FILES: u64 = 500;
/// ...or this many bytes written.
pub(crate) const SAVE_EVERY_BYTES: u64 = 256 * 1024 * 1024;
/// Default; `CMUX_SYNC_PUSH_CONNECTIONS` sets 1..=[`MOST_CONNECTIONS`].
pub(crate) const CONNECTIONS: usize = 8;
pub(crate) const MOST_CONNECTIONS: usize = 64;
/// A file bigger than this is written alone, after the small ones.
pub(crate) const ALONE_BYTES: u64 = 4 * 1024 * 1024;

/// How many connections a push writes small files on at once.
pub(crate) fn connections() -> usize {
    std::env::var("CMUX_SYNC_PUSH_CONNECTIONS")
        .ok()
        .and_then(|value| value.trim().parse::<usize>().ok())
        .unwrap_or(CONNECTIONS)
        .clamp(1, MOST_CONNECTIONS)
}

/// One file a push writes.
pub(crate) struct Job {
    pub(crate) relative: String,
    pub(crate) target: String,
    pub(crate) file: LocalFile,
    pub(crate) sha256: String,
    pub(crate) bytes: u64,
    /// Listed target (no-follow); None: checked at write.
    pub(crate) found: Option<Option<String>>,
}

/// What a push needs to save its record partway.
pub(crate) struct Saving<'a> {
    pub(crate) manifest_path: &'a str,
    pub(crate) previous: &'a Manifest,
    pub(crate) listed: &'a BTreeMap<String, LocalFile>,
}

/// What a push has done so far: its answer, its record and its progress.
pub(crate) struct Tally<'a> {
    pub(crate) summary: Summary,
    pub(crate) next: Manifest,
    pub(crate) done: Progress,
    pub(crate) progress: Option<&'a mut dyn FnMut(Progress)>,
    pub(crate) save_every_files: u64,
    /// Files and bytes written since the record was last saved.
    pub(crate) since_save: (u64, u64),
}

impl Tally<'_> {
    pub(crate) fn step(&mut self, bytes: u64) {
        self.done.files_done += 1;
        self.done.bytes_done += bytes;
        if let Some(report) = self.progress.as_mut() {
            report(self.done);
        }
    }

    pub(crate) fn unchanged(&mut self, relative: &str, pushed: &Pushed, bytes: u64) {
        self.summary.unchanged += 1;
        self.next.files.insert(relative.to_string(), pushed.clone());
        self.step(bytes);
    }

    /// Machine-changed file: left as is; record keeps the last push for pulls.
    pub(crate) fn kept(&mut self, relative: &str, pushed: &Pushed, bytes: u64) {
        self.summary.kept = self.summary.kept.saturating_add(1);
        self.next.files.insert(relative.to_string(), pushed.clone());
        self.step(bytes);
    }

    /// Records a landed file; may [`save_partway`].
    pub(crate) fn written(
        &mut self,
        job: Job,
        revision: String,
        remote: &mut Remote,
        saving: &Saving<'_>,
    ) -> anyhow::Result<()> {
        let bytes = job.bytes;
        self.summary.written += 1;
        self.summary.bytes += bytes;
        let pushed = Pushed { sha256: job.sha256, permissions: job.file.permissions, revision };
        self.next.files.insert(job.relative, pushed);
        self.since_save = (self.since_save.0 + 1, self.since_save.1 + bytes);
        if self.since_save.0 >= self.save_every_files || self.since_save.1 >= SAVE_EVERY_BYTES {
            save_partway(remote, saving.manifest_path, saving.previous, &self.next, saving.listed)?;
            self.since_save = (0, 0);
        }
        self.step(bytes);
        Ok(())
    }
}

/// `jobs` on ≤ `connections` lazy connections; `landed` hears each result
/// here. Its first error stops new writes and returns.
pub(crate) fn write_parallel(
    socket: &Path,
    remote_root: &str,
    jobs: Vec<Job>,
    connections: usize,
    landed: &mut dyn FnMut(Job, anyhow::Result<String>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    write_parallel_heard(socket, remote_root, jobs, connections, landed, None)
}

/// Max silence for small writes, well under the app's 90 s idle deadline.
pub(crate) const QUIET_AT_MOST: std::time::Duration = std::time::Duration::from_secs(15);

/// [`write_parallel`]; `heard` runs each idle `every`.
pub(crate) fn write_parallel_heard(
    socket: &Path,
    remote_root: &str,
    jobs: Vec<Job>,
    connections: usize,
    landed: &mut dyn FnMut(Job, anyhow::Result<String>) -> anyhow::Result<()>,
    idle: Option<(std::time::Duration, &mut dyn FnMut())>,
) -> anyhow::Result<()> {
    use std::sync::atomic::{AtomicBool, Ordering};
    let workers = connections.min(jobs.len());
    if workers == 0 {
        return Ok(());
    }
    let queue = std::sync::Mutex::new(jobs.into_iter());
    let stop = AtomicBool::new(false);
    let (sent, results) = std::sync::mpsc::channel::<(Job, anyhow::Result<String>)>();
    std::thread::scope(|scope| {
        for _ in 0..workers {
            let sent = sent.clone();
            let (queue, stop) = (&queue, &stop);
            scope.spawn(move || {
                let mut remote: Option<Remote> = None;
                let mut seen = BTreeMap::new();
                while !stop.load(Ordering::Relaxed) {
                    let batch = queue
                        .lock()
                        .map(|mut jobs| small_writes::take(&mut jobs))
                        .unwrap_or_default();
                    if batch.is_empty() {
                        break;
                    }
                    for landed in
                        small_writes::write(&mut remote, &mut seen, socket, remote_root, batch)
                    {
                        if sent.send(landed).is_err() {
                            return;
                        }
                    }
                }
            });
        }
        drop(sent);
        let mut failed = None;
        drain_heard(&results, idle, &mut |(job, written)| {
            if let Err(error) = landed(job, written) {
                stop.store(true, Ordering::Relaxed);
                failed.get_or_insert(error);
            }
        });
        failed.map_or(Ok(()), Err)
    })
}

/// `results` to `each` until senders drop; `heard` each idle `every`.
pub(crate) fn drain_heard<T>(
    results: &std::sync::mpsc::Receiver<T>,
    idle: Option<(std::time::Duration, &mut dyn FnMut())>,
    each: &mut dyn FnMut(T),
) {
    use std::sync::mpsc::RecvTimeoutError;
    let Some((every, heard)) = idle else {
        for item in results {
            each(item);
        }
        return;
    };
    loop {
        match results.recv_timeout(every) {
            Ok(item) => each(item),
            Err(RecvTimeoutError::Timeout) => heard(),
            Err(RecvTimeoutError::Disconnected) => return,
        }
    }
}

/// Writes `job`, connecting first; `seen`: that connection's symlink
/// folders ([`write_checked`]).
pub(crate) fn write_on(
    remote: &mut Option<Remote>,
    seen: &mut BTreeMap<String, bool>,
    socket: &Path,
    remote_root: &str,
    job: &Job,
) -> anyhow::Result<String> {
    if remote.is_none() {
        *remote = Some(Remote::connect_negotiated(socket)?);
    }
    let Some(remote) = remote.as_mut() else { anyhow::bail!("no connection to the machine") };
    write_checked(remote, seen, remote_root, job)
}

/// Fails if a parent is a machine symlink ([`LinkInTheWay`]); checked
/// once per folder.
pub(crate) fn write_checked(
    remote: &mut Remote,
    seen: &mut BTreeMap<String, bool>,
    remote_root: &str,
    job: &Job,
) -> anyhow::Result<String> {
    let mut ignored = || {};
    if let Some(found) = job.found.as_ref().filter(|_| remote.no_follow()) {
        // The machine itself refuses a symlink anywhere on the path.
        return write_found(remote, &job.target, found.as_deref(), &job.file, &mut ignored);
    }
    let (parent, _) = remote::split(&job.target)?;
    if through_link(remote, remote_root, parent, seen)? {
        return Err(LinkInTheWay.into());
    }
    write_with_progress(remote, &job.target, &job.file, &mut ignored)
}

/// Throttled ([`PROGRESS_EVERY`]) seed progress for `prepare`/`folders` on stderr,
/// `{"progress":{"phase","objects","objects_total"}}`, not "0 of N files" (`moves::seed`).
#[derive(Default)]
pub(crate) struct Throttled {
    pub(crate) last: Option<std::time::Instant>,
    pub(crate) said: bool,
}

impl Throttled {
    pub(crate) fn report(&mut self, phase: &str, done: u64, total: u64) {
        let now = std::time::Instant::now();
        // A step that took less than a beat says nothing; one that spoke says its end.
        let last = *self.last.get_or_insert(now);
        let due = now.duration_since(last) >= PROGRESS_EVERY || (self.said && done >= total);
        if !due {
            return;
        }
        (self.last, self.said) = (Some(now), true);
        eprintln!(
            "{}",
            json!({"progress": {"phase": phase, "objects": done, "objects_total": total}})
        );
    }
}

/// Throttled stderr JSON progress; first, last always go.
pub fn progress_printer() -> impl FnMut(Progress) {
    let mut last: Option<std::time::Instant> = None;
    move |progress: Progress| {
        let end = progress.files_done == progress.files_total;
        if !end && last.is_some_and(|at| at.elapsed() < PROGRESS_EVERY) {
            return;
        }
        last = Some(std::time::Instant::now());
        eprintln!("{}", progress.json());
    }
}

/// Error code and message: `disk_full`, or a refusal's own code.
pub fn push_failure(error: &anyhow::Error) -> (String, String) {
    if let Some(missing) = error.downcast_ref::<SourceFolderMissing>() {
        return (SOURCE_FOLDER_MISSING.to_string(), missing.to_string());
    }
    if let Some(promoted) = error.downcast_ref::<SeedPromoted>() {
        return (SEED_PROMOTED.to_string(), promoted.to_string());
    }
    if let Some(too_big) = error.downcast_ref::<TooBig>() {
        return ("folder_too_big".to_string(), too_big.to_string());
    }
    match remote::refusal_code(error) {
        Some("fs.no_space") => {
            ("disk_full".to_string(), "The Cloud machine's disk is full".to_string())
        }
        Some(code) => (code.to_string(), format!("{error:#}")),
        None => ("sync_failed".to_string(), format!("{error:#}")),
    }
}
