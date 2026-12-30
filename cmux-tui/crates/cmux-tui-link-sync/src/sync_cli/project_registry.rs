//! Scoped registration and teardown for projection helper processes.
//!
//! Helpers are keyed by `(machine, remote, projection_name)` rather than `remote` alone, so two
//! Cloud machines mounting the same destination path keep distinct PID, lock, log, and served
//! records and detach/release/bring-back never orphans one helper or stops another machine's.

use cmux_tui_util::sort::SliceSortErased as _;
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::Context as _;

use super::super::project_back::Recorded;
use super::{ServerRecord, chat_name, machine_id, name_of};

/// How long a teardown waits for the signaled server process to exit.
const STOP_WAIT: Duration = Duration::from_secs(5);
/// Prefix byte marking a scoped v2 `.served` record (distinguished from legacy 3-part records).
const SCOPED_MAGIC: u8 = 0x01;

/// Full scoped registration stored beside a helper's `.pid` and `.lock` files.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct ScopedRecord {
    pub remote: String,
    pub name: String,
    pub served: ServerRecord,
}

impl ScopedRecord {
    pub(super) fn encode(&self) -> Vec<u8> {
        let mut bytes = vec![SCOPED_MAGIC];
        bytes.extend_from_slice(self.served.machine.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(self.remote.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(self.served.chat.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(self.name.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(self.served.local.as_os_str().as_bytes());
        bytes
    }

    pub(super) fn decode(bytes: &[u8]) -> Option<Self> {
        let rest = bytes.strip_prefix(&[SCOPED_MAGIC])?;
        let mut parts = rest.splitn(5, |byte| *byte == 0);
        let (machine, remote, chat, name, local) =
            (parts.next()?, parts.next()?, parts.next()?, parts.next()?, parts.next()?);
        if remote.is_empty() || chat.is_empty() || name.is_empty() || local.is_empty() {
            return None;
        }
        Some(Self {
            remote: String::from_utf8(remote.to_vec()).ok()?,
            name: String::from_utf8(name.to_vec()).ok()?,
            served: ServerRecord {
                machine: String::from_utf8(machine.to_vec()).ok()?,
                chat: String::from_utf8(chat.to_vec()).ok()?,
                local: PathBuf::from(std::ffi::OsStr::from_bytes(local)),
            },
        })
    }
}

/// Stable file stem for a helper serving projection `name` at `remote` on `machine`.
pub(super) fn slot_key(machine: &str, remote: &str, name: &str) -> String {
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    for chunk in [machine.as_bytes(), &[0], remote.as_bytes(), &[0], name.as_bytes()] {
        for &byte in chunk {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
        }
    }
    format!("s{hash:016x}")
}

/// Directory holding projection helper `.pid`, `.served`, `.lock`, `.log`, and `.registration`.
pub(super) fn servers_dir() -> anyhow::Result<PathBuf> {
    cmux_tui_platform::platform::workspace_state_dir()
        .map(|dir| dir.join("link-sync").join("projections"))
        .context("this Mac has no state folder")
}

pub(super) fn registration_lock(dir: &Path, slot: &str) -> anyhow::Result<std::fs::File> {
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("{slot}.registration")))?;
    lock.lock()?;
    Ok(lock)
}

/// Exclusive lifetime lock held by a projection helper for as long as it runs.
pub(super) fn hold_lock(slot: &str) -> Option<std::fs::File> {
    let dir = servers_dir().ok()?;
    std::fs::create_dir_all(&dir).ok()?;
    let path = dir.join(format!("{slot}.lock"));
    let file =
        std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(path).ok()?;
    file.try_lock().ok()?;
    Some(file)
}

/// Records the helper's PID and scoped metadata under its registration lock.
pub(super) fn write_registration(
    dir: &Path,
    slot: &str,
    pid: u32,
    record: &ScopedRecord,
) -> anyhow::Result<()> {
    std::fs::write(dir.join(format!("{slot}.pid")), pid.to_string())?;
    std::fs::write(dir.join(format!("{slot}.served")), record.encode())?;
    Ok(())
}

/// Whether the helper registered at `slot` is still holding its lifetime lock.
/// For legacy slots (`legacy == true`, predating `.lock`), a missing lock file is treated as live.
fn still_serving_slot(dir: &Path, slot: &str, legacy: bool) -> bool {
    let path = dir.join(format!("{slot}.lock"));
    let Ok(file) = std::fs::OpenOptions::new().write(true).open(&path) else {
        return legacy;
    };
    matches!(file.try_lock(), Err(std::fs::TryLockError::WouldBlock))
}

fn alive(pid: u32) -> bool {
    cmux_process::Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(cmux_process::Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

fn cleanup_slot_files(dir: &Path, slot: &str) {
    let _ = std::fs::remove_file(dir.join(format!("{slot}.pid")));
    let _ = std::fs::remove_file(dir.join(format!("{slot}.served")));
    let _ = std::fs::remove_file(dir.join(format!("{slot}.lock")));
}

fn stop_slot(dir: &Path, slot: &str, legacy: bool) -> anyhow::Result<bool> {
    let pid_file = dir.join(format!("{slot}.pid"));
    let _ = std::fs::remove_file(dir.join(format!("{slot}.served")));
    let Ok(pid) = std::fs::read_to_string(&pid_file) else {
        return Ok(false);
    };
    let pid = pid.trim().parse::<u32>().context("a bad pid file")?;
    if !still_serving_slot(dir, slot, legacy) {
        cleanup_slot_files(dir, slot);
        return Ok(false);
    }
    let process_group = format!("-{pid}");
    let stopped = cmux_process::Command::new("kill")
        .args(["-TERM", "--", &process_group])
        .status()
        .is_ok_and(|status| status.success());
    let _ = std::fs::remove_file(&pid_file);
    if stopped && let Some(deadline) = Instant::now().checked_add(STOP_WAIT) {
        while Instant::now() < deadline && alive(pid) {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    Ok(stopped)
}

fn matching_scoped_slots(
    dir: &Path,
    machine: Option<&str>,
    remote: &str,
) -> Vec<(String, ScopedRecord, Option<std::time::SystemTime>)> {
    let target_remote = remote.trim_end_matches('/');
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("served") {
            continue;
        }
        let Some(slot) = path.file_stem().and_then(|stem| stem.to_str()).map(str::to_owned) else {
            continue;
        };
        if !dir.join(format!("{slot}.pid")).exists() {
            continue;
        }
        let Ok(bytes) = std::fs::read(&path) else {
            continue;
        };
        let Some(record) = ScopedRecord::decode(&bytes) else {
            continue;
        };
        if record.remote.trim_end_matches('/') != target_remote {
            continue;
        }
        if let Some(machine) = machine
            && record.served.machine != machine
        {
            continue;
        }
        let modified = std::fs::metadata(&path).and_then(|meta| meta.modified()).ok();
        found.push((slot, record, modified));
    }
    found.sort_by_key_erased(|(_, _, modified)| *modified);
    found
}

/// What the live helper for `(machine, remote)` serves, checking scoped registrations first and
/// falling back to a legacy mount-only registration when present.
pub(super) fn projected_at(machine: Option<&str>, remote: &str) -> Option<ServerRecord> {
    let dir = servers_dir().ok()?;
    let scoped = matching_scoped_slots(&dir, machine, remote);
    for (slot, record, _) in scoped.iter().rev() {
        if still_serving_slot(&dir, slot, false) {
            return Some(record.served.clone());
        }
    }
    let legacy_slot = name_of(remote);
    if dir.join(format!("{legacy_slot}.pid")).exists()
        && let Ok(bytes) = std::fs::read(dir.join(format!("{legacy_slot}.served")))
        && let Some(served) = ServerRecord::decode(&bytes)
        && machine.is_none_or(|id| served.machine == id)
    {
        return Some(served);
    }
    None
}

/// Stops any live helper serving `(machine, remote, local)` on the same machine before a restart.
pub(super) fn stop_matching_on_machine(
    machine: &str,
    local: &Path,
    remote: &str,
) -> anyhow::Result<bool> {
    let dir = servers_dir()?;
    if !dir.exists() {
        return Ok(false);
    }
    let canonical = std::fs::canonicalize(local).unwrap_or_else(|_| local.to_path_buf());
    let mut stopped_any = false;
    for (slot, record, _) in matching_scoped_slots(&dir, Some(machine), remote) {
        let rec_local =
            std::fs::canonicalize(&record.served.local).unwrap_or(record.served.local.clone());
        if rec_local != canonical {
            continue;
        }
        let _guard = registration_lock(&dir, &slot)?;
        if stop_slot(&dir, &slot, false)? {
            stopped_any = true;
        }
    }
    let legacy_slot = name_of(remote);
    if dir.join(format!("{legacy_slot}.pid")).exists()
        && let Ok(bytes) = std::fs::read(dir.join(format!("{legacy_slot}.served")))
        && let Some(served) = ServerRecord::decode(&bytes)
        && served.machine == machine
        && std::fs::canonicalize(&served.local).unwrap_or(served.local) == canonical
    {
        let _guard = registration_lock(&dir, &legacy_slot)?;
        if stop_slot(&dir, &legacy_slot, true)? {
            stopped_any = true;
        }
    }
    Ok(stopped_any)
}

/// Stops only the helper registered for `(machine, record.remote, record.name)` after verifying
/// the live machine id on `socket`, canonical local folder, and projection name match.
pub(super) fn stop_recorded_server(socket: &Path, record: &Recorded) -> anyhow::Result<bool> {
    let Some(machine) = machine_id(socket).filter(|id| !id.is_empty()) else {
        return Ok(false);
    };
    if let Some(rec_machine) = record.machine.as_deref().filter(|id| !id.is_empty())
        && rec_machine != machine
    {
        return Ok(false);
    }
    stop_for_machine(&machine, record)
}

/// Stops the helper for a released or brought-back projection. When the machine identifies itself,
/// delegates to [`stop_recorded_server`]; for local/test daemons without a `session_id`, stops
/// only the unnamed slot matching `(record.remote, record.name, record.local)` so other machines'
/// helpers on the same remote path stay untouched.
pub(super) fn stop_released_server(socket: &Path, record: &Recorded) -> anyhow::Result<bool> {
    if let Some(machine) = machine_id(socket).filter(|id| !id.is_empty()) {
        if let Some(rec_machine) = record.machine.as_deref().filter(|id| !id.is_empty())
            && rec_machine != machine
        {
            return Ok(false);
        }
        return stop_for_machine(&machine, record);
    }
    if let Some(rec_machine) = record.machine.as_deref().filter(|id| !id.is_empty()) {
        return stop_for_machine(rec_machine, record);
    }
    stop_for_machine("", record)
}

fn stop_for_machine(machine: &str, record: &Recorded) -> anyhow::Result<bool> {
    let dir = servers_dir()?;
    if !dir.exists() {
        return Ok(false);
    }
    let expected_local =
        std::fs::canonicalize(&record.local).unwrap_or_else(|_| record.local.clone());

    let slot = slot_key(machine, &record.remote, &record.name);
    if dir.join(format!("{slot}.pid")).exists() {
        let _guard = registration_lock(&dir, &slot)?;
        if let Ok(bytes) = std::fs::read(dir.join(format!("{slot}.served")))
            && let Some(scoped) = ScopedRecord::decode(&bytes)
            && scoped.name == record.name
            && scoped.served.machine == machine
            && std::fs::canonicalize(&scoped.served.local).ok().as_ref() == Some(&expected_local)
        {
            return stop_slot(&dir, &slot, false);
        }
        return Ok(false);
    }

    // Legacy fallback: only signal a legacy mount-only registration if its verified `.served`
    // matches this machine, projection name, and canonical local folder.
    let legacy_slot = name_of(&record.remote);
    if !dir.join(format!("{legacy_slot}.pid")).exists() {
        return Ok(false);
    }
    let _guard = registration_lock(&dir, &legacy_slot)?;
    let Ok(bytes) = std::fs::read(dir.join(format!("{legacy_slot}.served"))) else {
        return Ok(false);
    };
    let Some(on) = ServerRecord::decode(&bytes) else {
        return Ok(false);
    };
    if chat_name(&on.chat) != record.name
        || on.machine != machine
        || std::fs::canonicalize(&on.local).ok().as_ref() != Some(&expected_local)
    {
        return Ok(false);
    }
    stop_slot(&dir, &legacy_slot, true)
}

/// Stops every registered helper serving `remote` (used by `cmux link project stop --at REMOTE`).
pub(super) fn stop_all_at(remote: &str) -> anyhow::Result<bool> {
    let dir = servers_dir()?;
    if !dir.exists() {
        return Ok(false);
    }
    let mut stopped_any = false;
    for (slot, _, _) in matching_scoped_slots(&dir, None, remote) {
        let _guard = registration_lock(&dir, &slot)?;
        if stop_slot(&dir, &slot, false)? {
            stopped_any = true;
        }
    }
    let legacy_slot = name_of(remote);
    if dir.join(format!("{legacy_slot}.pid")).exists()
        || dir.join(format!("{legacy_slot}.served")).exists()
    {
        let _guard = registration_lock(&dir, &legacy_slot)?;
        if stop_slot(&dir, &legacy_slot, true)? {
            stopped_any = true;
        }
    }
    Ok(stopped_any)
}
