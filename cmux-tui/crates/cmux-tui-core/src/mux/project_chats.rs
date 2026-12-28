//! The chat-index project sources (plans/cmux-next/projects.md section 3).
//! acpmux owns this machine's chat index and groups it into each harness's
//! project folders (`_acpmux/chat_projects`: every absolute chat folder with
//! the time of its newest chat). The daemon reads that list itself and
//! imports each harness whose list changed as one complete source
//! (`claude-code`, `codex`, ...), under the rules of `project.observe`: the
//! reducer normalizes and merges the paths and keeps the user's overlay. No
//! other process relays the list (layer-ownership.md L2: one writer path into
//! the project store).
//!
//! One connection follows the index (`_acpmux/chats_watch` with a one-chat
//! page: the watch is only the change signal). The watch's answer, each index
//! change that can change a list (`changes_projects`: a chat removed, a chat
//! in a folder not imported yet, a folder's time a step on; not a turn in a
//! folder already imported, nor a chat's activity) and each lag read the
//! grouped list again, one read at a time: changes that come during a read
//! fold into one more read. Nothing is imported while acpmux's
//! index has not started, chats are off or the read failed: a partial list
//! imported as complete would drop the harness from its projects. A harness
//! imported before that lists no folder now gets an empty complete list.
//!
//! A folder's time alone is imported in steps (`RECENCY_STEP_MS`): an agent
//! at work in a folder moves its time on with each turn, every few seconds,
//! and each import is a registry commit and a journal record. The time
//! orders the project list, which needs minutes, not seconds. A list whose
//! folders changed is imported at once.
//!
//! The thread starts with the agent chat watch (`agent_chat_notices.rs`) and
//! connects each time that watch reaches acpmux, so it shares that watch's
//! socket watch and never wakes on a timer. A connection that ends waits for
//! the next time the chat watch reaches acpmux. While the daemon runs, each
//! harness's last imported list is kept, so a reconnect imports only what
//! changed. A source the user turns on again (`project.source.update`) is the
//! exception: the store dropped its folders when it went off and skipped its
//! lists since, so its kept list is forgotten and a new connection reads the
//! index again.

use cmux_scope::ThreadBuilderExt as _;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, SyncSender, sync_channel};
use std::sync::{Arc, Mutex, MutexGuard, Weak};

use serde_json::{Value, json};

use super::Mux;
use crate::state::projects::Observation;

/// The id of the index watch request on each connection.
const WATCH_ID: u64 = 2;

/// How far a folder's time must move past its imported time before its
/// harness list is imported for that alone.
const RECENCY_STEP_MS: i64 = 10 * 60 * 1000;

/// Each harness's last imported list, by harness id.
type Imported = HashMap<String, Vec<Observation>>;

/// The thread's wake and the live connection, so it ends with its mux:
/// taking the sender ends a thread that waits for a wake, and shutting the
/// connection ends one that waits on acpmux's next line.
#[derive(Default)]
pub(super) struct ProjectChatsWake(Mutex<Wakes>);

#[derive(Default)]
struct Wakes {
    wake: Option<SyncSender<()>>,
    connection: Option<UnixStream>,
    /// The sources turned on again since the last import: their kept lists are forgotten.
    forget: Vec<String>,
    stopped: bool,
}

impl Wakes {
    fn stop(&mut self) {
        self.stopped = true;
        self.wake = None;
        if let Some(connection) = self.connection.take() {
            let _ = connection.shutdown(std::net::Shutdown::Both);
        }
    }
}

impl ProjectChatsWake {
    fn lock(&self) -> MutexGuard<'_, Wakes> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Drop for ProjectChatsWake {
    fn drop(&mut self) {
        self.lock().stop();
    }
}

impl Mux {
    /// Starts the chat-index import of acpmux at `socket` (once) and tries a
    /// first connection at once.
    pub(super) fn start_project_chats(self: &Arc<Self>, socket: PathBuf) {
        let (wake, woken) = sync_channel(1);
        {
            let mut wakes = self.project_chats.lock();
            if wakes.stopped || wakes.wake.is_some() {
                return;
            }
            wakes.wake = Some(wake);
        }
        let mux = Arc::downgrade(self);
        let spawned = std::thread::Builder::new()
            .name("mux-project-chats".into())
            .stack_size(256 * 1024)
            .spawn_erased(move || run(&mux, &socket, &woken));
        if spawned.is_err() {
            self.report_internal_diagnostic("chat project import not started");
            return;
        }
        self.wake_project_chats();
    }

    /// acpmux listens (again): connect when no connection is up. Wakes that
    /// come during a connection fold into one try after it.
    pub(super) fn wake_project_chats(&self) {
        if let Some(wake) = &self.project_chats.lock().wake {
            let _ = wake.try_send(());
        }
    }

    /// The user turned `source` on again (`project.source.update`). The store dropped its
    /// folders when it went off and skipped its lists since, so the list kept as imported no
    /// longer says what the store holds: forget it and read the index again. The read comes
    /// from a new connection (its watch answer), so no second writer shares the one in use.
    pub(crate) fn reimport_project_chats(&self, source: &str) {
        let mut wakes = self.project_chats.lock();
        let Some(wake) = wakes.wake.clone() else { return };
        wakes.forget.push(source.to_owned());
        if let Some(connection) = wakes.connection.take() {
            let _ = connection.shutdown(std::net::Shutdown::Both);
        }
        let _ = wake.try_send(());
    }

    /// Ends the thread, whether it waits for a wake or for acpmux (shutdown).
    pub(super) fn stop_project_chats(&self) {
        self.project_chats.lock().stop();
    }

    /// Keeps a clone of the live connection so a stop can end its read; false
    /// when the import already stopped.
    fn hold_project_chats_connection(&self, stream: &UnixStream) -> bool {
        let mut wakes = self.project_chats.lock();
        if wakes.stopped {
            return false;
        }
        wakes.connection = stream.try_clone().ok();
        true
    }

    fn release_project_chats_connection(&self) {
        self.project_chats.lock().connection = None;
    }

    /// The sources turned on again since the last call.
    fn take_project_chats_to_forget(&self) -> Vec<String> {
        std::mem::take(&mut self.project_chats.lock().forget)
    }
}

fn daemon_runs(mux: &Weak<Mux>) -> bool {
    mux.upgrade().is_some_and(|live| !live.shutting_down.load(std::sync::atomic::Ordering::Acquire))
}

fn run(mux: &Weak<Mux>, socket: &Path, woken: &Receiver<()>) {
    let mut imported = Imported::new();
    while woken.recv().is_ok() {
        if !daemon_runs(mux) {
            return;
        }
        // Nothing listens: the chat watch wakes this thread when acpmux does.
        let Ok(stream) = UnixStream::connect(socket) else { continue };
        {
            let Some(live) = mux.upgrade() else { return };
            if !live.hold_project_chats_connection(&stream) {
                return;
            }
        }
        if let Err(error) = follow(mux, stream, &mut imported) {
            eprintln!("cmux-tui: chat project import connection ended: {error}");
        }
        if let Some(live) = mux.upgrade() {
            live.release_project_chats_connection();
        }
    }
}

/// What one line from acpmux means for the import.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Signal {
    /// The watch is on, the index changed or the watch lagged: read the list.
    Changed,
    /// The answer to the read in flight (an error answer imports nothing).
    Projects,
    Other,
}

/// `asked` is the id of the `_acpmux/chat_projects` read in flight.
fn signal(message: &Value, asked: Option<u64>) -> Signal {
    if let Some(id) = message.get("id").and_then(Value::as_u64) {
        // A request from acpmux numbers its own ids: one equal to the read's is not its answer.
        if message.get("method").is_some() {
            return Signal::Other;
        }
        return if Some(id) == asked {
            Signal::Projects
        } else if id == WATCH_ID && message.get("result").is_some_and(Value::is_object) {
            Signal::Changed
        } else {
            Signal::Other
        };
    }
    let params = message.get("params");
    let param = |name: &str| params.and_then(|params| params.get(name)).and_then(Value::as_str);
    match message.get("method").and_then(Value::as_str) {
        // A chat's activity (attention, preview) changes no folder.
        Some("_acpmux/chat_changed") if param("kind") != Some("activity") => Signal::Changed,
        // A message past one frame never fits: asking again would send it again forever.
        Some("_acpmux/lagged") if param("reason") == Some("message_too_large") => Signal::Other,
        Some("_acpmux/chats_lagged" | "_acpmux/lagged") => Signal::Changed,
        _ => Signal::Other,
    }
}

/// Whether `entries` says more than the `imported` list of its harness
/// (both by path): other folders, or a folder used a step or more later.
fn says_more(imported: Option<&Vec<Observation>>, entries: &[Observation]) -> bool {
    let Some(imported) = imported else { return true };
    imported.len() != entries.len()
        || imported.iter().zip(entries).any(|(old, new)| {
            old.path != new.path || new.last_used_ms - old.last_used_ms >= RECENCY_STEP_MS
        })
}

/// The harness lists of a `_acpmux/chat_projects` answer to import, leaving
/// out each one that says no more than its `imported` list (`says_more`). A
/// harness in `imported` with no folder left gets an empty complete list. By
/// harness id, entries by path. Nothing while the index is not ready or
/// chats are off.
fn batches(result: &Value, imported: &Imported) -> Vec<(String, Vec<Observation>)> {
    let ready = result.get("ready").and_then(Value::as_bool).unwrap_or(false);
    let enabled = result.get("enabled").and_then(Value::as_bool).unwrap_or(true);
    if !ready || !enabled {
        return Vec::new();
    }
    let mut by_source: BTreeMap<String, Vec<Observation>> = BTreeMap::new();
    let rows = result.get("projects").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
    for row in rows {
        let field = |name: &str| row.get(name);
        let time = field("lastUsedMs");
        let last_used_ms = time
            .and_then(Value::as_i64)
            .or_else(|| time.and_then(Value::as_f64).map(|ms| ms as i64));
        let (Some(harness), Some(path), Some(last_used_ms)) = (
            field("harness").and_then(Value::as_str),
            field("path").and_then(Value::as_str),
            last_used_ms,
        ) else {
            continue;
        };
        by_source
            .entry(harness.to_owned())
            .or_default()
            .push(Observation { path: path.to_owned(), last_used_ms });
    }
    for source in imported.keys() {
        by_source.entry(source.clone()).or_default();
    }
    by_source
        .into_iter()
        .filter_map(|(source, mut entries)| {
            entries.sort_by(|a, b| a.path.cmp(&b.path));
            says_more(imported.get(&source), &entries).then_some((source, entries))
        })
        .collect()
}

/// Imports each changed harness list as its own commit, so a list the store
/// refuses (a bad harness id, too many folders) holds up no other harness.
fn import(mux: &Mux, result: &Value, imported: &mut Imported) {
    for source in mux.take_project_chats_to_forget() {
        imported.remove(&source);
    }
    for (source, entries) in batches(result, imported) {
        match mux.state_project_import_lists(&[(source.as_str(), entries.as_slice())]) {
            Ok(_) => {
                imported.insert(source, entries);
            }
            Err(error) => eprintln!("cmux-tui: chat project import of {source} failed: {error}"),
        }
    }
}

/// The chats whose turns change no project list: each one a read already
/// showed outside every list (a chat another chat started, a folder acpmux
/// does not list), and the chats asked about by the read in flight.
#[derive(Default)]
struct Quiet {
    keys: HashSet<String>,
    /// Chat key, harness and folder of each upsert the next answer settles.
    asked: Vec<(String, String, String)>,
}

/// At most this many quiet chats kept; past it they are forgotten, which
/// costs reads, never a missed change.
const QUIET_KEYS: usize = 4096;

impl Quiet {
    /// After an answer was imported: each chat asked about whose folder no
    /// imported list holds is quiet from now on.
    fn settle(&mut self, imported: &Imported) {
        for (key, harness, cwd) in std::mem::take(&mut self.asked) {
            let listed =
                imported.get(&harness).is_some_and(|list| list.iter().any(|seen| seen.path == cwd));
            if listed {
                continue;
            }
            if self.keys.len() >= QUIET_KEYS {
                self.keys.clear();
            }
            self.keys.insert(key);
        }
    }
}

/// Whether the index change `params` (`_acpmux/chat_changed`) can change a
/// harness's project list, so the list is read again. acpmux lists each
/// harness's absolute chat folders with the time of the newest chat
/// (`_acpmux/chat_projects`), and the import takes a folder's time only in
/// steps (`says_more`). So a turn of a chat in a folder its harness's list
/// already holds, less than a step newer, changes nothing, and neither does a
/// turn of a chat a read already left out (`Quiet`). A removal, a change that
/// names no chat and a chat in a folder not read yet may: read.
fn changes_projects(params: &Value, imported: &Imported, quiet: &mut Quiet) -> bool {
    let key = params.get("key").and_then(Value::as_str);
    if params.get("kind").and_then(Value::as_str) != Some("upsert") {
        if let Some(key) = key {
            quiet.keys.remove(key);
        }
        return true;
    }
    let chat = params.get("chat");
    let field = |name: &str| chat.and_then(|chat| chat.get(name));
    let (Some(key), Some(harness), Some(updated_ms)) =
        (key, field("harness").and_then(Value::as_str), field("updatedMs").and_then(Value::as_i64))
    else {
        return true;
    };
    // acpmux lists only absolute folders: a chat with none changes no list.
    let Some(cwd) = field("cwd").and_then(Value::as_str).filter(|cwd| cwd.starts_with('/')) else {
        return false;
    };
    let imported_at = imported
        .get(harness)
        .and_then(|list| list.iter().find(|seen| seen.path == cwd))
        .map(|seen| seen.last_used_ms);
    if let Some(at) = imported_at {
        return updated_ms - at >= RECENCY_STEP_MS;
    }
    if quiet.keys.contains(key) {
        return false;
    }
    quiet.asked.push((key.to_owned(), harness.to_owned(), cwd.to_owned()));
    true
}

/// The reads of one connection: at most one in flight, and whether a change
/// came during it.
struct Reads {
    asked: Option<u64>,
    again: bool,
    next_id: u64,
}

impl Reads {
    fn ask(&mut self, writer: &mut impl Write) -> std::io::Result<()> {
        if self.asked.is_some() {
            self.again = true;
            return Ok(());
        }
        let id = self.next_id;
        self.next_id += 1;
        let read =
            json!({"jsonrpc": "2.0", "id": id, "method": "_acpmux/chat_projects", "params": {}});
        writer.write_all(format!("{read}\n").as_bytes())?;
        self.asked = Some(id);
        Ok(())
    }
}

/// One connection, followed until it ends.
fn follow(mux: &Weak<Mux>, stream: UnixStream, imported: &mut Imported) -> std::io::Result<()> {
    let mut writer = stream.try_clone()?;
    // `observer`: this connection only watches, like the chat notices one, so it keeps no acpmux
    // daemon whose app has quit (acpmux `daemon/unused_exit.rs`, R-LIFECYCLE ORPHANS).
    let initialize = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": 1,
        "clientInfo": {"name": "cmux-tui-project-chats", "version": "1"},
        "clientCapabilities": {},
        "_meta": {"acpmux": {"observer": true}},
    }});
    let watch = json!({"jsonrpc": "2.0", "id": WATCH_ID, "method": "_acpmux/chats_watch",
        "params": {"enabled": true, "limit": 1}});
    writer.write_all(format!("{initialize}\n{watch}\n").as_bytes())?;
    let mut reader = BufReader::new(stream);
    let mut reads = Reads { asked: None, again: false, next_id: WATCH_ID + 1 };
    let mut quiet = Quiet::default();
    loop {
        // A whole line however long: the grouped list has one row per chat folder.
        let mut line = Vec::new();
        if reader.read_until(b'\n', &mut line)? == 0 {
            return Ok(());
        }
        if line.last() != Some(&b'\n') {
            return Err(std::io::Error::other("acpmux cut a line short"));
        }
        let Ok(message) = serde_json::from_slice::<Value>(&line) else { continue };
        match signal(&message, reads.asked) {
            Signal::Changed => {
                let change =
                    message.get("method").and_then(Value::as_str) == Some("_acpmux/chat_changed");
                let params = message.get("params").unwrap_or(&Value::Null);
                if !change || changes_projects(params, imported, &mut quiet) {
                    reads.ask(&mut writer)?;
                }
            }
            Signal::Projects => {
                reads.asked = None;
                let Some(live) = mux.upgrade() else { return Ok(()) };
                import(&live, message.get("result").unwrap_or(&Value::Null), imported);
                quiet.settle(imported);
                if std::mem::take(&mut reads.again) {
                    reads.ask(&mut writer)?;
                }
            }
            Signal::Other => {}
        }
    }
}

#[cfg(test)]
#[path = "project_chats_tests.rs"]
mod tests;
