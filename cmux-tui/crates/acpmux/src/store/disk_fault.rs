//! The fault harness's disk switch (`cmux-fault` `disk.rs`, the `disk-full` fault) and the Dev
//! Knobs' Slow Disk and Disk Full (cmux-config `dev_knobs.rs` `Plan::disk`). With
//! `ACPMUX_TEST_DISK_FAULT_FILE=<path>`, that file's line fails every log append before it writes,
//! as a full disk (`enospc`) or a spent quota (`edquot`) does, or slows every log sync
//! (`slow-fsync <ms>`); no file, a healthy disk. A journaled append writes its log line first, so
//! it fails here too.
//!
//! The variable is read once per process (parallel tests never share a switch) and the file at
//! each write and sync, so a DEV app that starts its daemon with the variable turns the fault on
//! and off by writing and removing the file. It is honored in a debug build and in a daemon run
//! from a DEV app's bundle (`com.cmuxterm.app.debug[.<tag>]`), whose acpmux is a release build;
//! anywhere else it is ignored. With no switch the cost of a write or a sync is one atomic load.

use std::path::PathBuf;
use std::sync::OnceLock;

/// The variable naming the switch file.
pub(crate) const ENV: &str = "ACPMUX_TEST_DISK_FAULT_FILE";

fn switch() -> Option<String> {
    static PATH: OnceLock<Option<PathBuf>> = OnceLock::new();
    let path = PATH
        .get_or_init(|| {
            let path = std::env::var_os(ENV).filter(|path| !path.is_empty())?;
            (cfg!(debug_assertions) || crate::daemon::app_orphan::runs_from_dev_app())
                .then(|| PathBuf::from(path))
        })
        .as_ref()?;
    std::fs::read_to_string(path).ok()
}

pub(crate) fn write() -> std::io::Result<()> {
    use std::io::{Error, ErrorKind};
    match switch().as_deref().map(str::trim) {
        Some("enospc") => {
            Err(Error::new(ErrorKind::StorageFull, "no space left on device (disk-full fault)"))
        }
        Some("edquot") => {
            Err(Error::new(ErrorKind::QuotaExceeded, "disk quota exceeded (disk-full fault)"))
        }
        _ => Ok(()),
    }
}

pub(crate) fn sync() {
    let slow = switch().and_then(|line| {
        line.trim().strip_prefix("slow-fsync ").and_then(|ms| ms.parse::<u64>().ok())
    });
    if let Some(ms) = slow {
        std::thread::sleep(std::time::Duration::from_millis(ms));
    }
}
