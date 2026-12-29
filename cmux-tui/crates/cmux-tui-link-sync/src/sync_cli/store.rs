//! The content-addressed store of `cmux link sync push` (cmux-platform
//! `/v1/sync/blobs`, the signed-in person's own blobs in Cloudflare R2).
//!
//! With a store configured ([`configure`]: `--store` and the cmux credential
//! on stdin) and a machine that serves `blob-fetch-v2`, a push does not send
//! the bytes of the files it writes over the link. It splits each file into
//! blobs (a small file is one blob, its SHA-256; a large one is cut by
//! content-defined chunking, [`chunks`], so an edit changes only the blobs
//! around it), asks the store which it lacks, uploads only those, uploads the
//! plan (the files, their permissions and blobs: itself one blob), and starts
//! `blob.fetch.start` on the machine with the plan's hash and an hour's read
//! grant. The machine fetches over the data-centre network. So a second
//! machine, a resume after a pause and a re-sync after a small edit move
//! almost nothing from this Mac, and a file two projects share is stored
//! once per person.
//!
//! Anything that goes wrong before the machine wrote a file (no store, an
//! older machine, the store unreachable or refusing) leaves the push to the
//! direct copy over the link, as before; the caller does that.
//!
//! From Mutagen: content addressed by digest and verified on arrival before
//! it is renamed into place (its staging), the writing side pulling what it
//! lacks, and three-way state kept apart from the transfer (the manifest).
//! Unlike Mutagen, which moves rsync deltas between the two ends, the
//! middle is a store, so a third end (another machine) costs the Mac
//! nothing.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::io::{Read as _, Seek as _, SeekFrom};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use anyhow::{Context as _, anyhow, bail};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use super::local::{LocalFile, Source};
use super::remote::Remote;

/// Files up to this size are one blob.
const WHOLE_FILE_MAX: u64 = 4 * 1024 * 1024;
/// Content-defined chunk bounds: the shared chunker's `link sync push` size
/// (FastCDC with normalized chunking, 512 KiB to 8 MiB, 2 MiB average).
const CHUNKER: cmux_projection::cdc::Params = cmux_projection::cdc::SYNC;
#[cfg(test)]
const CHUNK_MIN: usize = CHUNKER.min;
const CHUNK_MAX: usize = CHUNKER.max;
/// Hashes per `missing` request (the store's limit is 1000).
const MISSING_BATCH: usize = 500;
/// Uploads at once.
const PARALLEL_UPLOADS: usize = 16;
/// Tries per upload (network errors and 5xx).
const TRIES: u32 = 4;
/// Time between two `blob.fetch.status` reads.
const STATUS_EVERY: Duration = Duration::from_millis(300);
/// Longest a fetch job is waited for.
const FETCH_DEADLINE: Duration = Duration::from_secs(45 * 60);

/// Where the store is and who signs in to it.
#[derive(Clone)]
pub struct Config {
    pub origin: String,
    pub credential: String,
}

static CONFIG: OnceLock<Config> = OnceLock::new();

/// Turns the store on for this process's pushes.
pub fn configure(config: Config) {
    let _ = CONFIG.set(config);
}

fn configured() -> Option<&'static Config> {
    CONFIG.get()
}

/// Whether this process's pushes have a store ([`configure`]).
pub(super) fn is_configured() -> bool {
    configured().is_some()
}

/// Whether the machine at `socket` serves `blob-fetch-v2`: a fetch job of an
/// earlier push may still be running there. `None` when `identify` did not
/// answer or answered with no list of capabilities: such a machine may serve
/// it, so the caller still fences.
pub(super) fn fetch_served(socket: &std::path::Path) -> Option<bool> {
    serves_fetch(&super::super::machine_gate::reach(socket).ok()?)
}

/// [`fetch_served`] for one `identify` answer: `None` when it has no list of
/// capabilities, which says nothing about what the machine serves.
fn serves_fetch(identity: &Value) -> Option<bool> {
    let served = super::super::machine_gate::served(identity)?;
    Some(served.contains(&cmux_tui_git::blob_fetch::BLOB_FETCH_CAPABILITY))
}

/// [`fence`], for a machine whose capabilities are not known: one that
/// refuses the cancel serves no fetch, so nothing of it can be running.
pub(super) fn fence_unknown(remote: &mut Remote, remote_root: &str) -> anyhow::Result<Left> {
    match fence(remote, remote_root) {
        Err(error) if error.root_cause().downcast_ref::<super::remote::FsRefusal>().is_some() => {
            Ok(Left::default())
        }
        other => other,
    }
}

/// Whether a push goes through the store, given [`fetch_served`]. Never under a held copy's
/// fence ([`super::fence`]): a fetch names no hold the machine checks when it writes, so a held
/// copy writes every file itself, each under its hold.
pub(super) fn usable(fetch_served: bool) -> bool {
    configured().is_some() && fetch_served && !super::fence::raised()
}

/// What earlier fetch jobs under a folder left: the jobs, and each file they
/// wrote, by its path there, with every revision those writes left (two
/// jobs may have written one path; the machine's current file says which).
#[derive(Default)]
pub(super) struct Left {
    pub jobs: Vec<String>,
    pub written: BTreeMap<String, BTreeSet<String>>,
}

/// Cancels every fetch job still running under `remote_root` on the machine,
/// and returns once none of them can write: whatever this push writes next,
/// over the link or through a new job, no earlier job overwrites it. Answers
/// what every job kept there wrote: a push that failed after its fetch wrote
/// (or never learned it did) has no manifest naming those files, so the
/// caller does, then [`forget`]s the jobs once its manifest is saved.
pub(super) fn fence(remote: &mut Remote, remote_root: &str) -> anyhow::Result<Left> {
    let answer = remote
        .call("blob.fetch.cancel", json!({ "target": remote_root }))
        .context("cannot stop the machine's earlier store fetch")?;
    let mut left = Left::default();
    for job in answer.get("jobs").and_then(Value::as_array).into_iter().flatten() {
        let Some(job) = job.as_str() else { continue };
        let read = written_by(remote, job, &mut |path, revision| {
            left.written.entry(path).or_default().insert(revision);
        });
        match read {
            Ok(()) => left.jobs.push(job.to_owned()),
            // Retired since the cancel answered: nothing left to read.
            Err(error)
                if error
                    .downcast_ref::<super::remote::FsRefusal>()
                    .is_some_and(|refusal| refusal.code == "blob.no_job") => {}
            Err(error) => {
                return Err(
                    error.context("cannot read what the machine's earlier store fetch wrote")
                );
            }
        }
    }
    Ok(left)
}

/// Lets the machine drop `jobs`, whose files a saved manifest now names. A
/// failure only keeps them for the next push to read again.
pub(super) fn forget(remote: &mut Remote, jobs: &[String]) {
    if !jobs.is_empty() {
        let _ = remote.call("blob.fetch.forget", json!({ "jobs": jobs }));
    }
}

/// Every file job `job` committed, with its revision, a page at a time.
fn written_by(
    remote: &mut Remote,
    job: &str,
    into: &mut dyn FnMut(String, String),
) -> anyhow::Result<()> {
    let mut from = 0u64;
    loop {
        let page = remote.call("blob.fetch.status", json!({ "job": job, "written_from": from }))?;
        let entries = page.get("written").and_then(Value::as_array).cloned().unwrap_or_default();
        for entry in &entries {
            if let (Some(path), Some(revision)) = (
                entry.get("path").and_then(Value::as_str),
                entry.get("revision").and_then(Value::as_str),
            ) {
                into(path.to_owned(), revision.to_owned());
            }
        }
        from += entries.len() as u64;
        let total = page.get("written_count").and_then(Value::as_u64).unwrap_or(0);
        if entries.is_empty() || from >= total {
            return Ok(());
        }
    }
}

/// One piece of a file: where it is in the file and its hash.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Piece {
    pub offset: u64,
    pub size: u64,
    pub sha256: String,
}

/// A file the push writes: its path on the machine and here.
pub(super) struct Pending<'a> {
    pub target: String,
    pub file: &'a LocalFile,
    pub sha256: String,
    pub size: u64,
}

/// What the store path did.
#[derive(Debug, Default)]
pub(super) struct Sent {
    /// Bytes this Mac uploaded to the store (blobs it lacked, and the plan).
    pub uploaded: u64,
    /// Bytes the store already had.
    pub reused: u64,
    /// Each file the machine wrote, by its path there, and the revision its
    /// write left: the caller records that one, never a later listing, and
    /// writes every other file over the link.
    pub written: BTreeMap<String, String>,
    /// The blobs of each file cut into pieces, by the file's SHA-256: what
    /// the folder pair's GC root names for it ([`super::roots`]).
    pub chunks: BTreeMap<String, Vec<String>>,
}

/// The machine's fetch may have started and could not be stopped (a start or
/// status answer was lost and the cancel failed too, or the deadline passed
/// while it ran): a copy over the link now could race the job's later
/// writes, so the push fails instead. The next push fences the job off
/// ([`fence`]) before it writes anything.
#[derive(Debug)]
pub(super) struct Unsettled(pub String);

impl std::fmt::Display for Unsettled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the machine's store fetch has not finished: {}", self.0)
    }
}

impl std::error::Error for Unsettled {}

/// A newer push to the same folder cancelled this push's fetch: copying the
/// files over the link now would overwrite what that push writes, so this
/// push fails instead.
#[derive(Debug)]
pub(super) struct Superseded;

impl std::fmt::Display for Superseded {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a newer push to this folder took over; this push stopped")
    }
}

impl std::error::Error for Superseded {}

/// Where the first chunk of `data` ends ([`cmux_projection::cdc::cut`], the chunker a
/// projection shares). `data` is the rest of the file, or at least [`CHUNK_MAX`] of it.
pub(super) fn cut(data: &[u8]) -> usize {
    cmux_projection::cdc::cut(&CHUNKER, data)
}

/// The pieces of `reader`'s bytes, cut by [`cut`].
pub(super) fn chunks(reader: &mut dyn std::io::Read) -> std::io::Result<Vec<Piece>> {
    const MAX_BUF: usize = 2 * CHUNK_MAX;
    let mut pieces = Vec::new();
    // Reserve up to 2 * CHUNK_MAX once and grow initialized length monotonically without
    // truncating or zero-filling CHUNK_MAX bytes on every read().
    let mut buffer: Vec<u8> = Vec::with_capacity(MAX_BUF);
    let mut head = 0usize;
    let mut tail = 0usize;
    let mut offset = 0u64;
    let mut eof = false;
    loop {
        while !eof && tail.saturating_sub(head) < CHUNK_MAX {
            if tail == buffer.len() {
                if buffer.len() < MAX_BUF {
                    let next_len = if buffer.is_empty() { CHUNK_MAX } else { MAX_BUF };
                    buffer.resize(next_len, 0);
                } else {
                    // buffer.len() == 2 * CHUNK_MAX and tail - head < CHUNK_MAX => head > CHUNK_MAX.
                    buffer.copy_within(head..tail, 0);
                    tail = tail.saturating_sub(head);
                    head = 0;
                }
            }
            let Some(dst) = buffer.get_mut(tail..) else {
                break;
            };
            let read = reader.read(dst)?;
            if read == 0 {
                eof = true;
            } else {
                tail = tail.saturating_add(read);
            }
        }
        if head == tail {
            return Ok(pieces);
        }
        let Some(window) = buffer.get(head..tail) else {
            return Ok(pieces);
        };
        let size = cut(window);
        if size == 0 {
            return Ok(pieces);
        }
        let Some(piece) = window.get(..size) else {
            return Ok(pieces);
        };
        pieces.push(Piece { offset, size: size as u64, sha256: hex(&Sha256::digest(piece)) });
        offset = offset.saturating_add(size as u64);
        head = head.saturating_add(size);
        if head == tail {
            head = 0;
            tail = 0;
        }
    }
}

/// The pieces of `pending`: the whole file when small.
fn pieces_of(pending: &Pending<'_>) -> anyhow::Result<Vec<Piece>> {
    if pending.size <= WHOLE_FILE_MAX {
        if pending.size == 0 {
            return Ok(Vec::new());
        }
        return Ok(vec![Piece { offset: 0, size: pending.size, sha256: pending.sha256.clone() }]);
    }
    let mut reader = super::open(pending.file)?;
    Ok(chunks(&mut reader)?)
}

/// The bytes of `piece` of `file`.
fn read_piece(file: &LocalFile, piece: &Piece) -> anyhow::Result<Vec<u8>> {
    let mut bytes = vec![0u8; usize::try_from(piece.size)?];
    match &file.source {
        Source::File(path) => {
            let mut opened = super::local::open_listed(path, file.id)?;
            opened.seek(SeekFrom::Start(piece.offset))?;
            opened.read_exact(&mut bytes)?;
        }
        Source::Checked(checked) => {
            let mut opened = super::place::open_beneath(&checked.root, &checked.relative)?.0;
            opened.seek(SeekFrom::Start(piece.offset))?;
            opened.read_exact(&mut bytes)?;
        }
        Source::Bytes(source) => {
            let start = usize::try_from(piece.offset)?;
            let end = start + bytes.len();
            bytes.copy_from_slice(source.get(start..end).ok_or_else(|| anyhow!("short source"))?);
        }
    }
    if hex(&Sha256::digest(&bytes)) != piece.sha256 {
        bail!("a file changed while it was pushed");
    }
    Ok(bytes)
}

#[derive(serde::Serialize)]
struct PlanChunk<'a> {
    sha256: &'a str,
    size: u64,
}

#[derive(serde::Serialize)]
struct PlanFile<'a> {
    path: &'a str,
    permissions: u32,
    size: u64,
    sha256: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    chunks: Option<Vec<PlanChunk<'a>>>,
}

#[derive(serde::Serialize)]
struct Plan<'a> {
    version: u8,
    files: Vec<PlanFile<'a>>,
}

pub(super) fn encode_plan(
    pending: &[Pending<'_>],
    file_pieces: &[Vec<Piece>],
) -> serde_json::Result<Vec<u8>> {
    let mut files = Vec::with_capacity(pending.len());
    for (file, pieces) in pending.iter().zip(file_pieces.iter()) {
        let whole = pieces.len() == 1 && pieces.first().is_some_and(|p| p.sha256 == file.sha256);
        let chunks = if !whole && file.size > 0 {
            Some(
                pieces
                    .iter()
                    .map(|p| PlanChunk { sha256: p.sha256.as_str(), size: p.size })
                    .collect(),
            )
        } else {
            None
        };
        files.push(PlanFile {
            path: file.target.as_str(),
            permissions: file.file.permissions,
            size: file.size,
            sha256: file.sha256.as_str(),
            chunks,
        });
    }
    serde_json::to_vec(&Plan { version: 1, files })
}

/// Pushes `pending` through the store: uploads what it lacks, then has the
/// machine fetch and write every file. `progress` hears the bytes done.
pub(super) fn send(
    remote: &mut Remote,
    remote_root: &str,
    pending: &[Pending<'_>],
    progress: &mut dyn FnMut(u64),
) -> anyhow::Result<Sent> {
    let config = configured().ok_or_else(|| anyhow!("no store"))?;
    let client = Client::new(config)?;
    let mut sent = Sent::default();

    // Every piece of every file, and the plan that names them.
    let mut file_pieces = Vec::with_capacity(pending.len());
    for file in pending {
        file_pieces.push(pieces_of(file)?);
    }
    let plan = encode_plan(pending, &file_pieces)?;
    let plan_size = plan.len();
    let plan_sha = hex(&Sha256::digest(&plan));

    let mut wanted: BTreeMap<String, (usize, Piece)> = BTreeMap::new();
    for (index, (file, pieces)) in pending.iter().zip(file_pieces).enumerate() {
        let whole = pieces.len() == 1 && pieces.first().is_some_and(|p| p.sha256 == file.sha256);
        if !whole && file.size > 0 {
            sent.chunks
                .insert(file.sha256.clone(), pieces.iter().map(|p| p.sha256.clone()).collect());
        }
        for piece in pieces {
            wanted.entry(piece.sha256.clone()).or_insert((index, piece));
        }
    }

    let hashes: Vec<&str> = wanted.keys().map(String::as_str).collect();
    let missing = client.missing(&hashes)?;
    sent.reused = wanted
        .iter()
        .filter(|(sha, _)| !missing.contains(sha.as_str()))
        .map(|(_, (_, piece))| piece.size)
        .sum();
    progress(sent.reused);
    let uploads: Vec<(&LocalFile, Piece)> = wanted
        .iter()
        .filter(|(sha, _)| missing.contains(sha.as_str()))
        .filter_map(|(_, (index, piece))| Some((pending.get(*index)?.file, piece.clone())))
        .collect();
    let mut done = sent.reused;
    sent.uploaded += client.upload_all(&uploads, &mut |bytes| {
        done += bytes;
        progress(done);
    })?;
    if client.missing(&[plan_sha.as_str()])?.contains(&plan_sha) {
        client.put(&plan_sha, plan)?;
        sent.uploaded += plan_size as u64;
    }
    let grant = client.grant()?;

    // The machine fetches and writes. A refusal means no job; any other
    // failure may have started one, which is stopped before the link writes.
    let started = remote.call(
        "blob.fetch.start",
        json!({
            "store": {"origin": config.origin, "grant": grant},
            "plan": plan_sha,
            "plan_size": plan_size,
            "target": remote_root,
        }),
    );
    let started = match started {
        Ok(started) => started,
        Err(error) if error.is::<super::remote::FsRefusal>() => return Err(error),
        Err(error) => {
            return Err(match fence(remote, remote_root) {
                Ok(_) => error.context("blob.fetch.start was not answered"),
                Err(fenced) => {
                    Unsettled(format!("{error:#}; and the cancel failed: {fenced:#}")).into()
                }
            });
        }
    };
    // An answer with no job may still have started one: it is stopped before
    // the link writes, as for a lost answer.
    let Some(job) = started.get("job").and_then(Value::as_str).map(str::to_owned) else {
        return Err(match fence(remote, remote_root) {
            Ok(_) => anyhow!("blob.fetch.start answered no job"),
            Err(fenced) => Unsettled(format!(
                "blob.fetch.start answered no job; and the cancel failed: {fenced:#}"
            ))
            .into(),
        });
    };
    let deadline = Instant::now() + FETCH_DEADLINE;
    // A job whose end is not known is stopped before the link writes; one
    // that cannot be stopped fails the push.
    let unsettled = |remote: &mut Remote, why: String| -> anyhow::Error {
        match fence(remote, remote_root) {
            Ok(_) => anyhow!("the machine's store fetch was stopped: {why}"),
            Err(fenced) => Unsettled(format!("{why}; and the cancel failed: {fenced:#}")).into(),
        }
    };
    let status = loop {
        let status = match remote.call("blob.fetch.status", json!({ "job": job })) {
            Ok(status) => status,
            Err(error) => return Err(unsettled(remote, format!("{error:#}"))),
        };
        match status.get("state").and_then(Value::as_str) {
            Some("running") if Instant::now() < deadline => {
                std::thread::sleep(STATUS_EVERY);
            }
            Some("running") => return Err(unsettled(remote, "it did not finish in time".into())),
            Some("done" | "failed") => break status,
            _ => return Err(unsettled(remote, "its state is not known".into())),
        }
    };
    if status.get("state").and_then(Value::as_str) != Some("done") {
        let code = status.get("error_code").and_then(Value::as_str).unwrap_or("blob.failure");
        let error = status.get("error").and_then(Value::as_str).unwrap_or("the fetch failed");
        // A newer push to this folder took over: this one writes nothing
        // more, over the link or otherwise.
        if code == "blob.superseded" {
            return Err(Superseded.into());
        }
        bail!("the machine's fetch failed ({code}): {error}");
    }
    written_by(remote, &job, &mut |path, revision| {
        sent.written.insert(path, revision);
    })
    .context("cannot read what the machine's fetch wrote")?;
    Ok(sent)
}

/// Sets the GC root of the folder pair `pair` to `tree` (its bytes, the
/// [`super::roots`] format): uploads the tree when the store lacks it, then
/// `POST /v1/sync/roots`. A store that is deleting that very tree answers
/// 503; the tree is uploaded again and the root asked for once more.
pub(super) fn register_root(pair: &str, tree: &[u8]) -> anyhow::Result<()> {
    let config = configured().ok_or_else(|| anyhow!("no store"))?;
    let client = Client::new(config)?;
    let tree_sha = hex(&Sha256::digest(tree));
    let mut last = anyhow!("the store did not answer");
    for _ in 0..2 {
        let tried = (|| {
            if client.missing(std::slice::from_ref(&tree_sha))?.contains(&tree_sha) {
                client.put(&tree_sha, tree.to_vec())?;
            }
            client
                .runtime
                .block_on(client.json("/v1/sync/roots", json!({"pair": pair, "tree": tree_sha})))
        })();
        match tried {
            Ok(_) => return Ok(()),
            Err(error) => last = error,
        }
    }
    Err(last)
}

/// The store, as one signed-in person.
struct Client {
    origin: String,
    credential: String,
    http: reqwest::Client,
    runtime: tokio::runtime::Runtime,
}

impl Client {
    fn new(config: &Config) -> anyhow::Result<Self> {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
        let runtime =
            tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build()?;
        let http = cmux_egress::client_builder("cmux_tui::link::sync_cli::store")
            .default_headers(cmux_build_space::headers()?)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
            .timeout(Duration::from_secs(120))
            .build()?;
        Ok(Self {
            origin: config.origin.trim_end_matches('/').to_string(),
            credential: config.credential.clone(),
            http,
            runtime,
        })
    }

    fn url(&self, path: &str) -> String {
        format!("{}{path}", self.origin)
    }

    async fn json(&self, path: &str, body: Value) -> anyhow::Result<Value> {
        let response = self
            .http
            .post(self.url(path))
            .bearer_auth(&self.credential)
            .json(&body)
            .send()
            .await
            .map_err(|error| anyhow!("the store did not answer: {}", error.without_url()))?;
        let status = response.status();
        let value: Value = response.json().await.unwrap_or(Value::Null);
        if !status.is_success() {
            let code = value
                .get("code")
                .or_else(|| value.pointer("/error/code"))
                .and_then(Value::as_str)
                .unwrap_or("");
            bail!("the store refused {path}: {} {code}", status.as_u16());
        }
        Ok(value)
    }

    /// The hashes of `hashes` the store lacks.
    fn missing<S: serde::Serialize>(&self, hashes: &[S]) -> anyhow::Result<HashSet<String>> {
        self.runtime.block_on(async {
            use futures_util::stream::{self, StreamExt as _, TryStreamExt as _};
            let answers: Vec<Value> = stream::iter(hashes.chunks(MISSING_BATCH))
                .map(|batch| self.json("/v1/sync/blobs/missing", json!({ "sha256": batch })))
                .buffer_unordered(4)
                .try_collect()
                .await?;
            let mut missing = HashSet::new();
            for answer in answers {
                let list = answer
                    .get("missing")
                    .and_then(Value::as_array)
                    .ok_or_else(|| anyhow!("the store's missing answer is unreadable"))?;
                missing.extend(list.iter().filter_map(Value::as_str).map(str::to_owned));
            }
            Ok(missing)
        })
    }

    async fn put_async(&self, sha256: &str, bytes: Vec<u8>) -> anyhow::Result<()> {
        let url = self.url(&format!("/v1/sync/blobs/{sha256}"));
        // Build the request once so reqwest::RequestBuilder::try_clone() reuses the Bytes-backed
        // body via O(1) refcount clone instead of cloning up to 8 MiB per attempt.
        let request = self
            .http
            .put(&url)
            .bearer_auth(&self.credential)
            .header(reqwest::header::CONTENT_TYPE, "application/octet-stream")
            .body(bytes);
        let mut last = anyhow!("the store did not answer");
        for attempt in 0..TRIES {
            if attempt > 0 {
                tokio::time::sleep(Duration::from_millis(250 << attempt)).await;
            }
            let Some(attempt_req) = request.try_clone() else {
                bail!("blob request could not be cloned for upload");
            };
            let sent = attempt_req.send().await;
            match sent {
                Ok(response) if response.status().is_success() => return Ok(()),
                Ok(response) if response.status().is_server_error() => {
                    last = anyhow!("the store answered {}", response.status().as_u16());
                }
                Ok(response) => {
                    bail!("the store refused a blob: {}", response.status().as_u16());
                }
                Err(error) => last = anyhow!("the store did not answer: {}", error.without_url()),
            }
        }
        Err(last)
    }

    fn put(&self, sha256: &str, bytes: Vec<u8>) -> anyhow::Result<()> {
        self.runtime.block_on(self.put_async(sha256, bytes))
    }

    /// Uploads every piece, [`PARALLEL_UPLOADS`] at once; the bytes sent.
    fn upload_all(
        &self,
        uploads: &[(&LocalFile, Piece)],
        progress: &mut dyn FnMut(u64),
    ) -> anyhow::Result<u64> {
        self.runtime.block_on(async {
            use futures_util::stream::{self, StreamExt as _};
            let mut results = stream::iter(uploads.iter())
                .map(|(file, piece)| async move {
                    let bytes = read_piece(file, piece)?;
                    self.put_async(&piece.sha256, bytes).await?;
                    anyhow::Ok(piece.size)
                })
                .buffer_unordered(PARALLEL_UPLOADS);
            let mut total = 0;
            while let Some(result) = results.next().await {
                let size = result?;
                total += size;
                progress(size);
            }
            Ok(total)
        })
    }

    /// An hour's read grant for this person's blobs, for the machine.
    fn grant(&self) -> anyhow::Result<String> {
        let answer = self.runtime.block_on(self.json("/v1/sync/grants", json!({})))?;
        answer
            .get("grant")
            .and_then(Value::as_str)
            .filter(|grant| grant.starts_with("csg_"))
            .map(str::to_owned)
            .ok_or_else(|| anyhow!("the store answered no grant"))
    }
}

/// A revision of the folder's listing, stored (RFD 0007, open question 3).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Published {
    /// The root piece's hash: the revision's name.
    pub root: String,
    /// Bytes uploaded: pieces the store already held are not sent again.
    pub sent: u64,
    /// Pieces in the revision.
    pub pieces: usize,
}

/// Whether the store is on in this process.
pub(super) fn on() -> bool {
    configured().is_some()
}

/// The store this process signs in to, as the two lines a folder's server reads from its stdin
/// (origin, then credential), when one is configured.
pub(super) fn handoff() -> Option<String> {
    configured().map(|config| format!("{}\n{}\n", config.origin, config.credential))
}

/// Takes the store a parent handed over ([`handoff`]) from `stdin`.
pub(super) fn take_handoff(stdin: &mut dyn std::io::BufRead) -> anyhow::Result<()> {
    let (mut origin, mut credential) = (String::new(), String::new());
    stdin.read_line(&mut origin)?;
    stdin.read_line(&mut credential)?;
    let (origin, credential) = (origin.trim(), credential.trim());
    anyhow::ensure!(!origin.is_empty() && !credential.is_empty(), "no store was handed over");
    configure(Config { origin: origin.to_owned(), credential: credential.to_owned() });
    Ok(())
}

/// Streaming variant of [`publish_catalog`] over a disk-backed
/// [`super::project::catalog::Catalog`]: splits one piece at a time and flushes missing uploads in
/// bounded batches so publishing a multi-million-entry listing keeps memory bounded instead of
/// cloning every entry and piece.
pub(super) fn publish_catalog(
    catalog: &super::project::catalog::Catalog,
    pair: &str,
) -> anyhow::Result<Published> {
    const PUBLISH_BATCH: usize = 64;
    let config = configured().ok_or_else(|| anyhow!("no store is configured"))?;
    let client = Client::new(config)?;
    let mut batch: Vec<(String, Vec<u8>)> = Vec::with_capacity(PUBLISH_BATCH);
    let mut sent = 0u64;

    let flush_batch = |client: &Client,
                       batch: &mut Vec<(String, Vec<u8>)>,
                       sent: &mut u64|
     -> anyhow::Result<()> {
        if batch.is_empty() {
            return Ok(());
        }
        let hashes: Vec<&str> = batch.iter().map(|(sha, _)| sha.as_str()).collect();
        let missing = client.missing(&hashes)?;
        let pending: Vec<(String, Vec<u8>)> =
            batch.drain(..).filter(|(sha, _)| missing.contains(sha.as_str())).collect();
        if !pending.is_empty() {
            *sent = sent.saturating_add(client.put_blobs(pending)?);
        }
        Ok(())
    };

    let summary = cmux_projection::revision::split_streaming(catalog, &mut |piece| {
        batch.push((piece.sha256, piece.bytes));
        if batch.len() >= PUBLISH_BATCH {
            flush_batch(&client, &mut batch, &mut sent)?;
        }
        Ok(())
    })?;
    let tree = summary.tree();
    let tree_sha = cmux_projection::revision::sha256_hex(&tree);
    batch.push((tree_sha.clone(), tree));
    flush_batch(&client, &mut batch, &mut sent)?;
    client
        .runtime
        .block_on(client.json("/v1/sync/roots", json!({ "pair": pair, "tree": tree_sha })))?;
    Ok(Published { root: summary.root, sent, pieces: summary.piece_hashes.len() })
}

/// What the machine fetches revision `root` with: the store's origin and a fresh read grant.
pub(super) fn reference(root: &str) -> anyhow::Result<Value> {
    let config = configured().ok_or_else(|| anyhow!("no store is configured"))?;
    let client = Client::new(config)?;
    let grant = client.grant()?;
    Ok(json!({ "root": root, "origin": client.origin, "grant": grant }))
}

impl Client {
    /// Uploads whole blobs, [`PARALLEL_UPLOADS`] at once; the bytes sent.
    fn put_blobs(&self, blobs: Vec<(String, Vec<u8>)>) -> anyhow::Result<u64> {
        self.runtime.block_on(async {
            use futures_util::stream::{self, StreamExt as _};
            let mut results = stream::iter(blobs)
                .map(|(sha, bytes)| async move {
                    let size = bytes.len() as u64;
                    self.put_async(&sha, bytes).await?;
                    anyhow::Ok(size)
                })
                .buffer_unordered(PARALLEL_UPLOADS);
            let mut total = 0;
            while let Some(result) = results.next().await {
                total += result?;
            }
            Ok(total)
        })
    }
}

fn hex(bytes: &[u8]) -> String {
    let nibble =
        |n: u8| if n < 10 { b'0'.wrapping_add(n) } else { b'a'.wrapping_add(n.wrapping_sub(10)) };
    let mut out = Vec::with_capacity(bytes.len().saturating_mul(2));
    for &byte in bytes {
        out.push(nibble(byte >> 4));
        out.push(nibble(byte & 0x0f));
    }
    String::from_utf8(out).unwrap_or_default()
}

#[cfg(test)]
#[path = "store_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "store_seeded_tests.rs"]
mod seeded_tests;
