//! `fs-watch-v1`: event-driven `fs.watch` and `fs.unwatch` over `notify`.
//!
//! Every watched path is validated first through [`FsService::stat`], reusing the exact
//! descriptor-relative root sandbox of `fs-v1`. Each watch observes the target's parent
//! directory non-recursively and filters to the target filename so atomic save-and-rename
//! editors trigger events cleanly. Watchers are capped per client and dropped on
//! `fs.unwatch` or client disconnect ([`client_left`]).

use std::collections::HashMap;
use std::ops::Deref;
use std::path::PathBuf;
#[cfg(test)]
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher as _};
use serde_json::{Value, json};

use super::super::MessageWriter;
use crate::fs_ops::stream;
use crate::fs_ops::{EntryKind, FsError, FsService};

/// Maximum concurrent file watches per control connection.
const MAX_WATCHES_PER_CLIENT: usize = 64;

/// Static installed service in production, or owned `Arc` in isolated unit tests.
#[derive(Clone)]
pub(super) enum FsServiceRef {
    Static(&'static FsService),
    #[cfg(test)]
    Owned(Arc<FsService>),
}

impl Deref for FsServiceRef {
    type Target = FsService;

    fn deref(&self) -> &Self::Target {
        match self {
            Self::Static(service) => service,
            #[cfg(test)]
            Self::Owned(service) => service,
        }
    }
}

struct ActiveWatch {
    _watcher: RecommendedWatcher,
}

type ClientWatchMap = HashMap<u64, HashMap<String, ActiveWatch>>;

fn registry() -> &'static Mutex<ClientWatchMap> {
    static REGISTRY: OnceLock<Mutex<ClientWatchMap>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

fn next_watch_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!("fsw-{}", NEXT.fetch_add(1, Ordering::Relaxed))
}

/// Drops every active file watch owned by `client` (called when its connection closes).
pub(crate) fn client_left(client: u64) {
    if let Ok(mut map) = registry().lock() {
        map.remove(&client);
    }
}

/// Handles `fs.watch` and `fs.unwatch` frames using the daemon's installed [`FsService`].
pub(super) fn handle(
    client: u64,
    service: Option<&'static FsService>,
    transport_allowed: bool,
    writer: &MessageWriter,
    line: &str,
) -> Value {
    handle_with(client, service.map(FsServiceRef::Static), transport_allowed, writer, line)
}

pub(super) fn handle_with(
    client: u64,
    service: Option<FsServiceRef>,
    transport_allowed: bool,
    writer: &MessageWriter,
    line: &str,
) -> Value {
    let Ok(Value::Object(request)) = serde_json::from_str::<Value>(line) else {
        return stream::answer(
            &Value::Null,
            Err(FsError::ParamsInvalid("not a JSON object".into())),
        );
    };
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let cmd = request.get("cmd").and_then(Value::as_str).unwrap_or("");
    if !transport_allowed {
        return stream::answer(&id, Err(FsError::PermissionDenied));
    }
    let Some(service) = service else {
        return stream::answer(&id, Err(FsError::Unavailable));
    };
    match cmd {
        "fs.watch" => start_watch(client, service, writer, &id, &request),
        "fs.unwatch" => stop_watch(client, &id, &request),
        _ => stream::answer(&id, Err(FsError::ParamsInvalid("unknown fs watch op".into()))),
    }
}

fn start_watch(
    client: u64,
    service: FsServiceRef,
    writer: &MessageWriter,
    id: &Value,
    request: &serde_json::Map<String, Value>,
) -> Value {
    let Some(path) = request.get("path").and_then(Value::as_str).filter(|p| !p.is_empty()) else {
        return stream::answer(id, Err(FsError::ParamsInvalid("path is required".into())));
    };
    let pre = match service.stat(path) {
        Ok(stat) => stat,
        Err(error) => return stream::answer(id, Err(error)),
    };
    if pre.entry.kind == EntryKind::Symlink {
        return stream::answer(id, Err(FsError::SymlinkInPath));
    }
    let target = PathBuf::from(path);
    let Some(parent) = target.parent().map(PathBuf::from) else {
        return stream::answer(
            id,
            Err(FsError::ParamsInvalid("path has no parent directory".into())),
        );
    };
    let Some(file_name) = target.file_name().map(std::ffi::OsStr::to_os_string) else {
        return stream::answer(id, Err(FsError::ParamsInvalid("path has no file name".into())));
    };

    {
        let Ok(map) = registry().lock() else {
            return stream::answer(id, Err(FsError::Unavailable));
        };
        if map.get(&client).is_some_and(|watches| watches.len() >= MAX_WATCHES_PER_CLIENT) {
            return stream::answer(
                id,
                Err(FsError::ParamsInvalid(
                    "too many active file watches on this connection".into(),
                )),
            );
        }
    }

    let watch_id = next_watch_id();
    let cb_watch_id = watch_id.clone();
    let cb_path = path.to_string();
    let cb_writer = writer.clone();
    let cb_service = service.clone();

    let watcher_result = notify::recommended_watcher(move |result: notify::Result<Event>| {
        let Ok(event) = result else {
            let _ = cb_writer.send_control(&json!({
                "event": "fs-changed",
                "watch_id": cb_watch_id,
                "path": cb_path,
                "kind": "resync",
            }));
            return;
        };
        if matches!(event.kind, EventKind::Access(_)) {
            return;
        }
        let touches_target = event
            .paths
            .iter()
            .any(|candidate| candidate.file_name() == Some(file_name.as_os_str()));
        if !touches_target {
            return;
        }
        let payload = match cb_service.stat(&cb_path) {
            Ok(stat) => json!({
                "event": "fs-changed",
                "watch_id": cb_watch_id,
                "path": cb_path,
                "kind": "modified",
                "revision": stat.revision,
            }),
            Err(FsError::NotFound) => json!({
                "event": "fs-changed",
                "watch_id": cb_watch_id,
                "path": cb_path,
                "kind": "deleted",
            }),
            Err(_) => json!({
                "event": "fs-changed",
                "watch_id": cb_watch_id,
                "path": cb_path,
                "kind": "resync",
            }),
        };
        let _ = cb_writer.send_control(&payload);
    });

    let mut watcher = match watcher_result {
        Ok(watcher) => watcher,
        Err(error) => {
            return stream::answer(
                id,
                Err(FsError::Failure(format!("fs.watch init failed: {error}"))),
            );
        }
    };
    if let Err(error) = watcher.watch(&parent, RecursiveMode::NonRecursive) {
        return stream::answer(id, Err(FsError::Failure(format!("fs.watch failed: {error}"))));
    }
    // Stat after installing the watcher so edits between initial validation and watch
    // registration are reflected in the returned revision (and a swapped-in symlink is refused).
    let initial = match service.stat(path) {
        Ok(stat) if stat.entry.kind == EntryKind::Symlink => {
            return stream::answer(id, Err(FsError::SymlinkInPath));
        }
        Ok(stat) => stat,
        Err(error) => return stream::answer(id, Err(error)),
    };

    let Ok(mut map) = registry().lock() else {
        return stream::answer(id, Err(FsError::Unavailable));
    };
    let client_watches = map.entry(client).or_default();
    if client_watches.len() >= MAX_WATCHES_PER_CLIENT {
        return stream::answer(
            id,
            Err(FsError::ParamsInvalid("too many active file watches on this connection".into())),
        );
    }
    client_watches.insert(watch_id.clone(), ActiveWatch { _watcher: watcher });
    stream::answer(
        id,
        Ok(json!({
            "watch_id": watch_id,
            "revision": initial.revision,
        })),
    )
}

fn stop_watch(client: u64, id: &Value, request: &serde_json::Map<String, Value>) -> Value {
    let Some(watch_id) = request.get("watch_id").and_then(Value::as_str).filter(|s| !s.is_empty())
    else {
        return stream::answer(id, Err(FsError::ParamsInvalid("watch_id is required".into())));
    };
    if let Ok(mut map) = registry().lock()
        && let Some(watches) = map.get_mut(&client)
    {
        watches.remove(watch_id);
        if watches.is_empty() {
            map.remove(&client);
        }
    }
    stream::answer(id, Ok(json!({})))
}

#[cfg(test)]
#[path = "fs_watch_tests.rs"]
mod tests;
