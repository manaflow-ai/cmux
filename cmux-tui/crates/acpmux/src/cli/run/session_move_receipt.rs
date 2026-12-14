//! RFD 0251 host-move receipts. Unmeasured values stay null. Success means transfer commit.
use super::*;
use std::io::Write as _;
use std::time::Instant;

pub(super) fn record(o: &Outcome, source: &Source, since: Instant, started_at: &str) -> Value {
    let src = match source {
        Source::Here => crate::pairing::machine_name(),
        Source::Peer { name, .. } => name.clone(),
    };
    json!({
        "schema": "move-receipt/1", "unit": "session", "id": o.session,
        "path": "host", "src": src, "dest": o.host, "host": o.host,
        "cwd": o.cwd, "target_session_id": o.there,
        "bytes_copied": o.data_bytes.map(|(n, _)| n),
        "bytes_delta": o.data_bytes.map(|(_, n)| n),
        "byte_accounting": "lane-data rsync protocol; history, checkout patches and Git recovery metadata excluded",
        "seconds": since.elapsed().as_secs_f64(), "pause_ms": o.stages.frozen_ms(),
        "mounts_carried": null, "rolled_back": null,
        "outcome": if o.moved { "moved" } else { "failed" },
        "source_retained": o.source_retained, "lane_data": o.data_paths,
        "readback": o.readback,
        "started_at": started_at, "error": o.error,
    })
}

pub(super) fn append(row: &Value) -> Result<()> {
    let home = dirs::home_dir().context("this machine has no home folder for a move receipt")?;
    append_at(&home.join(".cache/moves/receipts.jsonl"), row)
}

/// File locking keeps concurrent receipts whole.
fn append_at(path: &Path, row: &Value) -> Result<()> {
    let parent = path.parent().context("move receipt has no parent")?;
    let mut directory = std::fs::DirBuilder::new();
    directory.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt as _;
        directory.mode(0o700);
    }
    directory.create(parent)?;
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let mut file = options.open(path)?;
    file.lock()?;
    let mut line = serde_json::to_vec(row)?;
    line.push(b'\n');
    file.write_all(&line)?;
    file.sync_data()?;
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    #[test]
    fn a_refusal_has_unknown_measurements_and_is_never_a_success() {
        let mut o = Outcome::new("chat");
        o.error = Some("target unavailable".into());
        let row = record(&o, &Source::Here, Instant::now(), "now");
        assert_eq!(row["schema"], "move-receipt/1");
        assert_eq!(row["outcome"], "failed");
        assert!(row["bytes_copied"].is_null());
        assert!(row["pause_ms"].is_null());
        assert!(row["rolled_back"].is_null());
        assert_eq!(row["source_retained"], true);
    }

    #[test]
    fn concurrent_receipts_are_complete_json_lines() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("moves/receipts.jsonl");
        std::thread::scope(|scope| {
            for id in 0..16 {
                let path = &path;
                scope.spawn(move || append_at(path, &json!({"id": id})).unwrap());
            }
        });
        let lines = std::fs::read_to_string(path).unwrap();
        let ids: std::collections::BTreeSet<u64> = lines
            .lines()
            .map(|line| serde_json::from_str::<Value>(line).unwrap()["id"].as_u64().unwrap())
            .collect();
        assert_eq!(ids.len(), 16);
    }
}
