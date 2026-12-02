//! Mac-owned snapshots shared by the splices of one daemon socket. All daemon I/O and delta application run on
//! a separate connection; forwarding only clones an already published snapshot.
//! Losing the subscription invalidates every snapshot before reconnecting.
//! The workspace tree (1.3 MB at 5,000 workspaces) is fetched only when a reader asks for it with `wait_for`:
//! a restart or `tree-changed` marks it stale, and the next asker fetches it once for every concurrent asker.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::time::Instant;

const QUERY_WAIT: Duration = Duration::from_secs(5);
const IDLE_PROBE_INTERVAL: Duration = Duration::from_secs(15);
const MAX_SNAPSHOT_BYTES: u64 = 64 * 1024 * 1024;
const TREE: usize = 0;
const PERSONAL: usize = 1;
const LAYOUT: usize = 2;
type Views = [Option<Arc<Value>>; 3];

#[derive(Clone)]
pub(crate) struct WorkspaceCache {
    inner: Arc<CacheWorker>,
}

struct CacheWorker {
    published: Arc<Published>,
    task: tokio::task::JoinHandle<()>,
}

struct Published {
    views: Mutex<Views>,
    changed: tokio::sync::watch::Sender<()>,
    restart: tokio::sync::watch::Sender<()>,
    generation: AtomicU64,
    /// A reader waits for the tree. Set by `wait_for`, cleared once a tree is held; the worker fetches the tree
    /// only while it is set, so a daemon restart or `tree-changed` does not pull the whole tree nobody reads.
    tree_wanted: AtomicBool,
    /// Wakes the worker's read when `tree_wanted` is set, so an idle subscription fetches at once.
    demand: tokio::sync::watch::Sender<()>,
}

impl Published {
    fn new() -> Self {
        Self {
            views: Mutex::new([None, None, None]),
            changed: tokio::sync::watch::channel(()).0,
            restart: tokio::sync::watch::channel(()).0,
            generation: AtomicU64::new(0),
            tree_wanted: AtomicBool::new(false),
            demand: tokio::sync::watch::channel(()).0,
        }
    }

    fn want_tree(&self) {
        self.tree_wanted.store(true, Ordering::SeqCst);
        self.demand.send_replace(());
    }
}

impl WorkspaceCache {
    pub(crate) fn start(path: PathBuf) -> Self {
        static WORKERS: OnceLock<Mutex<HashMap<PathBuf, Weak<CacheWorker>>>> = OnceLock::new();
        let mut workers = WORKERS.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
        workers.retain(|_, worker| worker.strong_count() != 0);
        if let Some(inner) = workers.get(&path).and_then(Weak::upgrade) {
            return Self { inner };
        }
        let published = Arc::new(Published::new());
        let updates = Arc::clone(&published);
        let socket = path.clone();
        // The task owns only publication state, never CacheWorker: dropping the
        // last splice aborts I/O and reconnect backoff with no self-retaining cycle.
        let mut restart = updates.restart.subscribe();
        let task = tokio::spawn(async move {
            loop {
                restart.borrow_and_update();
                let generation = updates.generation.load(Ordering::SeqCst);
                tokio::select! {
                    biased;
                    _ = restart.changed() => continue,
                    _ = session(&socket, &updates, generation) => {}
                }
                publish(&updates, &[None, None, None], generation);
                // Explicit invalidation interrupts both the old subscription and
                // failure backoff; it never waits for the one-second retry.
                tokio::select! {
                    _ = restart.changed() => {},
                    () = tokio::time::sleep(Duration::from_secs(1)) => {},
                }
            }
        });
        let inner = Arc::new(CacheWorker { published, task });
        workers.insert(path, Arc::downgrade(&inner));
        Self { inner }
    }

    pub(crate) fn tree(&self) -> Option<Arc<Value>> {
        self.get(TREE)
    }
    pub(crate) fn personal(&self) -> Option<Arc<Value>> {
        self.get(PERSONAL)
    }
    pub(crate) fn layout(&self) -> Option<Arc<Value>> {
        self.get(LAYOUT)
    }

    fn get(&self, kind: usize) -> Option<Arc<Value>> {
        // The writer only swaps three Arc handles under this lock. JSON parsing,
        // tree edits and dropping old snapshots all happen outside it.
        self.inner.published.views.lock().ok()?.get(kind)?.clone()
    }

    /// Clear every shared view before forwarding a mutation's reply or
    /// signaling its completion. The generation changes under the publication
    /// lock, so an old in-flight snapshot cannot restore stale state. Restart
    /// requests coalesce; readers wait for required views with `wait_for`.
    pub(crate) fn invalidate(&self) {
        let published = &self.inner.published;
        let old = {
            let Ok(mut views) = published.views.lock() else { return };
            published.generation.fetch_add(1, Ordering::SeqCst);
            std::mem::take(&mut *views)
        };
        drop(old);
        published.changed.send_replace(());
        published.restart.send_replace(());
    }

    /// Used only by the side-request worker, never the keystroke forwarding
    /// task. Subscribe before inspecting state so a publication cannot be lost
    /// between the readiness check and awaiting a change. On timeout the caller
    /// checks the snapshots again and fails closed if any required one is absent.
    pub(crate) async fn wait_for(&self, tree: bool, personal: bool, layout: bool) {
        let required = [tree, personal, layout];
        let mut changed = self.inner.published.changed.subscribe();
        let wait = async {
            loop {
                let (ready, tree_missing) =
                    self.inner.published.views.lock().map_or((false, false), |views| {
                        let ready = required
                            .iter()
                            .zip(views.iter())
                            .all(|(required, view)| !required || view.is_some());
                        (ready, views[TREE].is_none())
                    });
                if tree && tree_missing {
                    self.inner.published.want_tree();
                }
                if ready || changed.changed().await.is_err() {
                    return;
                }
            }
        };
        let _ = tokio::time::timeout(QUERY_WAIT, wait).await;
    }
}

impl Drop for CacheWorker {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn publish(published: &Published, views: &Views, generation: u64) {
    let old = {
        let Ok(mut current) = published.views.lock() else { return };
        if published.generation.load(Ordering::SeqCst) != generation {
            return;
        }
        std::mem::replace(&mut *current, views.clone())
    };
    // A potentially large old JSON tree is destroyed without holding the lock.
    drop(old);
    published.changed.send_replace(());
}

#[derive(Default)]
struct Snapshots {
    views: Views,
    /// An event while a snapshot was in flight makes that answer insufficient.
    dirty: [bool; 3],
    pending: [Option<Instant>; 3],
    /// Deltas at/below this snapshot revision are already represented in it.
    tree_floor: Option<u64>,
    /// A transient optional-layout failure is retried on the next successful idle probe.
    retry_layout: bool,
}

impl Snapshots {
    fn invalidate(&mut self, kind: usize) {
        self.views[kind] = None;
        self.dirty[kind] = true;
        if kind == TREE {
            // Layout can authorize pinned workspaces only against the current tree.
            // Dirty also rejects a layout answer requested before this change.
            self.invalidate(LAYOUT);
        }
    }

    fn event(&mut self, event: &Value) -> Result<(), ()> {
        let name = event.get("event").and_then(Value::as_str).ok_or(())?;
        match name {
            "overflow" => return Err(()), // The daemon ended this subscription.
            "tree-changed" | "layout-changed" | "empty" => self.invalidate(TREE),
            "personal-changed" | "sidebar-layout-changed" => {
                self.invalidate(PERSONAL);
                self.invalidate(LAYOUT);
            }
            name if ["workspace-", "screen-", "pane-", "tab-"].iter().any(|p| name.starts_with(p)) => {
                let replaced = self.views[TREE].as_ref().is_some_and(|tree| {
                    ["registry_id", "generation"].iter().any(|key| {
                        event.get(*key).is_some_and(|incoming| tree["data"].get(*key) != Some(incoming))
                    })
                });
                if replaced {
                    for kind in 0..3 {
                        self.invalidate(kind);
                    }
                    return Ok(());
                }
                if self.views[TREE].is_some()
                    && self.tree_floor.is_some_and(|floor| {
                        event
                            .get("workspace_revision")
                            .and_then(Value::as_u64)
                            .is_some_and(|revision| revision <= floor)
                    })
                {
                    return Ok(());
                }
                let applied = self.views[TREE].clone().is_some_and(|tree| {
                    let mut next = (*tree).clone();
                    if apply_delta(&mut next, event).is_err() {
                        return false;
                    }
                    self.views[TREE] = Some(Arc::new(next));
                    true
                });
                if applied {
                    self.invalidate(LAYOUT);
                } else {
                    self.invalidate(TREE);
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn answer(&mut self, kind: usize, reply: Value) -> Result<(), ()> {
        self.pending[kind] = None;
        // A change arrived after this request was issued. Leave it unavailable
        // and issue one new request, instead of publishing an uncertain answer.
        if self.dirty[kind] {
            return Ok(());
        }
        let data = reply.get(if kind == LAYOUT { "result" } else { "data" });
        let valid = reply.get("ok") != Some(&Value::Bool(false))
            && data.is_some_and(|v| match kind {
                TREE => v.get("workspaces").is_some_and(Value::is_array),
                PERSONAL => {
                    v.get("groups").is_some_and(Value::is_array)
                        && v.get("workspaces").is_some_and(Value::is_array)
                }
                LAYOUT => v.get("sections").is_some_and(Value::is_array),
                _ => false,
            });
        if kind == TREE {
            self.tree_floor = valid.then(|| reply["data"]["workspace_revision"].as_u64()).flatten();
        }
        if !valid {
            self.views[kind] = None;
            // Layout is optional: preserve the healthy required snapshots. A
            // successful idle probe retries transient failures at the existing
            // bounded interval, even without events; unsupported operations wait
            // for an event. Neither failure starts an immediate retry loop.
            if kind == LAYOUT {
                self.retry_layout = !unsupported_layout(&reply);
                return Ok(());
            }
            return Err(());
        }
        if kind == LAYOUT {
            self.retry_layout = false;
        }
        self.views[kind] = Some(Arc::new(reply));
        Ok(())
    }
}

fn unsupported_layout(reply: &Value) -> bool {
    let error = &reply["error"];
    if error.get("code").and_then(Value::as_str) == Some("operation.unsupported") {
        return true;
    }
    let message = error.as_str().or_else(|| error.get("message").and_then(Value::as_str));
    message.is_some_and(|message| message.contains("unknown variant `sidebar_layout.get`"))
}

async fn session(path: &std::path::Path, published: &Published, generation: u64) -> Result<(), ()> {
    session_with_probe(path, published, generation, IDLE_PROBE_INTERVAL, QUERY_WAIT).await
}

/// The cache connection's hello: page records for surface checks, then the subscription.
fn cache_hello() -> String {
    format!(
        "{{\"cmd\":\"set-client-info\",\"id\":\"cache-hello\",\"name\":\"cmux-mobile-host\",\"kind\":\"cli\",\"capabilities\":[\"{}\",\"{}\"]}}\n{{\"cmd\":\"subscribe\",\"id\":\"cache-subscribe\",\"tree_events\":\"deltas\"}}\n",
        cmux_mobile_link::names::CONVERSATION_TABS,
        cmux_mobile_link::names::PAGE_TABS
    )
}

async fn session_with_probe(
    path: &std::path::Path,
    published: &Published,
    generation: u64,
    probe_interval: Duration,
    probe_timeout: Duration,
) -> Result<(), ()> {
    let stream =
        tokio::time::timeout(QUERY_WAIT, UnixStream::connect(path)).await.map_err(|_| ())?.map_err(|_| ())?;
    let (read, mut write) = stream.into_split();
    let mut reader = BufReader::new(read);
    // Subscribe before snapshots so no change between the snapshot and
    // subscription can go missing. Negotiate page records for surface checks.
    write.write_all(cache_hello().as_bytes()).await.map_err(|_| ())?;
    let mut state = Snapshots::default();
    let mut subscribed = false;
    let startup_deadline = Instant::now() + QUERY_WAIT;
    let mut next_probe = startup_deadline + probe_interval;
    let mut probe_deadline = None;
    let mut demand = published.demand.subscribe();
    // Kept across reads: a read cut short by a demand wake or the idle probe tick resumes the same line.
    let mut line = Vec::new();
    loop {
        if subscribed {
            demand.borrow_and_update();
            let want_tree = published.tree_wanted.load(Ordering::SeqCst);
            for kind in 0..3 {
                // A stale tree stays unfetched until a reader asks (see `tree_wanted`).
                if kind == TREE && !want_tree {
                    continue;
                }
                if state.pending[kind].is_none() && state.dirty[kind] {
                    state.dirty[kind] = false;
                    state.pending[kind] = Some(Instant::now() + QUERY_WAIT);
                    let request = match kind {
                        TREE => json!({"cmd":"list-workspaces", "id":"cache-tree"}),
                        PERSONAL => json!({"cmd":"list-personal", "id":"cache-personal"}),
                        _ => json!({"protocol":"cmux.protocol/2", "type":"request", "id":"cache-layout",
                            "operation":"sidebar_layout.get", "params":{"machine":"current", "session":"current"}}),
                    };
                    write.write_all(format!("{request}\n").as_bytes()).await.map_err(|_| ())?;
                }
            }
            if state.pending.iter().all(Option::is_none)
                && probe_deadline.is_none()
                && Instant::now() >= next_probe
            {
                write.write_all(b"{\"cmd\":\"identify\",\"id\":\"cache-probe\"}\n").await.map_err(|_| ())?;
                probe_deadline = Some(Instant::now() + probe_timeout);
            }
        }
        let deadline = if subscribed {
            let snapshot_deadline = state.pending.iter().flatten().min().copied();
            snapshot_deadline.or(probe_deadline).or(Some(next_probe))
        } else {
            Some(startup_deadline)
        };
        // Bound a corrupt local peer without retaining unbounded partial input.
        let mut bounded = (&mut reader).take((MAX_SNAPSHOT_BYTES + 1).saturating_sub(line.len() as u64));
        let read = async {
            match deadline {
                Some(deadline) => {
                    tokio::time::timeout_at(deadline, bounded.read_until(b'\n', &mut line)).await.ok()
                }
                None => Some(bounded.read_until(b'\n', &mut line).await),
            }
        };
        let read = tokio::select! {
            biased;
            // A reader asked for the tree: issue its snapshot now, not at the next line or probe tick.
            _ = demand.changed(), if subscribed => continue,
            read = read => read,
        };
        let count = match read {
            Some(result) => result.map_err(|_| ())?,
            None if subscribed && state.pending.iter().all(Option::is_none) && probe_deadline.is_none() => {
                // No snapshot is outstanding: the idle deadline is the
                // probe tick. Send the cheap probe before declaring this
                // subscription stale, then bound the response wait.
                write.write_all(b"{\"cmd\":\"identify\",\"id\":\"cache-probe\"}\n").await.map_err(|_| ())?;
                probe_deadline = Some(Instant::now() + probe_timeout);
                continue;
            }
            None => return Err(()),
        };
        if count == 0 || line.len() as u64 > MAX_SNAPSHOT_BYTES || line.last() != Some(&b'\n') {
            return Err(());
        }
        let value: Value = serde_json::from_slice(&line).map_err(|_| ())?;
        line.clear();
        if value.get("event").is_some() {
            state.event(&value)?;
        } else {
            match value.get("id").and_then(Value::as_str) {
                Some("cache-hello") if value.get("ok") != Some(&Value::Bool(true)) => return Err(()),
                Some("cache-subscribe") => {
                    if value.get("ok") != Some(&Value::Bool(true)) {
                        return Err(());
                    }
                    subscribed = true;
                    state.dirty = [true; 3];
                    next_probe = Instant::now() + probe_interval;
                }
                Some("cache-tree") => state.answer(TREE, value)?,
                Some("cache-personal") => state.answer(PERSONAL, value)?,
                Some("cache-layout") => state.answer(LAYOUT, value)?,
                Some("cache-probe") => {
                    if value.get("ok") != Some(&Value::Bool(true)) {
                        return Err(());
                    }
                    probe_deadline = None;
                    next_probe = Instant::now() + probe_interval;
                    if state.retry_layout && state.pending[LAYOUT].is_none() {
                        state.dirty[LAYOUT] = true;
                    }
                }
                Some("cache-hello") => {}
                _ => return Err(()),
            }
        }
        if state.views[TREE].is_some() {
            published.tree_wanted.store(false, Ordering::SeqCst);
        }
        publish(published, &state.views, generation);
    }
}

/// Apply an authoritative entity delta. Unknown parents or malformed payloads
/// require a snapshot; never keep a partly applied tree available to policy.
fn apply_delta(tree: &mut Value, event: &Value) -> Result<(), ()> {
    let data = tree.get_mut("data").ok_or(())?;
    // A restarted daemon cannot amend an earlier registry's authorization view.
    for key in ["registry_id", "generation"] {
        if let Some(incoming) = event.get(key)
            && data.get(key) != Some(incoming)
        {
            return Err(());
        }
    }
    if let (Some(current), Some(incoming)) = (
        data.get("workspace_revision").and_then(Value::as_u64),
        event.get("workspace_revision").and_then(Value::as_u64),
    ) {
        // A subscription event already included in the snapshot may arrive late.
        if incoming < current {
            return Ok(());
        }
        if incoming > current.saturating_add(1) {
            return Err(());
        }
    }
    let name = event.get("event").and_then(Value::as_str).ok_or(())?;
    let (level, operation) = name.split_once('-').ok_or(())?;
    let workspace = event.get("workspace").and_then(Value::as_u64).ok_or(())?;
    let workspaces = data.get_mut("workspaces").and_then(Value::as_array_mut).ok_or(())?;
    let (entities, id, key) = match level {
        "workspace" => (workspaces, workspace, "id"),
        "screen" | "pane" | "tab" => {
            let ws = find(workspaces, "id", workspace)?;
            let screens = ws.get_mut("screens").and_then(Value::as_array_mut).ok_or(())?;
            let screen = event.get("screen").and_then(Value::as_u64).ok_or(())?;
            if level == "screen" {
                (screens, screen, "id")
            } else {
                let screen = find(screens, "id", screen)?;
                let panes = screen.get_mut("panes").and_then(Value::as_array_mut).ok_or(())?;
                let pane = event.get("pane").and_then(Value::as_u64).ok_or(())?;
                if level == "pane" {
                    (panes, pane, "id")
                } else {
                    let pane = find(panes, "id", pane)?;
                    let tabs = pane.get_mut("tabs").and_then(Value::as_array_mut).ok_or(())?;
                    (tabs, event.get("surface").and_then(Value::as_u64).ok_or(())?, "surface")
                }
            }
        }
        _ => return Err(()),
    };
    let position = entities.iter().position(|entity| entity.get(key).and_then(Value::as_u64) == Some(id));
    if level == "tab"
        && (matches!(operation, "added" | "closed")
            || event.get("index").is_some_and(|index| index.as_u64() != position.map(|index| index as u64)))
    {
        // Tab deltas carry the tab, but not the pane's active_tab index. An
        // insertion, removal or reorder can change both that index and which
        // tab is selected. Refetch the authoritative pane before choosing a
        // new terminal's cwd; preserving the old index or surface would guess.
        return Err(());
    }
    if operation == "closed" {
        if let Some(position) = position {
            entities.remove(position);
        }
    } else {
        if position.is_none() && operation != "added" {
            return Err(());
        }
        if !matches!(operation, "added" | "changed" | "renamed" | "moved") {
            return Err(());
        }
        let entity =
            event.get("entity").filter(|e| e.get(key).and_then(Value::as_u64) == Some(id)).ok_or(())?.clone();
        // Replacements carry complete child collections. Keep their order unless
        // the event explicitly supplies the new position.
        let index = event
            .get("index")
            .and_then(Value::as_u64)
            .map(|n| usize::try_from(n).map_err(|_| ()))
            .transpose()?
            .or(position)
            .unwrap_or(entities.len());
        if let Some(position) = position {
            entities.remove(position);
        }
        if index > entities.len() {
            return Err(());
        }
        entities.insert(index, entity);
    }
    if let Some(revision) = event.get("workspace_revision") {
        data["workspace_revision"] = revision.clone();
    }
    Ok(())
}

fn find<'a>(entities: &'a mut [Value], key: &str, id: u64) -> Result<&'a mut Value, ()> {
    entities.iter_mut().find(|entity| entity.get(key).and_then(Value::as_u64) == Some(id)).ok_or(())
}

#[cfg(test)]
#[path = "workspace_cache_tests.rs"]
mod tests;
