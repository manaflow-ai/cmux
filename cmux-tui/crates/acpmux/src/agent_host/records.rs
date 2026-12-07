//! Agent-host ownership records and exact-session liveness checks.

use super::{
    HostRecord, Liveness, POOL_DIR_NAME, Path, PathBuf, RECORD_VERSION, Result, UnreadableRecord,
    Value, hosts_dir, liveness, pool_dir, record_path, socket_path,
};

/// Both bulk startup and one-session operations validate the same private directory.
fn record_dir_exists(dir: &Path) -> Result<bool> {
    // Debug builds only: while the file `ACPMUX_TEST_HOST_RECORDS_FAIL_FILE` names exists, the
    // records cannot be read, as on a disk that fails, so the daemon's integration tests can drive
    // that path. Release builds have no seam.
    #[cfg(debug_assertions)]
    if let Some(flag) = std::env::var_os("ACPMUX_TEST_HOST_RECORDS_FAIL_FILE")
        && Path::new(&flag).exists()
    {
        anyhow::bail!("the agent host records could not be read");
    }
    match std::fs::symlink_metadata(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
        Ok(_) => {
            crate::config::private_state_dir(dir)?;
            Ok(true)
        }
    }
}

/// Every record in `dir`: those this build reads, and those it cannot.
pub fn load_records(dir: &Path) -> Result<(Vec<(PathBuf, HostRecord)>, Vec<UnreadableRecord>)> {
    #[cfg(test)]
    super::record_loads::count();
    let mut good = Vec::new();
    let mut bad = Vec::new();
    if !record_dir_exists(dir)? {
        return Ok((good, bad));
    }
    let entries = match std::fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((good, bad)),
        Err(e) => return Err(e.into()),
    };
    for entry in entries {
        let entry = entry?;
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        let Some(session_id) = path.file_stem().and_then(|s| s.to_str()).map(str::to_owned) else {
            continue;
        };
        match read_record(dir, path.clone(), session_id)? {
            Some(Ok(record)) => good.push((path, record)),
            Some(Err(record)) => bad.push(record),
            None => {}
        }
    }
    good.sort_by(|a, b| a.0.cmp(&b.0));
    bad.sort_by(|a, b| a.path.cmp(&b.path));
    Ok((good, bad))
}

/// Read the host record for a known session without walking other sessions' records.
/// Missing, unreadable and a failed directory read are distinct ownership evidence.
pub(crate) fn load_record(
    dir: &Path,
    session_id: &str,
) -> Result<Option<Result<HostRecord, UnreadableRecord>>> {
    anyhow::ensure!(
        Path::new(session_id).file_name() == Some(std::ffi::OsStr::new(session_id)),
        "invalid agent host session id"
    );
    if !record_dir_exists(dir)? {
        return Ok(None);
    }
    read_record(dir, record_path(dir, session_id), session_id.to_owned())
}

fn read_record(
    dir: &Path,
    path: PathBuf,
    session_id: String,
) -> Result<Option<Result<HostRecord, UnreadableRecord>>> {
    let unreadable = |reason| UnreadableRecord {
        session_id: session_id.clone(),
        path: path.clone(),
        record_version: None,
        host_pid: None,
        harness_pid: None,
        start_nonce: None,
        reason,
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let metadata = match std::fs::symlink_metadata(&path) {
            Ok(metadata) => metadata,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        // SAFETY: getuid has no preconditions.
        let uid = unsafe { libc::getuid() };
        if !metadata.is_file() || metadata.uid() != uid || metadata.mode() & 0o077 != 0 {
            return Ok(Some(Err(unreadable("record is not an owner-only regular file".into()))));
        }
    }
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Ok(Some(Err(unreadable(format!("unreadable: {e}"))))),
    };
    let loose = serde_json::from_slice::<Value>(&bytes).ok();
    let field = |name: &str| loose.as_ref().and_then(|v| v.get(name)?.as_u64());
    let mut expected_sockets = vec![socket_path(dir, &session_id)];
    // Taking a pooled host moves its record and liveness lock into the
    // main hosts directory, but its already-bound socket stays in pool/.
    if dir.file_name().and_then(|name| name.to_str()) != Some(POOL_DIR_NAME) {
        expected_sockets.push(socket_path(&pool_dir(dir), &session_id));
    }
    let expected_socket = |path: &Path| expected_sockets.iter().any(|expected| expected == path);
    let identity_ok = loose.as_ref().is_some_and(|value| {
        value.get("session_id").and_then(Value::as_str) == Some(session_id.as_str())
            && value
                .get("socket")
                .and_then(Value::as_str)
                .map(Path::new)
                .is_some_and(expected_socket)
    });
    let reason = match serde_json::from_slice::<HostRecord>(&bytes) {
        Ok(r)
            if r.record_version == RECORD_VERSION
                && r.session_id == session_id
                && expected_socket(&r.socket) =>
        {
            return Ok(Some(Ok(r)));
        }
        Ok(r) if r.session_id != session_id => "record names another session".to_owned(),
        Ok(r) if !expected_socket(&r.socket) => "record names another socket".to_owned(),
        Ok(r) => format!("record version {}", r.record_version),
        Err(e) => format!("undecodable: {e}"),
    };
    let start_nonce = if identity_ok {
        loose
            .as_ref()
            .and_then(|v| v.get("start_nonce")?.as_str())
            .filter(|n| {
                !n.is_empty()
                    && n.len() <= 128
                    && n.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            })
            .map(str::to_owned)
    } else {
        None
    };
    Ok(Some(Err(UnreadableRecord {
        session_id,
        path,
        record_version: field("record_version"),
        host_pid: identity_ok
            .then(|| field("host_pid"))
            .flatten()
            .and_then(|p| u32::try_from(p).ok()),
        harness_pid: identity_ok
            .then(|| field("harness_pid"))
            .flatten()
            .and_then(|p| u32::try_from(p).ok()),
        start_nonce,
        reason,
    })))
}

/// Whether the named record gives evidence that the session's host may still run.
pub(crate) fn record_may_be_live(session_id: &str) -> Option<bool> {
    let dir = hosts_dir();
    match load_record(&dir, session_id).ok()? {
        Some(Ok(record)) => Some(liveness(&dir, session_id, &record.start_nonce) != Liveness::Dead),
        Some(Err(record)) => {
            if let Some(nonce) = &record.start_nonce
                && liveness(&dir, session_id, nonce) == Liveness::Dead
            {
                let _ = crate::home_fs::remove_file(&record.path);
                return Some(false);
            }
            Some(true)
        }
        None => Some(false),
    }
}
