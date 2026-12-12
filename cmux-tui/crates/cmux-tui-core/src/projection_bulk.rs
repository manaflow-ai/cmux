//! A projection's background bulk copy as this daemon runs it: whether it is on, the thread it
//! runs on (at the mount, and again when the Mac dials back after its absence stopped the copy),
//! and the line logged when it ends.

/// Runs projection `named`'s background bulk copy on a thread of its own, at low priority, and
/// logs how it ended. Started at the mount, and again when the Mac dials back after the copy
/// stopped for its absence ([`cmux_projection::overlay::Overlay::bulk_resume_after_away`]).
#[cfg(target_os = "linux")]
pub(super) fn spawn_bulk_copy(
    copying: std::sync::Arc<cmux_projection::overlay::Overlay>,
    named: String,
) {
    let _ = std::thread::Builder::new().name("projection-bulk-copy".into()).spawn(move || {
        cmux_projection::overlay::bulk::lower_priority();
        let started = std::time::Instant::now();
        let report = copying.bulk_copy(
            &cmux_projection::overlay::bulk::BulkOptions::default(),
            &std::sync::atomic::AtomicBool::new(false),
        );
        eprintln!(
            "cmux projection: bulk copy of {named}: {}",
            bulk_copy_line(&report, started.elapsed())
        );
    });
}

/// Whether a projected start copies the rest of its tree behind the mount: on unless
/// `CMUX_PROJECTION_BULK_COPY` is `0`, `false` or `off`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn bulk_copy_enabled(value: Option<&std::ffi::OsStr>) -> bool {
    !value.is_some_and(|value| {
        let value = value.to_string_lossy();
        ["0", "false", "off"].iter().any(|off| value.eq_ignore_ascii_case(off))
    })
}

/// The log line of a finished bulk copy: what it moved, how long it took, and why it ended.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn bulk_copy_line(
    report: &cmux_projection::overlay::bulk::BulkReport,
    took: std::time::Duration,
) -> String {
    let ended = if report.complete {
        "complete"
    } else if report.away {
        "stopped: the Mac went away"
    } else if report.capped {
        "stopped: the copy's share of the disk is full; the rest is read on demand"
    } else if report.full {
        "stopped: the rest does not fit the cache"
    } else {
        "stopped: no disk cache, or a fetch failed"
    };
    format!(
        "{ended}; {} files, {} bytes in {} requests, {} ms",
        report.files,
        report.bytes,
        report.requests,
        took.as_millis()
    )
}
