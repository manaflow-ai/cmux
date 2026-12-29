//! Bring Back, pin/unpin, warm, unsynced, free, and detach handlers for [`super`].

use super::*;

#[derive(Deserialize)]
pub(super) struct WayBackLine {
    pub(super) name: String,
    #[serde(default)]
    pub(super) paths_bytes: u64,
    /// [`BROUGHT_BACK`]'s mark.
    #[serde(default)]
    pub(super) mark: Option<String>,
    /// [`RELEASE`]'s reason.
    #[serde(default)]
    pub(super) why: Option<String>,
    /// [`PIN`]'s and [`UNPIN`]'s path, relative to the projected folder.
    #[serde(default)]
    pub(super) path: Option<String>,
    /// [`WARM`]'s paths, relative to the projected folder.
    #[serde(default)]
    pub(super) paths: Vec<String>,
    /// [`DETACH`]'s chat: the one that removed the folder.
    #[serde(default)]
    pub(super) chat: Option<String>,
    /// [`HEAD_ONLY`]'s reason: why the whole folder will not come.
    #[serde(default)]
    pub(super) reason: Option<String>,
    /// [`LAYER`]: leave dependency, cache and build folders out of the listing
    /// (`cmux_projection::layer::Layer::collect_pruned`); they follow it as `pruned_bytes`.
    #[serde(default)]
    pub(super) prune: bool,
}

/// A projection name: 1-64 letters, digits, `-` or `_`.
pub(super) fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(&byte))
}

/// The state folder of projection `name` (upper layer, whiteouts, cache).
pub(super) fn state_of(name: &str) -> Result<PathBuf, Refusal> {
    cmux_tui_platform::platform::workspace_state_dir()
        .map(|dir| dir.join("projections").join(name))
        .ok_or(("projection.unavailable", "no state folder".to_owned()))
}

/// Serves one of Bring Back's dials (module docs): its answer line on `writer`, the bytes after
/// it through `framed(writer)` (text lines on a `"lines": true` dial), or the refusal.
pub(super) fn way_back<W: Write, F: Write>(
    cmd: &str,
    first: &str,
    id: &Value,
    reader: &mut impl Read,
    mut writer: W,
    framed: impl FnOnce(W) -> F,
) {
    let (data, body) = match way_back_answer(cmd, first, reader) {
        Ok(answer) => answer,
        Err((code, message)) => {
            let _ = send_line(
                &mut writer,
                &json!({"id": id, "ok": false, "error": message, "error_code": code}),
            );
            return;
        }
    };
    if send_line(&mut writer, &json!({"id": id, "ok": true, "data": data})).is_err() {
        return;
    }
    // Past the answer line an error just ends the stream; the Mac sees it short.
    let mut body_writer = std::io::BufWriter::with_capacity(256 * 1024, framed(writer));
    let _ = match body {
        WayBackBody::None => Ok(()),
        WayBackBody::Bytes(bytes) => body_writer.write_all(&bytes),
        WayBackBody::Files(state, paths) => {
            cmux_projection::layer::send_files(&state, &paths, &mut body_writer)
                .map(|_| ())
                .map_err(std::io::Error::other)
        }
    };
    let _ = body_writer.flush();
}

/// What one of Bring Back's dials sends after its answer line.
pub(super) enum WayBackBody {
    None,
    Bytes(Vec<u8>),
    Files(PathBuf, Vec<String>),
}

/// The `data` of one of Bring Back's answers and the bytes that follow it, after reading what
/// the dial sends.
pub(super) fn way_back_answer(
    cmd: &str,
    first: &str,
    reader: &mut impl Read,
) -> Result<(Value, WayBackBody), Refusal> {
    let line: WayBackLine = serde_json::from_str(first)
        .map_err(|error| ("projection.params_invalid", format!("bad request: {error}")))?;
    if !valid_name(&line.name) {
        return Err(("projection.params_invalid", "a name is 1-64 letters, digits, - or _".into()));
    }
    let state = state_of(&line.name)?;
    let io = |error: &dyn std::fmt::Display| ("projection.io", error.to_string());
    match cmd {
        LAYER => {
            if !state.is_dir() {
                return Err(("projection.unknown", format!("no projection {} here", line.name)));
            }
            // Taken before the listing: a write between the two makes the mark older than the
            // listing, so `projection.brought_back` finds it changed and keeps everything.
            let mark = cmux_projection::state::mark(&state).map_err(|error| io(&error))?;
            let (layer, pruned) = if line.prune {
                cmux_projection::layer::Layer::collect_pruned(&state)
            } else {
                cmux_projection::layer::Layer::collect(&state).map(|layer| (layer, Vec::new()))
            }
            .map_err(|error| io(&error))?;
            let mut encoded = layer.encode().map_err(|error| io(&error))?;
            let data = if line.prune {
                // The pruned folders follow the listing, so a dial with thousands of them
                // (`__pycache__` in every package) never makes a long answer line.
                let more = cmux_projection::layer::Layer::encode_pruned(&pruned)
                    .map_err(|error| io(&error))?;
                let data = json!({"bytes": encoded.len(), "upper": layer.upper.len(),
                "whiteouts": layer.whiteouts.len(), "mark": mark,
                "pruned_bytes": more.len(), "kept_on_machine": {
                    "folders": pruned.len(),
                    "files": pruned.iter().map(|folder| folder.files).sum::<u64>(),
                    "bytes": pruned.iter().map(|folder| folder.bytes).sum::<u64>(),
                }});
                encoded.extend_from_slice(&more);
                data
            } else {
                json!({"bytes": encoded.len(), "upper": layer.upper.len(),
                       "whiteouts": layer.whiteouts.len(), "mark": mark})
            };
            Ok((data, WayBackBody::Bytes(encoded)))
        }
        UNSYNCED => {
            if !state.is_dir() {
                return Err(("projection.unknown", format!("no projection {} here", line.name)));
            }
            Ok((unsynced(&state, line.prune).map_err(|error| io(&error))?, WayBackBody::None))
        }
        FILES => {
            if line.paths_bytes > MAX_PATHS_BYTES {
                return Err(("projection.too_large", "too many paths".into()));
            }
            let mut raw = Vec::new();
            reader.take(line.paths_bytes).read_to_end(&mut raw).map_err(|error| io(&error))?;
            if raw.len() as u64 != line.paths_bytes {
                return Err(("projection.io", "the dial ended inside the paths".into()));
            }
            let text = String::from_utf8(raw)
                .map_err(|_| ("projection.params_invalid", "paths are not UTF-8".to_owned()))?;
            let paths: Vec<String> =
                text.lines().filter(|path| !path.is_empty()).map(str::to_owned).collect();
            Ok((json!({}), WayBackBody::Files(state, paths)))
        }
        BROUGHT_BACK | RELEASE => Ok((free(cmd, &line, &state)?, WayBackBody::None)),
        DETACH => Ok((detach(&line, &state)?, WayBackBody::None)),
        PIN | UNPIN | PINS | WARM => Ok((pin_answer(cmd, &line)?, WayBackBody::None)),
        SYNC_STATUS => Ok((sync_status::answer(&line)?, WayBackBody::None)),
        HEAD_ONLY => Ok((head_only(&line)?, WayBackBody::None)),
        _ => {
            end(
                &mut projections().lock().unwrap_or_else(PoisonError::into_inner),
                &line.name,
                None,
            );
            let dropped = state.is_dir();
            if dropped {
                std::fs::remove_dir_all(&state).map_err(|error| io(&error))?;
            }
            Ok((json!({"dropped": dropped}), WayBackBody::None))
        }
    }
}

/// The most pruned folders [`UNSYNCED`]'s answer names.
const UNSYNCED_FOLDERS: usize = 256;

/// [`UNSYNCED`]'s answer for the projection whose state folder is `state` (module docs).
pub(super) fn unsynced(state: &Path, prune: bool) -> anyhow::Result<Value> {
    let (layer, pruned) = if prune {
        cmux_projection::layer::Layer::collect_pruned(state)?
    } else {
        (cmux_projection::layer::Layer::collect(state)?, Vec::new())
    };
    let (files, bytes) = layer
        .upper
        .iter()
        .filter(|entry| entry.kind != cmux_projection::manifest::Kind::Dir)
        .fold((0u64, 0u64), |(files, bytes), entry| {
            (files.saturating_add(1), bytes.saturating_add(entry.size))
        });
    Ok(if prune {
        json!({"files": files, "bytes": bytes, "deleted": layer.whiteouts.len(),
        "kept_on_machine": {
            "folders": pruned.len(),
            "files": pruned.iter().map(|folder| folder.files).sum::<u64>(),
            "bytes": pruned.iter().map(|folder| folder.bytes).sum::<u64>(),
            "paths": pruned.iter().take(UNSYNCED_FOLDERS).map(|f| &f.path).collect::<Vec<_>>(),
        }})
    } else {
        json!({"files": files, "bytes": bytes, "deleted": layer.whiteouts.len()})
    })
}

/// [`PIN`], [`UNPIN`] or [`PINS`] of projection `line.name`, mounted here (module docs).
pub(super) fn pin_answer(cmd: &str, line: &WayBackLine) -> Result<Value, Refusal> {
    let projected =
        projections().lock().unwrap_or_else(PoisonError::into_inner).get(&line.name).cloned();
    let Some(projected) = projected else {
        return Err((
            "projection.unknown",
            format!("projection {} is not mounted here", line.name),
        ));
    };
    let Some(pins) = projected.pins() else {
        return Err(("projection.unavailable", "projected folders mount on Linux only".into()));
    };
    let path = || {
        line.path.as_deref().ok_or(("projection.params_invalid", format!("{cmd} needs the path")))
    };
    let mut data = match cmd {
        PIN => {
            let path = path()?;
            let report = pins
                .pin(path)
                .map_err(|errno| pin_refusal(errno, path, "not in the projected folder"))?;
            let away = report.first_error == Some(cmux_projection::FetchError::Away.errno());
            json!({"path": path, "files": report.files, "bytes": report.bytes,
                   "fetched_bytes": report.fetched_bytes, "failed": report.failed,
                   "first_error": report.first_error, "away": away})
        }
        UNPIN => {
            let path = path()?;
            pins.unpin(path).map_err(|errno| pin_refusal(errno, path, "not pinned"))?;
            json!({"path": path, "unpinned": true})
        }
        WARM => {
            // A cache fill, not a pin: no pin status in its answer.
            let report = pins.warm(&line.paths, WARM_MAX_FILES, WARM_MAX_BYTES);
            let away = report.first_error == Some(cmux_projection::FetchError::Away.errno());
            return Ok(json!({"files": report.files, "bytes": report.bytes,
                             "fetched_bytes": report.fetched_bytes, "failed": report.failed,
                             "first_error": report.first_error, "away": away}));
        }
        _ => json!({}),
    };
    if let (Some(fields), Value::Object(status)) = (data.as_object_mut(), pin_status(pins)) {
        fields.extend(status);
    }
    Ok(data)
}

/// A pin's or an unpin's `errno` as an answer's code and message.
/// `missing` says what `ENOENT` means for it.
pub(super) fn pin_refusal(errno: i32, path: &str, missing: &str) -> Refusal {
    let shown = if path.is_empty() { "the whole folder" } else { path };
    match errno {
        libc::ENOENT => ("projection.not_found", format!("{shown}: {missing}")),
        libc::ENOSPC => (
            "projection.no_space",
            format!("{shown}: pinning it would leave too little free disk on this machine"),
        ),
        libc::EINVAL => ("projection.params_invalid", format!("{shown}: not a path in the folder")),
        errno => {
            ("projection.io", format!("{shown}: {}", std::io::Error::from_raw_os_error(errno)))
        }
    }
}

/// `{"pinned_bytes", "pins"}` of `overlay` (module docs).
pub(super) fn pin_status(overlay: &cmux_projection::overlay::Overlay) -> Value {
    let pins: Vec<Value> = overlay
        .pin_states()
        .into_iter()
        .map(|pin| {
            let complete = pin.complete();
            let mut value = serde_json::to_value(pin).unwrap_or(Value::Null);
            if let Some(fields) = value.as_object_mut() {
                fields.insert("complete".into(), Value::Bool(complete));
            }
            value
        })
        .collect();
    json!({"pinned_bytes": overlay.pinned_bytes(), "pins": pins})
}

impl Projected {
    /// The overlay whose pins this mount keeps.
    #[cfg(target_os = "linux")]
    pub(super) fn pins(&self) -> Option<&cmux_projection::overlay::Overlay> {
        Some(&self.overlay)
    }

    /// None off Linux, where nothing mounts.
    #[cfg(not(target_os = "linux"))]
    pub(super) fn pins(&self) -> Option<&cmux_projection::overlay::Overlay> {
        None
    }
}

/// [`BROUGHT_BACK`] or [`RELEASE`] of projection `line.name`, whose state folder is `state`: the
/// record says why, the projection ends and its state goes; the bytes freed. A brought-back upper
/// layer written since the Mac's mark (before the unmount or after it) stays whole:
/// `projection.edited_since`.
pub(super) fn free(cmd: &str, line: &WayBackLine, state: &Path) -> Result<Value, Refusal> {
    use cmux_projection::reap::{self, Why};
    use cmux_projection::state::{self as record, BroughtBack, Release, Released};
    let io = |error: std::io::Error| ("projection.io", error.to_string());
    let edited = |now: String| {
        let message = format!("the upper layer changed since Bring Back read it (now {now})");
        ("projection.edited_since", message)
    };
    let now = record::ms_of(std::time::SystemTime::now());
    // Held throughout: no mount of this name starts while its state goes.
    let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    let record = record::read(state);
    let recorded_at = record
        .as_ref()
        .map(|r| r.at.clone())
        .or_else(|| table.get(&line.name).map(|projected| projected.at.clone()))
        .unwrap_or_default();
    // Detach gave up this path. Only the state directory still belongs to this projection.
    let at = (!recorded_at.as_os_str().is_empty() && record.is_none_or(|r| r.detached.is_none()))
        .then_some(recorded_at.as_path());
    let why = if cmd == BROUGHT_BACK {
        let Some(mark) = line.mark.as_deref() else {
            return Err(("projection.params_invalid", "brought_back needs the mark".into()));
        };
        if !state.is_dir() {
            return Err(("projection.unknown", format!("no projection {} here", line.name)));
        }
        let current = record::mark(state).map_err(io)?;
        if current != mark {
            return Err(edited(current));
        }
        record::update(state, &recorded_at, |found| {
            found.brought_back = Some(BroughtBack { ms: now, mark: mark.to_owned() });
        })
        .map_err(io)?;
        end(&mut table, &line.name, at);
        // A write that landed before the unmount is in the upper layer now.
        let current = record::mark(state).map_err(io)?;
        if current != mark {
            return Err(edited(current));
        }
        Why::BroughtBack
    } else {
        let Some(release) = Release::parse(line.why.as_deref().unwrap_or("archived")) else {
            return Err(("projection.params_invalid", "why is archived or deleted".into()));
        };
        if state.is_dir() {
            record::update(state, &recorded_at, |found| {
                found.released = Some(Released { ms: now, why: release });
            })
            .map_err(io)?;
        }
        end(&mut table, &line.name, at);
        release.into()
    };
    let freed = reap::free_projection(state, at, why);
    drop(table);
    let freed = freed.map_err(io)?;
    eprintln!("cmux projection: freed {} ({}): {freed} bytes", state.display(), why.as_str());
    Ok(json!({"freed_bytes": freed, "dropped": true}))
}

/// The notice that tells the agent folder `at` was removed from its chat.
#[must_use]
pub(crate) fn detach_notice(at: &Path) -> (String, String) {
    let title = format!("The folder {} was removed from this chat", at.display());
    let body = format!(
        "The person removed {} from this chat. It is no longer mounted here: new reads of it fail \
         and every write is refused (EROFS, read-only file system). Nothing you wrote there is \
         lost: your edits up to now are kept on this machine for the person to bring back to \
         their Mac or discard. Do not recreate the folder or copy its files elsewhere to get \
         around this; carry on with the folders this chat still has.",
        at.display()
    );
    (title, body)
}

/// [`DETACH`] of projection `line.name`, whose state folder is `state`: sealed now, unmounted
/// lazily, recorded detached, the agents told. Never deletes state.
pub(super) fn detach(line: &WayBackLine, state: &Path) -> Result<Value, Refusal> {
    detach_with_timeout(line, state, std::time::Duration::from_secs(5))
}

pub(super) fn detach_with_timeout(
    line: &WayBackLine,
    state: &Path,
    drain_timeout: std::time::Duration,
) -> Result<Value, Refusal> {
    #[cfg(not(target_os = "linux"))]
    let _ = drain_timeout;
    use cmux_projection::state::{self as record, Detached};
    let io = |error: std::io::Error| ("projection.io", error.to_string());
    if !state.is_dir() {
        return Err(("projection.unknown", format!("no projection {} here", line.name)));
    }
    if let Some(chat) = line.chat.as_deref()
        && (chat.is_empty() || chat.len() > 128 || chat.chars().any(char::is_control))
    {
        return Err(("projection.params_invalid", "chat is a chat id".into()));
    }
    let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    #[cfg(target_os = "linux")]
    if let Some(projected) = table.get(&line.name).cloned() {
        // An admitted copy-up can be waiting for bytes from the Mac. Other projections
        // must remain usable while it finishes. Only unmount the instance we sealed.
        drop(table);
        if !projected.overlay.seal(drain_timeout) {
            return Err((
                "projection.busy",
                format!(
                    "projection {} is draining admitted writes; new writes are refused, \
                     mount and edits are kept; retry detach when the writes finish",
                    line.name
                ),
            ));
        }
        table = projections().lock().unwrap_or_else(PoisonError::into_inner);
        if !table.get(&line.name).is_some_and(|current| Arc::ptr_eq(current, &projected)) {
            return Err((
                "projection.busy",
                format!("projection {} changed during detach", line.name),
            ));
        }
    }
    let found = table.remove(&line.name);
    let previous = record::read(state);
    let already_detached = previous.as_ref().is_some_and(|r| r.detached.is_some());
    let at = previous
        .map(|found| found.at)
        .or_else(|| found.as_ref().map(|projected| projected.at.clone()));
    let recorded_at = at.clone().unwrap_or_default();
    let was_mounted = found.is_some();
    if let Some(projected) = found {
        projected.link.detach();
        #[cfg(target_os = "linux")]
        {
            // Out of the folder tree now; the session ends once the last open file closes.
            cmux_projection::mount::unmount_stale(&projected.at);
            // The empty mount point goes too, so a write there after the removal fails (ENOENT)
            // instead of landing on this machine's disk outside every projection. Only if empty.
            let _ = std::fs::remove_dir(&projected.at);
            if let Some(mounted) =
                projected.mounted.lock().unwrap_or_else(PoisonError::into_inner).take()
            {
                let _ = std::thread::Builder::new()
                    .name("projection-detach".into())
                    .spawn(move || mounted.unmount());
            }
        }
    } else if !already_detached && !table.values().any(|other| Some(&other.at) == at.as_ref()) {
        end(&mut table, &line.name, at.as_deref());
    }
    let now = record::ms_of(std::time::SystemTime::now());
    record::update(state, &recorded_at, |found| {
        found.detached = Some(Detached { ms: now, chat: line.chat.clone() });
    })
    .map_err(io)?;
    drop(table);
    let mark = record::mark(state).map_err(io)?;
    eprintln!(
        "cmux projection: detached {} ({}), edits kept at mark {mark}",
        line.name,
        recorded_at.display()
    );
    if let Some(teller) = away_teller().get() {
        let (title, body) = detach_notice(&recorded_at);
        let prompt_id = format!("projection-detach-{}-{now}", line.name);
        teller(&recorded_at, line.chat.as_deref(), &prompt_id, &title, &away_prompt(&title, &body));
    }
    Ok(json!({"detached": true, "was_mounted": was_mounted, "mark": mark}))
}

/// Ends projection `name`: this daemon's mount of it, or a dead daemon's mount left at `at`.
/// `table` is [`projections`], held.
pub(super) fn end(table: &mut HashMap<String, Arc<Projected>>, name: &str, at: Option<&Path>) {
    if let Some(old) = table.remove(name) {
        old.link.detach();
        #[cfg(target_os = "linux")]
        if let Some(mounted) = old.mounted.lock().unwrap_or_else(PoisonError::into_inner).take() {
            mounted.unmount();
        }
        return;
    }
    #[cfg(target_os = "linux")]
    if let Some(at) = at.filter(|at| is_mount(at)) {
        cmux_projection::mount::unmount_stale(at);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = at;
}

/// Whether `at` is a mount point (or a dead one: a FUSE mount whose daemon is gone fails `stat`).
#[cfg(target_os = "linux")]
pub(super) fn is_mount(at: &Path) -> bool {
    use std::os::unix::fs::MetadataExt as _;
    match (std::fs::symlink_metadata(at), at.parent().map(std::fs::metadata)) {
        (Err(error), _) => error.kind() != std::io::ErrorKind::NotFound,
        (Ok(meta), Some(Ok(parent))) => meta.dev() != parent.dev(),
        (Ok(_), _) => false,
    }
}

pub(super) fn attached_in(state: &Path, at: &Path) {
    let now = cmux_projection::state::ms_of(std::time::SystemTime::now());
    let _ = cmux_projection::state::update(state, at, |record| {
        record.attached_ms = now;
        // Served again: the folder is back in a chat.
        record.detached = None;
    });
}
