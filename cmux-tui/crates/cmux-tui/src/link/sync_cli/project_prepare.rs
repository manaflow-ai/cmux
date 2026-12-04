//! The whole folder's listing, made by a child process (`cmux link project prepare`) that writes
//! it to disk and exits.
//!
//! A listing costs memory in proportion to the folder's entries while it is made (the walk, the
//! manifest, the read index: about a kilobyte an entry, gigabytes for a folder of checkouts), and
//! a projection server lives as long as its chat. Made in the server, that memory stayed with it
//! for days, once per chat on the folder: on 2026-12-03 six servers of one 3.6-million-entry
//! folder held 11 GiB between them while serving only reads. Made here, all of it goes back to the
//! system when this child exits, whatever the allocator kept. The server keeps two open files:
//! the encoded manifest it sends again on a redial ([`Snapshot`]) and the read index it answers
//! from ([`Index`], SQLite with a few MB of cache). Both are unlinked once open, so nothing is left
//! on disk when the server ends, a SIGTERM too.
//!
//! Two listings of one folder run one after the other ([`folder_lock`], held until the files are
//! written), so chats started on it together never add their peaks up.
//!
//! The child answers on its stdout, a JSON line each:
//! - `{"prepared": {...}}` once both files are written ([`Ready`]). It then waits for a line on
//!   its stdin: `mounted` (the machine took the listing: Bring Back's base and record are kept),
//!   or the pipe's end (it was refused: nothing is kept, and the child exits);
//! - `{"hot": [paths]}`: the files to warm on the machine ([`super::super::project_hot`]), when
//!   warms are on;
//! - `{"recorded": true}` once Bring Back's base and record are kept;
//! - `{"published": root}` once the listing is in the store, when one is configured.
//!
//! A failure is the usual `{"ok": false, "error"}` line of `cmux link project`.

use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Instant;

use anyhow::{Context as _, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::super::{base, local, project_hot, store};
use super::{
    CarryFiles, Index, Listed, Snapshot, base_of_listing, elapsed_ms, fitted, head, keep_base,
    projection_carry, record_listing, servers_dir,
};

/// The encoded manifest, in the child's output folder.
const MANIFEST: &str = "manifest";
/// The read index, in the child's output folder.
const INDEX: &str = "index.db";
/// The head's folders a whole listing keeps (`--head`), written by the server for the child.
const DIRS: &str = "dirs.json";

/// What the child made, on its `prepared` line.
#[derive(Debug, Serialize, Deserialize)]
struct Ready {
    entries: usize,
    kept: usize,
    manifest_bytes: usize,
    root_identity: Option<(u64, u64)>,
    /// The git carry files' folder, which the server owns (and removes) from then on.
    carry: Option<PathBuf>,
    listed_ms: u64,
    encoded_ms: u64,
}

/// The listing a child prepared, open in this process.
pub(super) struct Prepared {
    pub(super) index: Index,
    pub(super) snapshot: Snapshot,
    pub(super) entries: usize,
    pub(super) kept: usize,
    /// Since the server's start.
    pub(super) listed_ms: u64,
    pub(super) encoded_ms: u64,
    pub(super) events: Events,
    /// The carry files the index serves from, removed when the server ends.
    _carry: Option<CarryFiles>,
}

/// What the child says after its listing.
pub(super) enum Event {
    Hot(Vec<String>),
    Recorded,
    Published(String),
}

/// What makes the listing: the child process, or in unit tests (whose binary has no
/// `link project prepare`) the same [`child`] on a thread.
enum Worker {
    #[cfg_attr(test, allow(dead_code))]
    Process(cmux_process::Child),
    #[cfg(test)]
    Thread(Option<std::thread::JoinHandle<()>>),
}

impl Worker {
    fn wait(&mut self) {
        match self {
            Self::Process(child) => {
                let _ = child.wait();
            }
            #[cfg(test)]
            Self::Thread(thread) => {
                if let Some(thread) = thread.take() {
                    let _ = thread.join();
                }
            }
        }
    }
}

/// The child, from its `prepared` line on.
pub(super) struct Events {
    worker: Worker,
    stdin: Option<Box<dyn Write + Send>>,
    lines: BufReader<Box<dyn Read + Send>>,
    /// Events read while waiting for another ([`Events::recorded`]).
    held: Vec<Event>,
}

impl Events {
    /// Tells the child the machine took the listing: it keeps Bring Back's base and record.
    pub(super) fn mounted(&mut self) {
        if let Some(mut stdin) = self.stdin.take() {
            let _ = stdin.write_all(b"mounted\n");
        }
    }

    /// Waits until the child kept Bring Back's base and record (or ended), holding what it said
    /// before for [`Events::next`].
    pub(super) fn recorded(&mut self) {
        while let Some(event) = self.read() {
            if matches!(event, Event::Recorded) {
                return;
            }
            self.held.push(event);
        }
    }

    /// The child's next event; `None` once it ended.
    pub(super) fn next(&mut self) -> Option<Event> {
        if !self.held.is_empty() {
            return Some(self.held.remove(0));
        }
        self.read()
    }

    fn read(&mut self) -> Option<Event> {
        loop {
            let mut line = String::new();
            if self.lines.read_line(&mut line).ok()? == 0 {
                self.worker.wait();
                return None;
            }
            let Ok(value) = serde_json::from_str::<Value>(line.trim()) else { continue };
            if let Some(paths) = value.get("hot") {
                return Some(Event::Hot(serde_json::from_value(paths.clone()).unwrap_or_default()));
            }
            if value.get("recorded").is_some() {
                return Some(Event::Recorded);
            }
            if let Some(root) = value.get("published").and_then(Value::as_str) {
                return Some(Event::Published(root.to_owned()));
            }
        }
    }
}

/// Lists `folder` in a child process (module docs): with `head_dirs`, the whole folder behind a
/// head that named those folders ([`head::list_full`]); without, the whole folder alone.
pub(super) fn prepare(
    folder: &Path,
    head_dirs: Option<&[String]>,
    machine: Option<&str>,
    name: &str,
    at: &str,
    started: Instant,
) -> anyhow::Result<Prepared> {
    let out = tempfile::Builder::new().prefix("cmux-projection-").tempdir()?;
    if let Some(dirs) = head_dirs {
        std::fs::write(out.path().join(DIRS), serde_json::to_vec(dirs)?)?;
    }
    let mut args: Vec<String> = vec!["--out".into(), out.path().to_string_lossy().into_owned()];
    args.extend(["--at".into(), at.into(), "--name".into(), name.into()]);
    if let Some(machine) = machine {
        args.extend(["--machine-id".into(), machine.into()]);
    }
    if head_dirs.is_some() {
        args.push("--head".into());
    }
    let handoff = store::handoff();
    if handoff.is_some() {
        args.push("--store-stdin".into());
    }
    args.push(folder.to_string_lossy().into_owned());
    let spawned = elapsed_ms(started);
    let (mut worker, mut stdin, stdout) = spawn(args)?;
    if let Some(handoff) = handoff {
        stdin.write_all(handoff.as_bytes())?;
    }
    let mut lines = BufReader::new(stdout);
    let mut line = String::new();
    lines.read_line(&mut line).context("reading the folder's listing")?;
    let answer: Value = serde_json::from_str(line.trim())
        .map_err(|_| anyhow::anyhow!("the folder's listing ended without one"))?;
    let Some(ready) = answer.get("prepared") else {
        drop(stdin);
        worker.wait();
        bail!("{}", answer.get("error").and_then(Value::as_str).unwrap_or("no listing"));
    };
    let ready: Ready = serde_json::from_value(ready.clone())?;
    // From here the carry folder is this server's, whatever happens next.
    let carry = ready.carry.clone().map(CarryFiles::owning);
    let snapshot = Snapshot::open(&out.path().join(MANIFEST))?;
    let index = Index::open(&out.path().join(INDEX), folder, ready.root_identity)?;
    // Both stay open; their names go now, so a server ended by a signal leaves nothing behind.
    drop(out);
    Ok(Prepared {
        index,
        snapshot,
        entries: ready.entries,
        kept: ready.kept,
        listed_ms: spawned.saturating_add(ready.listed_ms),
        encoded_ms: spawned.saturating_add(ready.encoded_ms),
        events: Events { worker, stdin: Some(stdin), lines, held: Vec::new() },
        _carry: carry,
    })
}

type Spawned = (Worker, Box<dyn Write + Send>, Box<dyn Read + Send>);

/// Starts `cmux link project prepare ARGS`. Its stderr is this server's (its log), and it stays
/// in this server's process group, so a stop ends it too.
#[cfg(not(test))]
fn spawn(args: Vec<String>) -> anyhow::Result<Spawned> {
    let exe = std::env::current_exe().context("cannot find this cmux binary")?;
    let mut command = cmux_process::Command::new(exe);
    command
        .args(["link", "project", "prepare"])
        .args(&args)
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::inherit());
    let mut child = command.spawn().context("cannot start the folder's listing")?;
    let stdin = child.stdin.take().context("no pipe to the folder's listing")?;
    let stdout = child.stdout.take().context("no pipe from the folder's listing")?;
    Ok((Worker::Process(child), Box::new(stdin), Box::new(stdout)))
}

/// [`child`] on a thread, over pipes: a unit test's binary has no `link project prepare`.
#[cfg(test)]
fn spawn(args: Vec<String>) -> anyhow::Result<Spawned> {
    let (input, to_child) = std::io::pipe()?;
    let (from_child, mut output) = std::io::pipe()?;
    let thread = std::thread::spawn(move || {
        if let Err(error) = child(&args, &mut BufReader::new(input), &mut output) {
            let _ = say(&mut output, &json!({"ok": false, "error": format!("{error:#}")}));
        }
    });
    Ok((Worker::Thread(Some(thread)), Box::new(to_child), Box::new(from_child)))
}

/// `cmux link project prepare --out DIR --at REMOTE --name N [--machine-id M] [--head]
/// [--store-stdin] FOLDER`: the child [`prepare`] runs (module docs).
pub(super) fn command(args: &[String]) -> anyhow::Result<Value> {
    let stdin = std::io::stdin();
    child(args, &mut stdin.lock(), &mut std::io::stdout())?;
    Ok(Value::Null)
}

/// The child's work, reading the server's lines from `input` and answering on `output`.
fn child(args: &[String], input: &mut dyn BufRead, output: &mut dyn Write) -> anyhow::Result<()> {
    let (mut out, mut at, mut name, mut machine, mut folder) = (None, None, None, None, None);
    let (mut head_first, mut store_handed) = (false, false);
    let mut words = args.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--out" => out = words.next().map(PathBuf::from),
            "--at" => at = words.next().cloned(),
            "--name" => name = words.next().cloned(),
            "--machine-id" => machine = words.next().cloned(),
            "--head" => head_first = true,
            "--store-stdin" => store_handed = true,
            other if other.starts_with("--") => bail!("unknown flag {other}"),
            other => folder = Some(PathBuf::from(other)),
        }
    }
    let out = out.context("--out is required")?;
    let at = at.context("--at is required")?;
    let name = name.context("--name is required")?;
    let folder = folder.context("the folder is required")?;
    let started = Instant::now();
    if store_handed && let Err(error) = store::take_handoff(input) {
        eprintln!("cmux link project: no store for the listing: {error:#}");
    }
    let lock = folder_lock(&folder);
    let (listed, carry) = if head_first {
        let dirs: Vec<String> = serde_json::from_slice(&std::fs::read(out.join(DIRS))?)?;
        head::list_full(&folder, dirs)?
    } else {
        let set = local::listed(&folder, local::Rules::Copy, None)?.0;
        let carry = projection_carry(&folder);
        (fitted(&folder, set, Vec::new(), carry.as_ref())?, carry)
    };
    let listed_ms = elapsed_ms(started);
    let snapshot = Snapshot::create(&out.join(MANIFEST), &listed.manifest)?;
    let encoded_ms = elapsed_ms(started);
    listed.index.save(&out.join(INDEX))?;
    let Listed { manifest, index, links } = listed;
    let ready = Ready {
        entries: manifest.len(),
        kept: manifest.kept_count(),
        manifest_bytes: snapshot.len(),
        root_identity: index.root_identity(),
        carry: carry.as_ref().map(|carry| carry.folder.clone()),
        listed_ms,
        encoded_ms,
    };
    drop(index);
    say(output, &json!({"prepared": ready}))?;
    // The costly part is done: the next listing of this folder may start, while this one waits
    // for a machine that may take hours to come back.
    drop(lock);
    // The server owns the carry folder now: it serves reads from it.
    if let Some(carry) = carry {
        carry.disown();
    }
    // Bring Back's base, made while the machine mounts the listing, kept only once it did.
    let made = (!base::kept(&folder, &at)).then(|| base_of_listing(&folder, &manifest, &links));
    drop(links);
    let mut line = String::new();
    if input.read_line(&mut line)? == 0 || line.trim() != "mounted" {
        return Ok(());
    }
    if project_hot::enabled() {
        let dirty = project_hot::dirty(&folder);
        say(output, &json!({"hot": project_hot::pick(&manifest, &dirty)}))?;
    }
    if let Some(made) = made
        && let Err(error) = made.and_then(|base| keep_base(&folder, &at, &base))
    {
        eprintln!("cmux link project: no base for Bring Back: {error:#}");
    }
    record_listing(machine.as_deref(), &name, &at, &folder, &snapshot);
    say(output, &json!({"recorded": true}))?;
    if store::on() {
        let split = cmux_projection::revision::split(&manifest);
        drop(manifest);
        let pair = super::pair_of(&name);
        match split.and_then(|split| store::publish(split, &pair)) {
            Ok(done) => {
                eprintln!(
                    "cmux link project: the listing is in the store: {} pieces, {} bytes sent",
                    done.pieces, done.sent
                );
                say(output, &json!({"published": done.root}))?;
            }
            Err(error) => {
                eprintln!("cmux link project: the listing stays off the store: {error:#}");
            }
        }
    }
    Ok(())
}

fn say(output: &mut dyn Write, line: &Value) -> anyhow::Result<()> {
    writeln!(output, "{line}")?;
    output.flush()?;
    Ok(())
}

/// Held while `folder` is listed, so two listings of it never run at once (module docs). None
/// when this Mac has no state folder to lock in: the listing goes on unserialized.
fn folder_lock(folder: &Path) -> Option<std::fs::File> {
    use std::os::unix::ffi::OsStrExt as _;
    let dir = servers_dir().ok()?;
    std::fs::create_dir_all(&dir).ok()?;
    let key = cmux_projection::revision::sha256_hex(folder.as_os_str().as_bytes());
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("listing-{}.lock", key.get(..16).unwrap_or(&key))))
        .ok()?;
    lock.lock().ok()?;
    Some(lock)
}
