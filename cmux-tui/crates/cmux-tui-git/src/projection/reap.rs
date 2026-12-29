//! Projection reaper and aging passes.

use super::*;

/// The reaper's view of this daemon's mounts ([`cmux_projection::reap::Live`]).
struct DaemonMounts;

impl cmux_projection::reap::Live for DaemonMounts {
    fn mounted(&self, name: &str) -> bool {
        projections().lock().unwrap_or_else(PoisonError::into_inner).contains_key(name)
    }

    fn end(
        &self,
        name: &str,
        at: Option<&Path>,
        only_if_idle: bool,
        still_eligible: &dyn Fn() -> bool,
        free: &mut dyn FnMut() -> std::io::Result<u64>,
    ) -> Option<std::io::Result<u64>> {
        let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
        if (only_if_idle && table.contains_key(name)) || !still_eligible() {
            return None;
        }
        end(&mut table, name, at);
        Some(free())
    }
}

/// One reaper pass now: this machine's chats from acpmux at `acpmux_socket`, then
/// [`cmux_projection::reap::pass`] over the projections' state. Logs each reclaim.
pub fn reap_once_with(
    acpmux_socket: Option<&Path>,
    fetch_chats: impl FnOnce(&Path, std::time::Duration) -> cmux_projection::reap::Chats,
) -> cmux_projection::reap::Report {
    use cmux_projection::reap;
    let chats =
        acpmux_socket.map_or_else(reap::Chats::unread, |socket| fetch_chats(socket, CHATS_WITHIN));
    let started = std::time::Instant::now();
    let places = reap::Places {
        projections: cmux_tui_platform::platform::workspace_state_dir()
            .map(|dir| dir.join("projections")),
    };
    let report = reap::pass(
        &places,
        &chats,
        &DaemonMounts,
        std::time::SystemTime::now(),
        &reap::Limits::default(),
    );
    for reclaim in &report.reclaimed {
        eprintln!(
            "cmux projection reaper: freed {} ({}): {} bytes",
            reclaim.path.display(),
            reclaim.why.as_str(),
            reclaim.bytes
        );
    }
    for (path, error) in &report.failed {
        eprintln!("cmux projection reaper: could not free {}: {error}", path.display());
    }
    if !report.reclaimed.is_empty() || report.deferred > 0 {
        eprintln!(
            "cmux projection reaper: pass freed {} bytes in {} folders ({} left for the next \
             pass; chat list {}) in {} ms",
            report.bytes(),
            report.reclaimed.len(),
            report.deferred,
            if chats.complete { "read" } else { "not read" },
            started.elapsed().as_millis()
        );
    }
    report
}

/// One aging pass over every projection's content store
/// (`cmux_projection::overlay::content::Content::age`: unread bytes go cold, then are deleted
/// unless pinned): a mounted one through its overlay, an unmounted one through
/// `cmux_projection::overlay::age_unmounted` (its persisted pins; compress-only when they cannot
/// be read), with the projection table locked so no mount opens that store meanwhile. Then the machine's held number (`cmux_projection::hold::held`) written to
/// `projection-held.json` in the workspace state folder for NOW's now-bytes source. Logs both.
pub fn age_once() -> Option<cmux_projection::hold::Held> {
    let started = std::time::Instant::now();
    #[cfg(target_os = "linux")]
    {
        let now = std::time::SystemTime::now();
        let aging = cmux_projection::overlay::content::Aging::default();
        let live: Vec<(String, Arc<Projected>)> = projections()
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .map(|(name, projected)| (name.clone(), projected.clone()))
            .collect();
        let log = |name: &str, how: &str, report: &cmux_projection::overlay::content::AgeReport| {
            if report.went_cold_blobs.saturating_add(report.deleted_blobs) > 0 {
                eprintln!(
                    "cmux projection aging: {name}{how}: {} blobs cold ({} bytes, {} saved), {} \
                     deleted ({} bytes freed); holds {} bytes",
                    report.went_cold_blobs,
                    report.went_cold_bytes,
                    report.went_cold_saved_bytes,
                    report.deleted_blobs,
                    report.deleted_stored_bytes,
                    report.held_bytes()
                );
            }
        };
        for (name, projected) in live {
            let Some(report) = projected.overlay.age(now, &aging) else { continue };
            log(&name, "", &report);
        }
        let states =
            cmux_tui_platform::platform::workspace_state_dir().map(|dir| dir.join("projections"));
        for entry in states.iter().flat_map(std::fs::read_dir).flatten().filter_map(Result::ok) {
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else { continue };
            // Held across the pass: a mount of this name waits for it (`mount` opens the store
            // with the table locked), as the reaper's frees do.
            let table = projections().lock().unwrap_or_else(PoisonError::into_inner);
            if table.contains_key(&name) {
                continue;
            }
            let report = cmux_projection::overlay::age_unmounted(&entry.path(), now, &aging);
            drop(table);
            if let Some(report) = report {
                log(&name, " (unmounted)", &report);
            }
        }
    }
    let state = cmux_tui_platform::platform::workspace_state_dir()?;
    let held = cmux_projection::hold::held(&state.join("projections"));
    let line = serde_json::to_vec(&json!({
        "schema": "projection-held/v1",
        "at": std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs(),
        "held": held,
    }))
    .ok()?;
    let to = state.join("projection-held.json");
    let temp = to.with_extension("json.new");
    if std::fs::write(&temp, line).and_then(|()| std::fs::rename(&temp, &to)).is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    eprintln!(
        "cmux projection held: {} logical bytes ({} stored, {} duplicate) in {} blobs ({} cold) \
         over {} projections, in {} ms",
        held.logical_bytes,
        held.stored_bytes,
        held.duplicate_bytes,
        held.blobs,
        held.cold_blobs,
        held.projections,
        started.elapsed().as_millis()
    );
    Some(held)
}

/// Starts the reaper thread: a pass [`REAP_FIRST_AFTER`] the daemon starts, then every
/// [`REAP_EVERY`]. Only where this daemon serves projections (Linux, with file roots), and once.
pub fn start_reaper_with(
    acpmux_socket: Option<PathBuf>,
    fetch_chats: fn(&Path, std::time::Duration) -> cmux_projection::reap::Chats,
) {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if let Some(state) = cmux_tui_platform::platform::workspace_state_dir() {
        match git_stat::heal(&state.join("projections")) {
            Ok(true) => {
                eprintln!("cmux projection: git settings: dropped a torn mounts file's tail");
            }
            Ok(false) => {}
            Err(error) => eprintln!("cmux projection: git settings: heal: {error}"),
        }
    }
    if advertised().is_empty() || STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    let spawned =
        std::thread::Builder::new().name("cmux-projection-reaper".into()).spawn(move || {
            std::thread::sleep(REAP_FIRST_AFTER);
            loop {
                reap_once_with(acpmux_socket.as_deref(), fetch_chats);
                age_once();
                std::thread::sleep(REAP_EVERY);
            }
        });
    if let Err(error) = spawned {
        eprintln!("cmux projection reaper: not started: {error}");
    }
}
